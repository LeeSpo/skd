import Foundation
import Observation

/// The integrated file browser's state.
///
/// One instance per workspace: the bottom panel re-attaches it to whichever pane
/// is active, so switching tabs switches the filesystem with it. Every listing
/// carries the `loadGeneration` it started with, so a slow response for a
/// directory the user already left is dropped instead of overwriting the
/// current one.
@MainActor @Observable
package final class FileBrowserModel {
    package enum SortField: String, CaseIterable, Sendable {
        case name, size, modified, permissions, owner
    }

    package enum SortDirection: Sendable { case ascending, descending }

    /// What a copy or a cut left behind; `isCut` turns paste into a rename.
    package struct Clipboard: Equatable, Sendable {
        package let paths: [String]
        package let isCut: Bool
        package var count: Int { paths.count }
    }

    package private(set) var adapter: (any FileSystemAdapter)?
    package private(set) var currentPath = "/"
    package private(set) var entries: [RemoteEntry] = []
    /// Selected entry paths; `RemoteEntry.id` is its path.
    package var selection: Set<String> = []
    package var selectionAnchor: String?
    package var searchTerm = ""
    package var searchVisible = false
    package var treeVisible = false
    package var followTerminalCwd = true
    package private(set) var clipboard: Clipboard?
    /// The path whose name is being edited in place.
    package var renaming: String?
    /// What the rename field holds, so a redraw does not lose the typing.
    package var renameDraft = ""
    package private(set) var history: [String] = ["/"]
    package private(set) var historyIndex = 0
    package var sortField: SortField = .name
    package var sortDirection: SortDirection = .ascending
    package private(set) var isLoading = false
    package private(set) var error: String?
    /// What the last action did, for the status bar. The toasts carry the same
    /// outcome and disappear on their own.
    package private(set) var message: String?
    package private(set) var tree = FileTreeModel()
    package var directoryOperation: DirectoryOperation?

    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var attachmentGeneration = 0
    private var transferBinding: TransferBinding?

    package init() {}

    package var capabilities: AdapterCapabilities { adapter?.capabilities ?? AdapterCapabilities() }
    package var isAttached: Bool { adapter != nil }
    /// Local entries go to the Trash; a server has none, so it deletes outright.
    package var movesToTrash: Bool { adapter is LocalSession }
    package var canGoBack: Bool { historyIndex > 0 }
    package var canGoForward: Bool { historyIndex < history.count - 1 }
    package var isRootPath: Bool { currentPath == "/" }
    var transferSubmissionError: String? { transferBinding?.error }

    // MARK: - Attachment

    /// Binds the browser to a filesystem and loads its first directory. A
    /// `path` the terminal reported wins over the adapter's home directory.
    package func attach(_ adapter: any FileSystemAdapter, path: String? = nil) async {
        let previous = reset()
        let generation = attachmentGeneration
        await previous?.close()
        guard generation == attachmentGeneration else {
            await (adapter as? any RemoteSession)?.close()
            return
        }
        self.adapter = adapter
        error = nil
        message = nil
        searchTerm = ""
        renaming = nil
        let start: String
        if let path {
            start = path
        } else {
            start = await adapter.homePath() ?? "/"
        }
        guard generation == attachmentGeneration else { return }
        history = [start]
        historyIndex = 0
        await load(start)
        guard generation == attachmentGeneration else { return }
        if error != nil, start != "/" {
            // A home directory that does not exist should not leave the panel
            // empty; the root always lists something.
            error = nil
            history = ["/"]
            historyIndex = 0
            await load("/")
        }
    }

    package func detach() async {
        await reset()?.close()
    }

    func reset() -> (any RemoteSession)? {
        attachmentGeneration += 1
        loadGeneration += 1
        isLoading = false
        // The Rust queue watches the SSH transport. Detaching a browser releases
        // its SFTP channel without cancelling the SSH tab's queued jobs.
        transferBinding = nil
        directoryOperation?.cancel()
        directoryOperation = nil
        let previous = adapter
        adapter = nil
        entries = []
        selection = []
        selectionAnchor = nil
        clipboard = nil
        renaming = nil
        error = nil
        message = nil
        currentPath = "/"
        history = ["/"]
        historyIndex = 0
        tree.reset()
        return previous as? any RemoteSession
    }

    // MARK: - Loading

    package func load(_ path: String, preservingOnError: Bool = false) async {
        guard let adapter else { return }
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        error = nil
        do {
            let listed = try await adapter.list(path)
            guard generation == loadGeneration else { return }
            entries = listed
            currentPath = path
            selection.formIntersection(Set(listed.map(\.path)))
            if let anchor = selectionAnchor, !listed.contains(where: { $0.path == anchor }) {
                selectionAnchor = nil
            }
            tree.sync(to: path, adapter: adapter)
        } catch {
            guard generation == loadGeneration else { return }
            if !preservingOnError { entries = [] }
            self.error = message(for: error)
        }
        if generation == loadGeneration { isLoading = false }
    }

    package func refresh() async {
        await load(currentPath, preservingOnError: true)
    }

    /// `navigateTo` in the integrated browser: the forward entries are dropped
    /// and the selection is cleared, because it means nothing in a new directory.
    package func navigate(to path: String) async {
        guard path != currentPath else { return }
        history = Array(history.prefix(historyIndex + 1)) + [path]
        historyIndex = history.count - 1
        clearSelection()
        renaming = nil
        await load(path)
    }

    package func goBack() async {
        guard canGoBack else { return }
        historyIndex -= 1
        clearSelection()
        await load(history[historyIndex])
    }

    package func goForward() async {
        guard canGoForward else { return }
        historyIndex += 1
        clearSelection()
        await load(history[historyIndex])
    }

    package func goUp() async {
        guard !isRootPath else { return }
        await navigate(to: RemotePath.parent(of: currentPath))
    }

    package func goHome() async {
        guard let adapter, let home = await adapter.homePath() else { return }
        await navigate(to: home)
    }

    /// The terminal reported a new working directory. Unlike `navigate(to:)`
    /// this keeps the listing when the directory cannot be read, so a shell that
    /// leaves the exported tree does not blank the panel.
    package func follow(_ directory: String) async {
        guard followTerminalCwd, directory.hasPrefix("/"), directory != currentPath else { return }
        history = [directory]
        historyIndex = 0
        clearSelection()
        await load(directory, preservingOnError: true)
    }

    // MARK: - Listing

    package var visibleEntries: [RemoteEntry] {
        let needle = searchTerm.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = needle.isEmpty
            ? entries
            : entries.filter { $0.name.lowercased().contains(needle) }
        return filtered.sorted(by: precedes)
    }

    package var selectedEntries: [RemoteEntry] {
        visibleEntries.filter { selection.contains($0.path) }
    }

    /// Directories first and a stable name order underneath, so the direction
    /// only ever moves files among files.
    private func precedes(_ lhs: RemoteEntry, _ rhs: RemoteEntry) -> Bool {
        if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
        let result: ComparisonResult
        switch sortField {
        case .name:
            result = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        case .size:
            result = lhs.size == rhs.size ? .orderedSame : (lhs.size < rhs.size ? .orderedAscending : .orderedDescending)
        case .modified:
            // A missing timestamp stays at the end in both directions; the web
            // version compared NaN and kept whatever order it started with.
            switch (lhs.modifiedUnix, rhs.modifiedUnix) {
            case (nil, nil): result = .orderedSame
            case (nil, _): return false
            case (_, nil): return true
            case let (left?, right?):
                result = left == right ? .orderedSame : (left < right ? .orderedAscending : .orderedDescending)
            }
        case .permissions:
            result = (lhs.permissions ?? "").localizedCompare(rhs.permissions ?? "")
        case .owner:
            result = (lhs.owner ?? "").localizedCompare(rhs.owner ?? "")
        }
        guard result != .orderedSame else {
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return sortDirection == .ascending ? result == .orderedAscending : result == .orderedDescending
    }

    // MARK: - Selection

    package func clearSelection() {
        selection.removeAll()
        selectionAnchor = nil
    }

    package func dismissError() { error = nil }

    /// Shows why the browser has no filesystem, without an adapter to load from.
    package func report(_ message: String) async {
        await detach()
        error = message
    }

    package func selectAll() {
        selection = Set(visibleEntries.map(\.path))
        selectionAnchor = nil
    }

    /// A plain click: this entry alone, and it becomes the anchor.
    package func select(_ entry: RemoteEntry) {
        selection = [entry.path]
        selectionAnchor = entry.path
    }

    /// A ⌘- or ⌃-click: toggles the entry and moves the anchor onto it.
    package func toggle(_ entry: RemoteEntry) {
        if selection.contains(entry.path) { selection.remove(entry.path) } else { selection.insert(entry.path) }
        selectionAnchor = entry.path
    }

    /// A shift-click: everything between the anchor and this entry. The anchor
    /// stays where it was, so dragging the shift-click back and forth grows and
    /// shrinks the same range.
    package func extend(to entry: RemoteEntry, additive: Bool = false) {
        let visible = visibleEntries
        guard let anchor = selectionAnchor,
              let from = visible.firstIndex(where: { $0.path == anchor }),
              let to = visible.firstIndex(where: { $0.path == entry.path }) else {
            select(entry)
            return
        }
        let range = from <= to ? from...to : to...from
        let paths = Set(visible[range].map(\.path))
        selection = additive ? selection.union(paths) : paths
    }

    /// A right-click on a row that is not part of the selection selects it
    /// alone, so the menu acts on what the user pointed at.
    package func selectForMenu(_ entry: RemoteEntry) {
        guard !selection.contains(entry.path) else { return }
        select(entry)
    }

    package func sort(by field: SortField) {
        if sortField == field {
            sortDirection = sortDirection == .ascending ? .descending : .ascending
        } else {
            sortField = field
            sortDirection = .ascending
        }
    }

    // MARK: - Mutations

    package func createDirectory(named name: String) async {
        guard let adapter, let name = validName(name) else { return }
        do {
            try await adapter.createDirectory(RemotePath.join(currentPath, name))
            message = "Folder \"\(name)\" created"
            await refresh()
        } catch {
            self.error = message(for: error)
        }
    }

    package func createFile(named name: String) async {
        guard let adapter, capabilities.createFile, let name = validName(name) else { return }
        do {
            try await adapter.createFile(RemotePath.join(currentPath, name), data: Data())
            message = "File \"\(name)\" created"
            await refresh()
        } catch {
            self.error = message(for: error)
        }
    }

    package func beginRename(_ entry: RemoteEntry) {
        renaming = entry.path
        renameDraft = entry.name
    }

    package func rename(_ entry: RemoteEntry, to name: String) async {
        guard let adapter, capabilities.move else { return }
        renaming = nil
        guard let name = validName(name) else {
            error = "Enter a name without \"/\"."
            return
        }
        guard name != entry.name else { return }
        do {
            try await adapter.rename(entry.path, to: RemotePath.join(currentPath, name))
            message = "Renamed to \"\(name)\""
            await refresh()
        } catch {
            self.error = message(for: error)
        }
    }

    /// Deletes one entry at a time, the way the web version does, and leaves
    /// whatever failed selected so it can be retried.
    package func delete(_ targets: [RemoteEntry]) async {
        guard let adapter, !targets.isEmpty else { return }
        let local = adapter as? LocalSession
        var failures: [String] = []
        for entry in targets {
            do {
                if let local {
                    try await local.moveToTrash(entry.path)
                } else {
                    try await adapter.delete(entry.path, isDirectory: entry.isDirectory)
                }
            } catch {
                failures.append(entry.name)
            }
        }
        await refresh()
        let surviving = Set(entries.map(\.path))
        selection = Set(targets.filter { failures.contains($0.name) }.map(\.path))
            .intersection(surviving)
        selectionAnchor = nil
        let done = targets.count - failures.count
        if failures.isEmpty {
            message = local == nil ? "Deleted \(done) item(s)" : "Moved \(done) item(s) to Trash"
        } else {
            let text = local == nil
                ? "Failed to delete \(failures.count) item(s)"
                : "Failed to move \(failures.count) item(s) to Trash"
            let detail = failures.prefix(3).joined(separator: "\n")
            message = text
            error = detail
            ToastCenter.shared.error(text, description: detail)
        }
    }

    package func copySelection() {
        guard capabilities.copy else { return }
        let paths = selectedEntries.map(\.path)
        guard !paths.isEmpty else { return }
        clipboard = Clipboard(paths: paths, isCut: false)
        let text = "\(paths.count) item(s) copied to clipboard"
        message = text
        ToastCenter.shared.success(text)
    }

    package func cutSelection() {
        guard capabilities.move else { return }
        let paths = selectedEntries.map(\.path)
        guard !paths.isEmpty else { return }
        clipboard = Clipboard(paths: paths, isCut: true)
        let text = "\(paths.count) item(s) cut to clipboard"
        message = text
        ToastCenter.shared.success(text)
    }

    /// Pastes into the current directory. The clipboard survives a failure so
    /// the same files can be pasted somewhere else.
    package func paste() async {
        guard let adapter, let clipboard, capabilities.copy else { return }
        var failures: [String] = []
        for path in clipboard.paths {
            let name = RemotePath.name(of: path)
            let destination = RemotePath.join(currentPath, name)
            guard destination != path else { continue }
            do {
                if clipboard.isCut {
                    try await adapter.rename(path, to: destination)
                } else {
                    try await adapter.copy(path, to: destination)
                }
            } catch {
                failures.append(name)
            }
        }
        let verb = clipboard.isCut ? "moved" : "copied"
        let done = clipboard.paths.count - failures.count
        if failures.isEmpty {
            message = "\(done) item(s) \(verb) successfully"
            self.clipboard = nil
        } else {
            let text = "Failed to paste \(failures.count) item(s)"
            let detail = failures.prefix(3).joined(separator: "\n")
            message = text
            error = detail
            ToastCenter.shared.error(text, description: detail)
        }
        await refresh()
    }

    /// `file.name_copy` in the web version; it does not avoid collisions either.
    package func duplicate(_ entry: RemoteEntry) async {
        guard let adapter, capabilities.copy else { return }
        do {
            try await adapter.copy(entry.path, to: RemotePath.join(currentPath, "\(entry.name)_copy"))
            message = "Duplicated \"\(entry.name)\""
            await refresh()
        } catch {
            self.error = message(for: error)
        }
    }

    // MARK: - Transfers

    func presentDirectoryOperation(local: LocalSession, localPath: String, remotePath: String,
                                   direction: NativeDirection = .upload, targets: [RemoteEntry] = [],
                                   ftpQueue: FtpTransferQueue? = nil, connectionName: String? = nil,
                                   localBrowser: FileBrowserModel? = nil) {
        guard directoryOperation == nil, let adapter else { return }
        let sftp = adapter as? SftpSession
        let ftp = adapter as? FtpSession
        guard let id = sftp?.connectionId ?? ftp?.connectionId, sftp != nil || ftpQueue != nil else { return }
        directoryOperation = DirectoryOperation(
            local: local, localPath: localPath, remote: adapter, remotePath: remotePath,
            connectionID: id, connectionName: sftp?.connectionName ?? connectionName,
            direction: direction, targets: targets,
            runFile: { [weak self, weak ftpQueue] input, operation in
                guard let self, self.adapter === adapter else { throw RemoteSessionError.stale }
                if operation.cancellationRequested { throw CancellationError() }
                if let sftp {
                    let binding = try await self.binding(for: sftp)
                    if operation.cancellationRequested { throw CancellationError() }
                    return try await binding.run(input, isCancelled: { operation.cancellationRequested },
                                                 progress: operation.updateProgress)
                }
                guard let ftpQueue else { throw RemoteSessionError.closed }
                return try await ftpQueue.run(input)
            },
            cancelFile: { [weak ftpQueue] id in
                if let ftpQueue { ftpQueue.cancel(id) }
                else { _ = nativeTransferQueue().cancel(id: id) }
            },
            refresh: { [weak self, weak localBrowser] in
                if let self, self.adapter === adapter, !self.isLoading { await self.refresh() }
                if let localBrowser, localBrowser.adapter === local, !localBrowser.isLoading {
                    await localBrowser.refresh()
                }
            })
    }

    func requestUpload(_ urls: [URL], source: NativeTransferSource) async {
        guard let sftp = adapter as? SftpSession else { return }
        let destination = currentPath
        let local = LocalSession()
        var entries: [RemoteEntry] = []
        var failed: [String] = []
        for url in urls where url.isFileURL {
            do { entries.append(try await local.stat(url.path)) }
            catch { failed.append(url.lastPathComponent) }
        }
        guard adapter === sftp else { return }
        if entries.contains(where: \.isDirectory) {
            presentDirectoryOperation(local: local, localPath: "/", remotePath: destination, targets: entries)
        } else {
            await upload(urls: entries.map { URL(fileURLWithPath: $0.path) }, source: source, destination: destination)
        }
        if adapter === sftp, !failed.isEmpty {
            let text = "Could not read \(failed.joined(separator: ", "))"
            showError(text)
            ToastCenter.shared.error(text)
        }
    }

    package func requestDownload(_ targets: [RemoteEntry], into directory: URL) async {
        if targets.contains(where: \.isDirectory) {
            presentDirectoryOperation(local: LocalSession(), localPath: directory.path, remotePath: currentPath,
                                      direction: .download, targets: targets)
        } else {
            await download(targets, into: directory)
        }
    }

    /// Uploads what Finder dropped, or what the upload panel returned. Files go
    /// through the transfer queue when the adapter has one, so they show up
    /// with progress; everything else round-trips through the adapter.
    package func upload(urls: [URL], source: NativeTransferSource = .finder, destination: String? = nil) async {
        let files = urls.filter(\.isFileURL)
        guard let adapter, !files.isEmpty else { return }
        let destination = destination ?? currentPath
        let local = LocalSession()
        var failures: [String] = []
        for url in files {
            guard self.adapter === adapter else { return }
            do {
                try await upload(url, from: local, into: destination, through: adapter, source: source)
            } catch {
                failures.append(url.lastPathComponent)
            }
        }
        guard self.adapter === adapter else { return }
        if currentPath == destination, !isLoading { await refresh() }
        guard self.adapter === adapter else { return }
        if failures.isEmpty {
            message = adapter.capabilities.transfer ? "Submitted \(files.count) item(s)" : "Copied \(files.count) item(s)"
        } else {
            let text = "Failed to upload \(failures.count) item(s)"
            let detail = failures.prefix(3).joined(separator: "\n")
            message = text
            error = detail
            ToastCenter.shared.error(text, description: detail)
        }
    }

    func showError(_ message: String) { error = message }

    private func upload(_ url: URL, from local: LocalSession, into destination: String,
                        through adapter: any FileSystemAdapter, source: NativeTransferSource) async throws {
        let entry = try await local.stat(url.path)
        let root = RemotePath.join(destination, url.lastPathComponent)
        guard entry.isDirectory else {
            try await uploadFile(url.path, to: root, through: adapter, source: source)
            return
        }
        let walked = try await local.listRecursive(url.path, maxDepth: .max)
        try await ensureUploadDirectory(root, through: adapter)
        for entry in walked where entry.isDirectory {
            try await ensureUploadDirectory(RemotePath.join(root, entry.relativePath), through: adapter)
        }
        for entry in walked where !entry.isDirectory {
            try await uploadFile(url.path + "/" + entry.relativePath,
                                 to: RemotePath.join(root, entry.relativePath), through: adapter, source: source)
        }
    }

    private func ensureUploadDirectory(_ path: String, through adapter: any FileSystemAdapter) async throws {
        guard self.adapter === adapter else { throw RemoteSessionError.stale }
        do {
            try await adapter.createDirectory(path)
        } catch {
            guard (try? await adapter.stat(path))?.isDirectory == true else { throw error }
        }
    }

    private func uploadFile(_ localPath: String, to remotePath: String, through adapter: any FileSystemAdapter,
                            source: NativeTransferSource) async throws {
        guard self.adapter === adapter else { throw RemoteSessionError.stale }
        guard adapter.capabilities.transfer, let sftp = adapter as? SftpSession else {
            try await adapter.copy(localPath, to: remotePath)
            return
        }
        let binding = try await binding(for: sftp)
        guard self.adapter === adapter else { throw RemoteSessionError.stale }
        binding.enqueue(NativeTransferInput(
            id: nil, connectionId: sftp.connectionId, connectionName: sftp.connectionName,
            fileName: RemotePath.name(of: localPath), direction: .upload,
            sourcePath: localPath, destinationPath: remotePath,
            totalBytes: (try? FileManager.default.attributesOfItem(atPath: localPath)[.size] as? NSNumber)?.uint64Value,
            source: source, ownerId: nil))
    }

    /// Queues downloads for the selected files; directories are skipped, the
    /// way the web version only offers Download for files.
    package func download(_ targets: [RemoteEntry], into directory: URL) async {
        guard capabilities.transfer, let sftp = adapter as? SftpSession else { return }
        let files = targets.filter { !$0.isDirectory }
        guard !files.isEmpty else { return }
        do {
            let binding = try await binding(for: sftp)
            guard adapter === sftp else { return }
            for entry in files {
                binding.enqueue(NativeTransferInput(
                    id: nil, connectionId: sftp.connectionId, connectionName: sftp.connectionName,
                    fileName: entry.name, direction: .download, sourcePath: entry.path,
                    destinationPath: directory.appending(path: entry.name).path,
                    totalBytes: entry.size, source: .browser, ownerId: nil))
            }
            message = "Queued \(files.count) file(s) for download"
        } catch {
            if adapter === sftp { self.error = message(for: error) }
        }
    }

    private func binding(for sftp: SftpSession) async throws -> TransferBinding {
        if let existing = transferBinding { return existing }
        let created = try await TransferBinding(connectionId: sftp.connectionId,
                                                connectionName: sftp.connectionName, session: sftp.ssh)
        guard adapter === sftp else { throw RemoteSessionError.stale }
        if let existing = transferBinding { return existing }
        transferBinding = created
        return created
    }

    func refreshAfterUploads(_ uploads: [NativeTransferItem]) async {
        guard let sftp = adapter as? SftpSession, !isLoading,
              uploads.contains(where: {
                  $0.connectionId == sftp.connectionId && RemotePath.parent(of: $0.destinationPath) == currentPath
              }) else { return }
        await refresh()
    }

    /// The status bar's File Info line; the web version shows it as a toast.
    package func describe(_ entry: RemoteEntry) {
        message = "File: \(entry.name) · Size: \(entry.isDirectory ? "-" : FileBrowserFormat.size(entry.size))"
            + " · Modified: \(FileBrowserFormat.modified(entry.modifiedUnix))"
            + " · Permissions: \(entry.permissions ?? "-")"
    }

    // MARK: - Helpers

    /// A name is one path component: no separators, and neither `.` nor `..`.
    private func validName(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), trimmed != ".", trimmed != ".." else { return nil }
        return trimmed
    }

    private func message(for error: Error) -> String {
        switch error {
        case RemoteSessionError.stale: return ""
        default: return error.localizedDescription
        }
    }
}

