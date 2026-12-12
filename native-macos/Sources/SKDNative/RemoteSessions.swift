import Darwin
import Foundation
import Observation

/// Why a file operation was refused.
package enum RemoteSessionError: LocalizedError {
    case closed
    case stale
    case notFound(String)

    package var errorDescription: String? {
        switch self {
        case .closed: "The file session has closed."
        case .stale: "The file session changed while the operation was running."
        case .notFound(let path): "No such file: \(path)."
        }
    }
}

/// A file session that outlives focus changes, unlike `Pane`, which owns a
/// terminal view.
///
/// `generation` is the stale token: every operation captures it before awaiting
/// and refuses a result that came back after a `close()`, the way `Pane`
/// compares `Session.identity` in `isCurrent(_:)`.
@MainActor
package protocol RemoteSession: AnyObject, Sendable {
    var identity: ObjectIdentifier { get }
    var generation: Int { get }
    func close() async
}

extension RemoteSession {
    package var identity: ObjectIdentifier { ObjectIdentifier(self) }
}

/// What an adapter can do, so menus and columns gate on the capability instead
/// of on `isLocal`.
package struct AdapterCapabilities: Equatable, Sendable {
    package var move = false
    package var createFile = false
    package var copy = false
    package var owner = false
    package var permissions = false
    package var transfer = false

    package init(move: Bool = false, createFile: Bool = false, copy: Bool = false,
                 owner: Bool = false, permissions: Bool = false, transfer: Bool = false) {
        self.move = move
        self.createFile = createFile
        self.copy = copy
        self.owner = owner
        self.permissions = permissions
        self.transfer = transfer
    }
}

package struct RemoteEntry: Equatable, Sendable, Identifiable {
    package let path: String
    package let name: String
    package let size: UInt64
    package let modifiedUnix: Int64?
    package let permissions: String?
    package let owner: String?
    package let isDirectory: Bool
    package let isSymlink: Bool

    package var id: String { path }

    package init(path: String, name: String, size: UInt64, modifiedUnix: Int64?,
                 permissions: String?, owner: String?, isDirectory: Bool, isSymlink: Bool) {
        self.path = path
        self.name = name
        self.size = size
        self.modifiedUnix = modifiedUnix
        self.permissions = permissions
        self.owner = owner
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
    }
}

package struct RecursiveEntry: Equatable, Sendable {
    package let relativePath: String
    package let size: UInt64
    package let modifiedUnix: Int64?
    package let isDirectory: Bool

    package init(relativePath: String, size: UInt64, modifiedUnix: Int64?, isDirectory: Bool) {
        self.relativePath = relativePath
        self.size = size
        self.modifiedUnix = modifiedUnix
        self.isDirectory = isDirectory
    }
}

@MainActor
package protocol FileSystemAdapter: AnyObject, Sendable {
    var capabilities: AdapterCapabilities { get }
    func list(_ path: String) async throws -> [RemoteEntry]
    func stat(_ path: String) async throws -> RemoteEntry
    func listRecursive(_ path: String, maxDepth: Int) async throws -> [RecursiveEntry]
    func createDirectory(_ path: String) async throws
    func createFile(_ path: String, data: Data) async throws
    func readFile(_ path: String) async throws -> Data
    func writeFile(_ path: String, data: Data) async throws
    func copy(_ source: String, to destination: String) async throws
    func rename(_ source: String, to destination: String) async throws
    func delete(_ path: String, isDirectory: Bool) async throws
    /// Where the browser starts; `nil` leaves the caller on `/`.
    func homePath() async -> String?
}

extension FileSystemAdapter {
    package func homePath() async -> String? { nil }

    package func createFile(_ path: String, data: Data) async throws {
        try await writeFile(path, data: data)
    }

    /// Adapters without a server-side copy round-trip the bytes through the
    /// client; `LocalSession` overrides this with a real copy.
    package func copy(_ source: String, to destination: String) async throws {
        try await writeFile(destination, data: try await readFile(source))
    }

