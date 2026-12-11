import Foundation
import Observation

@MainActor @Observable
package final class DirectoryOperation: Identifiable {
    package enum Phase: Equatable {
        case configure, scanning, review, running, finished, cancelled, failed
    }

    package let id = UUID().uuidString
    let localPath: String
    let remotePath: String
    let targets: [RemoteEntry]
    package var options: DirectorySyncOptions {
        didSet {
            if isSync, options != oldValue, !isBusy {
                items = []
                selection = []
                phase = .configure
            }
        }
    }
    package var overwrite = false
    package var showIdentical = false
    package private(set) var items: [DirectoryPlanItem] = []
    package var selection: Set<String> = []
    package private(set) var phase: Phase = .configure
    private(set) var currentPath: String?
    private(set) var currentJob: NativeTransferItem?
    package private(set) var completedFiles = 0
    package private(set) var completedFolders = 0
    package private(set) var deleted = 0
    package private(set) var skipped = 0
    package private(set) var failures: [String] = []
    private(set) var completedBytes: UInt64 = 0
    private(set) var totalBytes: UInt64 = 0
    private(set) var totalItems = 0
    private(set) var processedItems = 0
    private(set) var cancellationRequested = false

    private let local: LocalSession
    private let remote: any FileSystemAdapter
    private let connectionID: String
    private let connectionName: String?
    private let runFile: (NativeTransferInput, DirectoryOperation) async throws -> NativeTransferOutcome
    private let cancelFile: (String) -> Void
    private let refresh: () async -> Void
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var activeID: String?

    init(local: LocalSession, localPath: String, remote: any FileSystemAdapter, remotePath: String,
         connectionID: String, connectionName: String?, direction: NativeDirection = .upload,
         targets: [RemoteEntry] = [],
         runFile: @escaping (NativeTransferInput, DirectoryOperation) async throws -> NativeTransferOutcome,
         cancelFile: @escaping (String) -> Void, refresh: @escaping () async -> Void) {
        self.local = local
        self.remote = remote
        self.localPath = Self.directoryPath(localPath)
        self.remotePath = Self.directoryPath(remotePath)
        self.targets = targets
        self.connectionID = connectionID
        self.connectionName = connectionName
        options = DirectorySyncOptions(direction: direction, criteria: remote is FtpSession ? .size : .both)
        self.runFile = runFile
        self.cancelFile = cancelFile
        self.refresh = refresh
    }

    var isSync: Bool { targets.isEmpty }
    var isFTP: Bool { remote is FtpSession }
    var isBusy: Bool { phase == .scanning || phase == .running }
    var sourceRoot: String { options.direction == .upload ? localPath : remotePath }
    var targetRoot: String { options.direction == .upload ? remotePath : localPath }

    private var source: any FileSystemAdapter { options.direction == .upload ? local : remote }
    private var target: any FileSystemAdapter { options.direction == .upload ? remote : local }

    static func selectable(_ item: DirectoryPlanItem) -> Bool {
        item.action == .create || item.action == .copy || item.action == .delete
    }

    func selectChanges() {
        selection = Set(items.filter { $0.action == .create || $0.action == .copy }.map(\.path))
    }

    func editOptions() {
        guard !isBusy else { return }
        items = []
        selection = []
        phase = .configure
    }

    package func compare() {
        guard isSync, !isBusy else { return }
        resetProgress()
        items = []
        selection = []
        phase = .scanning
        let options = self.options
        task = Task {
            defer { task = nil }
            do {
                async let left = DirectoryPlan.scan(sourceRoot, on: source, recursive: options.recursive,
                                                    excluding: options.excludedNames)
                async let right = DirectoryPlan.scan(targetRoot, on: target, recursive: options.recursive,
                                                     excluding: options.excludedNames)
                let (sourceEntries, targetEntries) = try await (left, right)
                try checkCancellation()
                items = DirectoryPlan.compare(source: sourceEntries, target: targetEntries, options: options)
                selectChanges()
                phase = .review
            } catch {
                finish(with: error)
            }
        }
    }

    package func start() {
        guard !isBusy, isSync ? phase == .review && !selection.isEmpty : phase == .configure else { return }
        resetProgress()
        phase = isSync ? .running : .scanning
        let chosen = items.filter { selection.contains($0.path) && Self.selectable($0) }
        task = Task {
            defer { task = nil }
            do {
                let work = isSync ? chosen : try await scanTransfers()
                try checkCancellation()
                phase = .running
                await execute(work)
                await refresh()
                phase = cancellationRequested ? .cancelled : .finished
            } catch {
                finish(with: error)
            }
        }
    }

    package func cancel() {
        guard isBusy else { return }
        cancellationRequested = true
        if phase == .scanning { task?.cancel() }
        if let activeID { cancelFile(activeID) }
    }

    func updateProgress(_ item: NativeTransferItem) {
        guard item.id == activeID else { return }
        currentJob = item
    }

    private func scanTransfers() async throws -> [DirectoryPlanItem] {
        var entries: [String: RemoteEntry] = [:]
        for entry in targets {
            try checkCancellation()
            guard DirectoryPlan.validName(entry.name) else { throw DirectoryOperationError.invalidName(entry.name) }
            if entries[entry.name] != nil { continue }
            entries[entry.name] = entry
            if entry.isDirectory, !entry.isSymlink {
                let children = try await DirectoryPlan.scan(entry.path, on: source, recursive: true)
                for (path, child) in children { entries[RemotePath.join(entry.name, path)] = child }
            }
        }
        return entries.map { path, entry in
            let action: DirectoryPlanItem.Action = entry.isSymlink ? .conflict : (entry.isDirectory ? .create : .copy)
            return DirectoryPlanItem(path: path, action: action, source: entry, target: nil,
                                     detail: entry.isSymlink ? "Symbolic link" : nil)
        }
    }

    private func execute(_ work: [DirectoryPlanItem]) async {
        let directories = work.filter { $0.action == .create }.sorted { ($0.depth, $0.path) < ($1.depth, $1.path) }
        let copies = work.filter { $0.action == .copy }.sorted { $0.path < $1.path }
        let removals = work.filter { $0.action == .delete }.sorted { ($0.depth, $0.path) > ($1.depth, $1.path) }
        let conflicts = work.filter { $0.action == .conflict }
        totalItems = work.count
        totalBytes = copies.reduce(0) { $0 + ($1.source?.size ?? 0) }
        var blocked = Set<String>()
        let overwrite = self.overwrite
        for item in directories + copies + removals + conflicts {
            if cancellationRequested { break }
            currentPath = item.path
            do {
                if item.action != .conflict {
                    if blocked.contains(item.parent) { throw DirectoryOperationError.conflict(item.parent) }
                    try await run(item, overwrite: overwrite)
                } else {
                    skipped += 1
                }
            } catch is CancellationError {
                cancellationRequested = true
                break
            } catch {
                failures.append("\(item.path): \(sshMessage(error))")
                if item.action == .create { blocked.insert(item.path) }
            }
            processedItems += 1
        }
        currentPath = nil
        currentJob = nil
    }

    private func run(_ item: DirectoryPlanItem, overwrite: Bool) async throws {
        let destination = RemotePath.join(targetRoot, item.path)
        // Validate every component inside the selected root before following it.
        try await validateParent(item.parent, in: targetRoot, on: target)
        let existing = try await entryIfPresent(destination, on: target)
        try checkCancellation()
        switch item.action {
        case .create:
            let sourcePath = isSync ? RemotePath.join(sourceRoot, item.path) : item.source?.path
            guard let sourcePath, let folder = try await entryIfPresent(sourcePath, on: source),
                  folder.isDirectory, !folder.isSymlink else { throw DirectoryOperationError.changed }
            try checkCancellation()
            if let existing {
                guard existing.isDirectory, !existing.isSymlink else { throw DirectoryOperationError.conflict(destination) }
                skipped += 1
            } else {
                try await target.createDirectory(destination)
                completedFolders += 1
            }
        case .copy:
            guard let origin = item.source else { return }
            let sourcePath = isSync ? RemotePath.join(sourceRoot, item.path) : origin.path
            if isSync {
                guard sameFile(existing, item.target) else { throw DirectoryOperationError.changed }
            } else if let existing {
                guard !existing.isSymlink, !existing.isDirectory else { throw DirectoryOperationError.conflict(destination) }
                if !overwrite {
                    skipped += 1
                    return
                }
            }
            // A Finder drop can contain roots from different local folders.
            let root = isSync ? sourceRoot : Self.originRoot(for: sourcePath, relative: item.path)
            try await validateParent(item.parent, in: root, on: source)
            guard let current = try await entryIfPresent(sourcePath, on: source), sameFile(current, origin) else {
                throw DirectoryOperationError.changed
            }
            try checkCancellation()
            try await copy(origin, sourcePath: sourcePath, destination: destination)
        case .delete:
            try await validateOrphan(item.path)
            try checkCancellation()
            guard let existing, let previous = item.target, !existing.isSymlink,
                  previous.isDirectory ? existing.isDirectory : sameFile(existing, previous) else {
                throw DirectoryOperationError.changed
            }
            if existing.isDirectory, let local = target as? LocalSession {
                try await local.removeEmptyDirectory(destination)
            } else {
                try await target.delete(destination, isDirectory: existing.isDirectory)
            }
            deleted += 1
        case .identical, .conflict:
            break
        }
    }

    private func copy(_ entry: RemoteEntry, sourcePath: String, destination: String) async throws {
        let jobID = UUID().uuidString
        activeID = jobID
        defer { activeID = nil; currentJob = nil }
        let outcome = try await runFile(NativeTransferInput(
            id: jobID, connectionId: connectionID, connectionName: connectionName, fileName: entry.name,
            direction: options.direction, sourcePath: sourcePath, destinationPath: destination,
            totalBytes: entry.size, source: isSync ? .sync : .directory, ownerId: id), self)
        switch outcome.status {
        case .completed:
            completedFiles += 1
            completedBytes += outcome.bytesTransferred ?? entry.size
        case .cancelled:
            throw CancellationError()
        default:
            throw DirectoryOperationError.transfer(outcome.error ?? "File transfer failed.")
        }
    }

    private func validateParent(_ relative: String, in root: String, on adapter: any FileSystemAdapter) async throws {
        var path = root
        for part in relative.split(separator: "/") {
            path = RemotePath.join(path, String(part))
            guard let entry = try await entryIfPresent(path, on: adapter), entry.isDirectory, !entry.isSymlink else {
                throw DirectoryOperationError.conflict(path)
            }
        }
    }

    private func entryIfPresent(_ path: String, on adapter: any FileSystemAdapter) async throws -> RemoteEntry? {
        try DirectoryPlan.validate(path, on: adapter)
        if let sftp = adapter as? SftpSession { return try await sftp.entryIfPresent(path) }
        do {
            return try await adapter.stat(path)
        } catch RemoteSessionError.notFound {
            return nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    private func validateOrphan(_ relative: String) async throws {
        var path = sourceRoot
        let parts = relative.split(separator: "/")
        for (index, part) in parts.enumerated() {
            path = RemotePath.join(path, String(part))
            guard let entry = try await entryIfPresent(path, on: source) else { return }
            if index == parts.count - 1 || !entry.isDirectory || entry.isSymlink {
                throw DirectoryOperationError.changed
            }
        }
    }

    private func sameFile(_ current: RemoteEntry?, _ previous: RemoteEntry?) -> Bool {
        switch (current, previous) {
        case (nil, nil): return true
        case let (left?, right?):
            return !left.isSymlink && !right.isSymlink && !left.isDirectory && !right.isDirectory &&
                left.size == right.size && left.modifiedUnix == right.modifiedUnix
        default: return false
        }
    }

    private func checkCancellation() throws {
        if cancellationRequested { throw CancellationError() }
    }

    private func resetProgress() {
        cancellationRequested = false
        failures = []
        completedFiles = 0
        completedFolders = 0
        deleted = 0
        skipped = 0
        completedBytes = 0
        totalBytes = 0
        totalItems = 0
        processedItems = 0
    }

    private func finish(with error: Error) {
        if cancellationRequested || error is CancellationError {
            phase = .cancelled
            return
        }
        let text = sshMessage(error)
        let wasRunning = phase == .running
        failures.append(text)
        phase = .failed
        ToastCenter.shared.error(wasRunning ? "Transfer Failed"
                                            : (isSync ? "Could Not Compare Folders" : "Could Not Scan Folders"),
                                description: text)
    }

    private static func directoryPath(_ path: String) -> String {
        var trimmed = path
        while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }

    private static func originRoot(for path: String, relative: String) -> String {
        let prefix = path.dropLast(relative.count)
        return directoryPath(prefix.isEmpty ? "/" : String(prefix))
    }
}