// MARK: - Tree

/// One directory in the tree; `depth` is how far it sits below the root.
package struct FileTreeRow: Identifiable, Equatable {
    package let path: String
    package let name: String
    package let depth: Int
    package var id: String { path }
}

/// The directory tree's expansion state.
///
/// The web version flattens the visible rows and indents them instead of
/// nesting views, which is what lets a directory load its children only when it
/// is opened. `OutlineGroup` cannot do that: it has no expansion binding, so it
/// can only show children that were already fetched.
@MainActor @Observable
package final class FileTreeModel {
    package private(set) var rows: [FileTreeRow] = []
    package private(set) var expanded: Set<String> = ["/"]
    package private(set) var loading: Set<String> = []

    @ObservationIgnored private var children: [String: [RemoteEntry]] = [:]
    @ObservationIgnored private var adapter: (any FileSystemAdapter)?
    /// Bumped whenever the tree is pointed at another filesystem, so a listing
    /// that was already in flight cannot write into the new one.
    @ObservationIgnored private var generation = 0

    package func reset() {
        generation += 1
        adapter = nil
        children = [:]
        expanded = ["/"]
        loading = []
        rows = []
    }

    /// Re-points the tree at a new filesystem and opens every ancestor of
    /// `path`, the way the web tree keeps the current directory in view.
    package func sync(to path: String, adapter: any FileSystemAdapter) {
        if self.adapter !== adapter {
            generation += 1
            children = [:]
            expanded = ["/"]
            loading = []
        }
        self.adapter = adapter
        for ancestor in Self.ancestors(of: path) where !children.keys.contains(ancestor) {
            Task { await load(ancestor) }
        }
        rebuild()
    }

    package func toggle(_ path: String) async {
        if expanded.contains(path) {
            expanded.remove(path)
            rebuild()
            return
        }
        expanded.insert(path)
        rebuild()
        await load(path)
    }

    private func load(_ path: String) async {
        guard let adapter, !children.keys.contains(path), !loading.contains(path) else { return }
        let generation = self.generation
        loading.insert(path)
        defer { loading.remove(path) }
        guard let listed = try? await adapter.list(path) else { return }
        guard generation == self.generation else { return }
        children[path] = listed.filter(\.isDirectory)
        rebuild()
    }

    private func rebuild() {
        var result: [FileTreeRow] = []
        func walk(_ path: String, depth: Int) {
            for entry in (children[path] ?? []).sorted(by: {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }) {
                result.append(FileTreeRow(path: entry.path, name: entry.name, depth: depth))
                if expanded.contains(entry.path) { walk(entry.path, depth: depth + 1) }
            }
        }
        walk("/", depth: 0)
        rows = result
    }

    /// `/` plus every directory above `path`, outermost first.
    static func ancestors(of path: String) -> [String] {
        var result = ["/"]
        var current = ""
        for component in path.split(separator: "/").dropLast() {
            current += "/\(component)"
            result.append(current)
        }
        return result
    }
}

// MARK: - Formatting

enum FileBrowserFormat {
    /// `formatFileSize` in the web version: two decimals with the trailing
    /// zeros dropped, and no unit past GB.
    static func size(_ bytes: UInt64) -> String {
        guard bytes > 0 else { return "0 B" }
        let units = ["B", "KB", "MB", "GB"]
        let value = Double(bytes)
        let index = min(Int(log(value) / log(1024)), units.count - 1)
        var text = String(format: "%.2f", value / pow(1024, Double(index)))
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return "\(text) \(units[index])"
    }

    static func modified(_ unix: Int64?, time: Date.FormatStyle.TimeStyle = .standard) -> String {
        guard let unix else { return "-" }
        return Date(timeIntervalSince1970: TimeInterval(unix))
            .formatted(date: .numeric, time: time)
    }
}