    /// `sftp_client::list_recursive` semantics: breadth-first, direct children
    /// at depth 1, paths relative to `path`, and nothing at all for a depth of 0.
    package func walk(_ path: String, maxDepth: Int) async throws -> [RecursiveEntry] {
        var results: [RecursiveEntry] = []
        var pending = [(path, 0)]
        while !pending.isEmpty {
            let (current, depth) = pending.removeFirst()
            guard depth < maxDepth else { continue }
            for entry in try await list(current) {
                let full = RemotePath.join(current, entry.name)
                var relative = full.hasPrefix(path) ? String(full.dropFirst(path.count)) : full
                while relative.hasPrefix("/") { relative.removeFirst() }
                results.append(RecursiveEntry(relativePath: relative, size: entry.size,
                                              modifiedUnix: entry.modifiedUnix,
                                              isDirectory: entry.isDirectory))
                if entry.isDirectory { pending.append((full, depth + 1)) }
            }
        }
        return results
    }
}

enum RemotePath {
    static func join(_ directory: String, _ name: String) -> String {
        directory == "/" ? "/\(name)" : "\(directory)/\(name)"
    }

    static func parent(of path: String) -> String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let index = trimmed.lastIndex(of: "/") else { return "/" }
        return index == trimmed.startIndex ? "/" : String(trimmed[trimmed.startIndex..<index])
    }

    static func name(of path: String) -> String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return trimmed.split(separator: "/").last.map(String.init) ?? trimmed
    }
}

extension RemoteEntry {
    init(_ entry: NativeFileEntry, path: String) {
        self.init(path: path, name: entry.name, size: entry.size, modifiedUnix: entry.modifiedUnix,
                  permissions: entry.permissions, owner: nil,
                  isDirectory: entry.isDir, isSymlink: entry.isSymlink)
    }
}

// MARK: - SFTP

/// An SFTP channel on the SSH connection a terminal tab already authenticated.
/// Closing it releases only the channel, never the shared connection.
@MainActor @Observable
package final class SftpSession: RemoteSession, FileSystemAdapter {
    package let connectionId: String
    package let connectionName: String?
    package private(set) var generation = 0
    package let capabilities = AdapterCapabilities(move: true, createFile: true, copy: true,
                                                  permissions: true, transfer: true)
    /// The connection the terminal owns; port forwarding and transfers reuse it.
    package let ssh: NativeSshSession
    @ObservationIgnored private var sftp: NativeSftp?

    package init(connectionId: String, connectionName: String? = nil, ssh: NativeSshSession) async throws {
        self.connectionId = connectionId
        self.connectionName = connectionName
        self.ssh = ssh
        self.sftp = try await ssh.sftp()
    }

    package func close() async {
        generation += 1
        sftp = nil
    }

    /// Resolves the login directory through SFTP, including servers without shell access.
    package func homePath() async -> String? {
        guard let path = try? await current({ try await $0.homePath() }) else { return nil }
        return path.hasPrefix("/") ? path : nil
    }

    package func list(_ path: String) async throws -> [RemoteEntry] {
        try await current { sftp in
            try await sftp.listDir(path: path).map { RemoteEntry($0, path: RemotePath.join(path, $0.name)) }
        }
    }

    package func stat(_ path: String) async throws -> RemoteEntry {
        try await current { RemoteEntry(try await $0.stat(path: path), path: path) }
    }

    func entryIfPresent(_ path: String) async throws -> RemoteEntry? {
        try await current { try await $0.lstat(path: path).map { RemoteEntry($0, path: path) } }
    }

    package func listRecursive(_ path: String, maxDepth: Int) async throws -> [RecursiveEntry] {
        try await current { sftp in
            try await sftp.listRecursive(path: path, maxDepth: UInt32(clamping: max(0, maxDepth)))
                .map { RecursiveEntry(relativePath: $0.relativePath, size: $0.size,
                                      modifiedUnix: $0.mtimeUnix, isDirectory: $0.isDir) }
        }
    }

    package func createDirectory(_ path: String) async throws {
        try await current { try await $0.createDir(path: path) }
    }

    package func readFile(_ path: String) async throws -> Data {
        try await current { try await $0.readFile(path: path) }
    }

    package func writeFile(_ path: String, data: Data) async throws {
        try await current { _ = try await $0.writeFile(path: path, data: data) }
    }

    package func rename(_ source: String, to destination: String) async throws {
        try await current { try await $0.rename(oldPath: source, newPath: destination) }
    }

    package func delete(_ path: String, isDirectory: Bool) async throws {
        try await current {
            if isDirectory {
                try await $0.deleteDir(path: path)
            } else {
                try await $0.deleteFile(path: path)
            }
        }
    }

    private func current<T>(_ work: (NativeSftp) async throws -> T) async throws -> T {
        guard let sftp else { throw RemoteSessionError.closed }
        let generation = self.generation
        let value = try await work(sftp)
        guard generation == self.generation else { throw RemoteSessionError.stale }
        return value
    }
}

// MARK: - FTP

/// An FTP connection of its own; the protocol has no channel to share with a
/// terminal, so this session owns the whole client.
@MainActor @Observable
package final class FtpSession: RemoteSession, FileSystemAdapter {
    package let connectionId: String
    package private(set) var generation = 0
    /// FTP uses a separate serial queue backed by the file-to-file methods below.
    package let capabilities = AdapterCapabilities(move: true, createFile: true, copy: true,
                                                  permissions: true)
    @ObservationIgnored private var ftp: NativeFtp?

    package init(connectionId: String, config: NativeFtpConfig,
                 observer: NativeConnectObserver? = nil) async throws {
        self.connectionId = connectionId
        self.ftp = try await nativeFtpConnect(config: config, observer: observer)
    }

    package func close() async {
        generation += 1
        let client = ftp
        ftp = nil
        try? await client?.disconnect()
    }

    package func list(_ path: String) async throws -> [RemoteEntry] {
        try await current { ftp in
            try await ftp.listDir(path: path).map { RemoteEntry($0, path: RemotePath.join(path, $0.name)) }
        }
    }

    /// FTP has no metadata request, so the parent listing is the only source.
    package func stat(_ path: String) async throws -> RemoteEntry {
        let name = RemotePath.name(of: path)
        guard let entry = try await list(RemotePath.parent(of: path)).first(where: { $0.name == name })
        else { throw RemoteSessionError.notFound(path) }
        return RemoteEntry(path: path, name: name, size: entry.size, modifiedUnix: entry.modifiedUnix,
                           permissions: entry.permissions, owner: nil,
                           isDirectory: entry.isDirectory, isSymlink: entry.isSymlink)
    }

    package func listRecursive(_ path: String, maxDepth: Int) async throws -> [RecursiveEntry] {
        try await walk(path, maxDepth: maxDepth)
    }

    package func createDirectory(_ path: String) async throws {
        try await current { try await $0.createDir(path: path) }
    }

    func upload(localPath: String, remotePath: String) async throws -> UInt64 {
        try await current { try await $0.uploadFile(localPath: localPath, remotePath: remotePath) }
    }

    func download(remotePath: String, localPath: String) async throws -> UInt64 {
        try await current { try await $0.downloadFile(remotePath: remotePath, localPath: localPath) }
    }

    package func readFile(_ path: String) async throws -> Data {
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await current { _ = try await $0.downloadFile(remotePath: path, localPath: temporary.path) }
        return try Data(contentsOf: temporary)
    }

    package func writeFile(_ path: String, data: Data) async throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary)
        try await current { _ = try await $0.uploadFile(localPath: temporary.path, remotePath: path) }
    }

    package func rename(_ source: String, to destination: String) async throws {
        try await current { try await $0.rename(oldPath: source, newPath: destination) }
    }

    package func delete(_ path: String, isDirectory: Bool) async throws {
        try await current {
            if isDirectory {
                try await $0.deleteDir(path: path)
            } else {
                try await $0.deleteFile(path: path)
            }
        }
    }

    private func current<T>(_ work: (NativeFtp) async throws -> T) async throws -> T {
        guard let ftp else { throw RemoteSessionError.closed }
        let generation = self.generation
        let value = try await work(ftp)
        guard generation == self.generation else { throw RemoteSessionError.stale }
        return value
    }
}

// MARK: - Local

/// The local filesystem, for the local half of a dual-pane view.
@MainActor @Observable
package final class LocalSession: RemoteSession, FileSystemAdapter {
    package private(set) var generation = 0
    package let capabilities = AdapterCapabilities(move: true, createFile: true, copy: true,
                                                  owner: true, permissions: true)

    package init() {}

    package func close() async { generation += 1 }

    package func homePath() async -> String? {
        FileManager.default.homeDirectoryForCurrentUser.path
    }

    package func list(_ path: String) async throws -> [RemoteEntry] {
        try await detached { try Self.entries(of: path) }
    }

    package func stat(_ path: String) async throws -> RemoteEntry {
        try await detached { try Self.entry(of: path, name: RemotePath.name(of: path)) }
    }

    func removeEmptyDirectory(_ path: String) async throws {
        try await detached {
            guard rmdir(path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    package func listRecursive(_ path: String, maxDepth: Int) async throws -> [RecursiveEntry] {
        try await walk(path, maxDepth: maxDepth)
    }

    package func createDirectory(_ path: String) async throws {
        try await detached {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        }
    }

    package func createFile(_ path: String, data: Data) async throws {
        try await detached {
            guard FileManager.default.createFile(atPath: path, contents: data) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }

    package func readFile(_ path: String) async throws -> Data {
        try await detached { try Data(contentsOf: URL(fileURLWithPath: path)) }
    }

    package func writeFile(_ path: String, data: Data) async throws {
        try await detached { try data.write(to: URL(fileURLWithPath: path)) }
    }

    package func copy(_ source: String, to destination: String) async throws {
        try await detached { try FileManager.default.copyItem(atPath: source, toPath: destination) }
    }

    package func rename(_ source: String, to destination: String) async throws {
        try await detached { try FileManager.default.moveItem(atPath: source, toPath: destination) }
    }

    package func delete(_ path: String, isDirectory: Bool) async throws {
        try await detached { try FileManager.default.removeItem(atPath: path) }
    }

    /// Keeps the blocking `FileManager` calls off the main actor, so a slow
    /// directory does not freeze the window.
    private func detached<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let generation = self.generation
        let value = try await Task.detached { try work() }.value
        guard generation == self.generation else { throw RemoteSessionError.stale }
        return value
    }

    nonisolated private static func entry(of path: String, name: String?) throws -> RemoteEntry {
        // Foundation also fetches extended attributes, which can stall a whole
        // listing on a single item. lstat supplies the columns without following links.
        var info = Darwin.stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { throw RemoteSessionError.notFound(path) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let type = info.st_mode & S_IFMT
        return RemoteEntry(
            path: path,
            name: name ?? RemotePath.name(of: path),
            size: UInt64(clamping: info.st_size),
            modifiedUnix: Int64(info.st_mtimespec.tv_sec),
            permissions: Self.permissions(info.st_mode),
            owner: ownerName(info.st_uid),
            isDirectory: type == S_IFDIR,
            isSymlink: type == S_IFLNK)
    }

    nonisolated private static func ownerName(_ uid: uid_t) -> String? {
        if uid == getuid() { return NSUserName() }
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: max(4096, sysconf(_SC_GETPW_R_SIZE_MAX)))
        return buffer.withUnsafeMutableBufferPointer { bytes in
            guard getpwuid_r(uid, &entry, bytes.baseAddress, bytes.count, &result) == 0,
                  let name = result?.pointee.pw_name else { return nil }
            return String(validatingCString: name)
        }
    }

    nonisolated private static func entries(of path: String) throws -> [RemoteEntry] {
        try FileManager.default.contentsOfDirectory(atPath: path).map { name in
            let full = (path as NSString).appendingPathComponent(name)
            return try entry(of: full, name: name)
        }
    }

    /// The same nine characters `sftp_client::format_permissions` produces.
    nonisolated private static func permissions(_ mode: UInt16) -> String {
        let flags: [(UInt16, Character)] = [
            (0o400, "r"), (0o200, "w"), (0o100, "x"),
            (0o040, "r"), (0o020, "w"), (0o010, "x"),
            (0o004, "r"), (0o002, "w"), (0o001, "x"),
        ]
        return String(flags.map { mode & $0.0 != 0 ? $0.1 : "-" })
    }
}

// MARK: - Transfers

/// Binds one connection to the shared Rust transfer queue.
///
/// Enqueue and cancel requests are coalesced the way `Pane.scheduleWrites()`
/// coalesces terminal input: a single drain task reads the pending cancels
/// first, then the pending inputs, so a burst of UI actions becomes one
/// `enqueue` call.
@MainActor @Observable
package final class TransferBinding {
    package let connectionId: String
    package let connectionName: String?
    /// The last error a drain hit, so the UI can surface it.
    package private(set) var error: String?
    /// Job state changes from the queue, delivered on the main actor.
    var onEvent: ((NativeTransferItem, NativeTransferOutcome?) -> Void)?

    private let queue: NativeTransferQueue
    @ObservationIgnored private var observer: TransferJobObserver?
    @ObservationIgnored private var pendingInputs: [NativeTransferInput] = []
    @ObservationIgnored private var pendingCancels: Set<String> = []
    @ObservationIgnored private var drainTask: Task<Void, Never>?
    @ObservationIgnored private var closed = false

    package init(connectionId: String, connectionName: String?, session: NativeSshSession,
                 queue: NativeTransferQueue = nativeTransferQueue()) async throws {
        self.connectionId = connectionId
        self.connectionName = connectionName
        self.queue = queue
        try await queue.bind(connectionId: connectionId, session: session)
        observer = TransferJobObserver { [weak self] item, outcome in
            Task { @MainActor in self?.onEvent?(item, outcome) }
        }
    }

    package func enqueue(_ input: NativeTransferInput) {
        guard !closed else { return }
        pendingInputs.append(input)
        schedule()
    }

    package func cancel(_ id: String) {
        guard !closed else { return }
        pendingCancels.insert(id)
        schedule()
    }

    /// Waits for this operation's job independently of the ordinary browser submissions.
    func run(_ input: NativeTransferInput, isCancelled: () -> Bool,
             progress: (NativeTransferItem) -> Void) async throws -> NativeTransferOutcome {
        let (events, continuation) = AsyncStream<(NativeTransferItem, NativeTransferOutcome?)>
            .makeStream()
        let observer = TransferJobObserver { item, outcome in
            continuation.yield((item, outcome))
            if outcome != nil { continuation.finish() }
        }
        let ids = try await queue.enqueue(inputs: [input], events: observer)
        guard let id = ids.first else { throw RemoteSessionError.closed }
        if isCancelled() { _ = queue.cancel(id: id) }
        for await (item, outcome) in events {
            progress(item)
            if let outcome { return outcome }
        }
        throw CancellationError()
    }

    /// Unbinds and cancels the connection's jobs; the queue keeps the history.
    package func close() {
        closed = true
        drainTask?.cancel()
        drainTask = nil
        pendingInputs.removeAll()
        pendingCancels.removeAll()
        observer = nil
        queue.unbind(connectionId: connectionId)
    }

    private func schedule() {
        guard drainTask == nil else { return }
        // Finish submitting accepted UI actions even if the browser detaches.
        drainTask = Task {
            while !closed {
                if !pendingCancels.isEmpty {
                    let ids = pendingCancels
                    pendingCancels.removeAll()
                    for id in ids { _ = queue.cancel(id: id) }
                } else if !pendingInputs.isEmpty {
                    let inputs = pendingInputs
                    pendingInputs.removeAll()
                    do {
                        _ = try await queue.enqueue(inputs: inputs, events: observer)
                    } catch {
                        self.error = sshMessage(error)
                    }
                } else {
                    break
                }
            }
            drainTask = nil
        }
    }
}

/// Bridges queue events to Swift. Callers that update UI route them to the main actor.
final class TransferJobObserver: NativeJobObserver, @unchecked Sendable {
    private let handler: @Sendable (NativeTransferItem, NativeTransferOutcome?) -> Void

    init(_ handler: @escaping @Sendable (NativeTransferItem, NativeTransferOutcome?) -> Void) {
        self.handler = handler
    }

    func event(item: NativeTransferItem, outcome: NativeTransferOutcome?) { handler(item, outcome) }
}
