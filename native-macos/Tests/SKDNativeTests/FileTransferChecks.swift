import AppKit
import Foundation
import SKDNative

@MainActor
func sftpAdapterRoundTripsAgainstFixture() async throws {
    guard let executable = ProcessInfo.processInfo.environment["SKD_FIXTURE"] else {
        throw TestFailure(message: "SSH fixture executable is missing")
    }
    let fixture = try Fixture(executable: executable)
    defer { fixture.stop() }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }

    let session = try await connectToFixture(fixture, knownHosts: directory)
    let adapter = try await SftpSession(connectionId: "fixture", ssh: session)
    let root = FileManager.default.temporaryDirectory
        .appending(path: "skd-adapter-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    try expect(adapter.capabilities == AdapterCapabilities(move: true, createFile: true, copy: true,
                                                           permissions: true, transfer: true),
               "Unexpected SFTP capabilities: \(adapter.capabilities)")
    try expect(adapter.identity == ObjectIdentifier(adapter), "The session identity is not its own object")

    let nested = root.appending(path: "nested", directoryHint: .isDirectory)
    try await adapter.createDirectory(nested.path)
    let payload = Data("skd adapter 往返 ✓".utf8)
    let file = root.appending(path: "hello.txt")
    try await adapter.createFile(file.path, data: payload)

    let listing = try await adapter.list(root.path)
    try expect(Set(listing.map(\.name)) == ["hello.txt", "nested"],
               "list returned \(listing.map(\.name).sorted())")
    let entry = try await adapter.stat(file.path)
    try expect(entry.path == file.path && entry.name == "hello.txt" && !entry.isDirectory,
               "stat returned \(entry)")
    try expect(entry.size == UInt64(payload.count) && entry.permissions?.count == 9,
               "stat returned \(entry.size) bytes and permissions \(entry.permissions ?? "nil")")
    try expect(entry.owner == nil, "SFTP cannot report an owner")
    try expect((try await adapter.readFile(file.path)) == payload, "readFile returned different bytes")

    try await adapter.writeFile(nested.appending(path: "deep.txt").path, data: Data("deep".utf8))
    let recursive = try await adapter.listRecursive(root.path, maxDepth: 2)
    try expect(Set(recursive.map(\.relativePath)) == ["hello.txt", "nested", "nested/deep.txt"],
               "listRecursive returned \(recursive.map(\.relativePath).sorted())")
    try expect((try await adapter.listRecursive(root.path, maxDepth: 0)).isEmpty,
               "A depth of 0 must list nothing")

    let copy = root.appending(path: "copy.txt")
    try await adapter.copy(file.path, to: copy.path)
    try expect((try await adapter.readFile(copy.path)) == payload, "copy did not duplicate the bytes")

    let renamed = root.appending(path: "renamed.txt")
    try await adapter.rename(copy.path, to: renamed.path)
    try expect(FileManager.default.fileExists(atPath: renamed.path), "rename did not move the file")

    try await adapter.delete(renamed.path, isDirectory: false)
    try await adapter.delete(nested.appending(path: "deep.txt").path, isDirectory: false)
    try await adapter.delete(nested.path, isDirectory: true)
    try expect((try await adapter.list(root.path)).map(\.name) == ["hello.txt"],
               "delete left entries behind")

    await adapter.close()
    do {
        _ = try await adapter.list(root.path)
        throw TestFailure(message: "A closed session still listed a directory")
    } catch RemoteSessionError.closed {
    }
    await session.close()
}

@MainActor
func localAdapterRoundTripsInATemporaryDirectory() async throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "skd-local-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let adapter = LocalSession()
    try expect(adapter.capabilities == AdapterCapabilities(move: true, createFile: true, copy: true,
                                                           owner: true, permissions: true),
               "Unexpected local capabilities: \(adapter.capabilities)")

    let nested = root.appending(path: "nested", directoryHint: .isDirectory)
    try await adapter.createDirectory(nested.path)
    let payload = Data("skd local 往返 ✓".utf8)
    let file = root.appending(path: "hello.txt")
    try await adapter.createFile(file.path, data: payload)

    let listing = try await adapter.list(root.path)
    try expect(Set(listing.map(\.name)) == ["hello.txt", "nested"],
               "list returned \(listing.map(\.name).sorted())")
    let entry = try await adapter.stat(file.path)
    try expect(!entry.isDirectory && entry.size == UInt64(payload.count), "stat returned \(entry)")
    try expect(entry.owner == NSUserName(), "Local files should show their owner's account name")
    let link = root.appending(path: "link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: nested)
    let linked = try await adapter.list(root.path).first { $0.name == "link" }
    try expect(linked?.isSymlink == true && linked?.isDirectory == false,
               "Listing a directory symlink should leave it as a link")
    try FileManager.default.removeItem(at: link)
    do {
        _ = try await adapter.stat(link.path)
        throw TestFailure(message: "A removed link should not exist")
    } catch RemoteSessionError.notFound {}
    try expect(entry.permissions?.count == 9, "stat returned permissions \(entry.permissions ?? "nil")")
    try expect(entry.modifiedUnix != nil, "stat must carry a Unix timestamp")
    try expect((try await adapter.readFile(file.path)) == payload, "readFile returned different bytes")

    try await adapter.writeFile(nested.appending(path: "deep.txt").path, data: Data("deep".utf8))
    let recursive = try await adapter.listRecursive(root.path, maxDepth: 2)
    try expect(Set(recursive.map(\.relativePath)) == ["hello.txt", "nested", "nested/deep.txt"],
               "listRecursive returned \(recursive.map(\.relativePath).sorted())")

    let copy = root.appending(path: "copy.txt")
    try await adapter.copy(file.path, to: copy.path)
    try expect((try await adapter.readFile(copy.path)) == payload, "copy did not duplicate the bytes")

    let renamed = root.appending(path: "renamed.txt")
    try await adapter.rename(copy.path, to: renamed.path)
    try expect(!FileManager.default.fileExists(atPath: copy.path)
               && FileManager.default.fileExists(atPath: renamed.path),
               "rename did not move the file")

    try await adapter.delete(renamed.path, isDirectory: false)
    try await adapter.delete(nested.appending(path: "deep.txt").path, isDirectory: false)
    try await adapter.delete(nested.path, isDirectory: true)
    try expect((try await adapter.list(root.path)).map(\.name) == ["hello.txt"],
               "delete left entries behind")

    await adapter.close()
}

@MainActor
func transferBindingCoalescesABurstOfDownloads() async throws {
    guard let executable = ProcessInfo.processInfo.environment["SKD_FIXTURE"] else {
        throw TestFailure(message: "SSH fixture executable is missing")
    }
    let fixture = try Fixture(executable: executable)
    defer { fixture.stop() }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }

    let session = try await connectToFixture(fixture, knownHosts: directory)
    let adapter = try await SftpSession(connectionId: "fixture", ssh: session)
    let root = FileManager.default.temporaryDirectory
        .appending(path: "skd-transfer-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let payload = Data("skd transfer 往返 ✓".utf8)
    let remote = root.appending(path: "remote.txt")
    try await adapter.createFile(remote.path, data: payload)

    let first = root.appending(path: "first.txt")
    let second = root.appending(path: "second.txt")
    let binding = try await TransferBinding(connectionId: "fixture", connectionName: "Fixture",
                                            session: session)
    defer { binding.close() }

    for destination in [first, second] {
        binding.enqueue(NativeTransferInput(
            id: nil, connectionId: "fixture", connectionName: "Fixture", fileName: "remote.txt",
            direction: .download, sourcePath: remote.path, destinationPath: destination.path,
            totalBytes: UInt64(payload.count), source: .browser, ownerId: nil))
    }

    let queue = nativeTransferQueue()
    var items: [NativeTransferItem] = []
    let deadline = Date().addingTimeInterval(20)
    while Date() < deadline {
        items = queue.snapshot().items.filter { $0.connectionId == "fixture" }
        if items.count == 2, items.allSatisfy({ $0.status == .completed || $0.status == .failed }) {
            break
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    try expect(items.count == 2, "The batch did not produce two jobs: \(items.map(\.status))")
    try expect(items.allSatisfy { $0.status == .completed },
               "A download did not complete: \(items.map { "\($0.fileName): \($0.error ?? "ok")" })")
    try expect(binding.error == nil, "The drain reported \(binding.error ?? "")")
    try expect((try Data(contentsOf: first)) == payload && (try Data(contentsOf: second)) == payload,
               "A downloaded file has the wrong bytes")

    await adapter.close()
    await session.close()
}

@MainActor
func transferQueueRunsFixtureJobs() async throws {
    guard let executable = ProcessInfo.processInfo.environment["SKD_FIXTURE"] else {
        throw TestFailure(message: "SSH fixture executable is missing")
    }
    let fixture = try Fixture(executable: executable, sftpDelay: 20)
    defer { fixture.stop() }
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let remote = root.appending(path: "remote")
    let downloads = root.appending(path: "downloads")
    for directory in [remote, downloads] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let payload = Data(repeating: 0x73, count: 4 * 1024 * 1024)
    let source = root.appending(path: "test.bin")
    try payload.write(to: source)
    let remoteFile = remote.appending(path: source.lastPathComponent)
    let downloaded = downloads.appending(path: source.lastPathComponent)
    let connectionId = UUID().uuidString
    let ssh = try await connectToFixture(fixture, knownHosts: root.appending(path: "trust"))
    let queue = nativeTransferQueue()
    let model = TransferQueueModel(queue: queue)
    let browser = FileBrowserModel()

    func waitFor(_ description: String, where matches: (NativeTransferItem) -> Bool) async throws -> NativeTransferItem {
        let deadline = ContinuousClock.now + .seconds(12)
        repeat {
            model.refresh()
            if let item = model.items.first(where: { $0.connectionId == connectionId && matches($0) }) {
                return item
            }
            try await Task.sleep(for: .milliseconds(15))
        } while ContinuousClock.now < deadline
        let statuses = model.items.filter { $0.connectionId == connectionId }.map(\.status)
        throw TestFailure(message: "Timed out waiting for \(description): \(statuses)")
    }

    let sftp = try await SftpSession(connectionId: connectionId, connectionName: "Slow fixture", ssh: ssh)
    await browser.attach(sftp, path: remote.path)
    await browser.upload(urls: [source])
    let upload = try await waitFor("upload progress") {
        $0.direction == .upload && $0.status == .transferring && $0.progress > 0 && $0.speed > 0
    }
    try expect(upload.connectionName == "Slow fixture" && upload.source == .finder,
               "Browser uploads must carry the visible connection name and source")
    model.clearCompleted()
    try expect(model.items.contains { $0.id == upload.id }, "Clear must keep active jobs")
    await browser.detach()
    try await queue.bind(connectionId: connectionId, session: ssh)
    _ = try await waitFor("upload completion after browsing detaches") { $0.id == upload.id && $0.status == .completed }
    try expect(try Data(contentsOf: remoteFile) == payload, "The completed upload has the wrong bytes")

    let reopened = try await SftpSession(connectionId: connectionId, connectionName: "Slow fixture", ssh: ssh)
    await browser.attach(reopened, path: remote.path)
    await browser.download(browser.entries, into: downloads)
    let download = try await waitFor("download progress") {
        $0.direction == .download && $0.status == .transferring && $0.bytesTransferred > 0 &&
            $0.bytesTransferred < payload.count && $0.speed > 0
    }
    model.cancel(download.id)
    _ = try await waitFor("download cancellation") { $0.id == download.id && $0.status == .cancelled }
    await model.retry(download.id, on: ssh)
    _ = try await waitFor("cancelled download retry") {
        $0.direction == .download && $0.id != download.id && $0.status == .completed
    }
    try expect(try Data(contentsOf: downloaded) == payload, "The retried download has the wrong bytes")

    let missing = root.appending(path: "missing")
    let recoveredFile = missing.appending(path: source.lastPathComponent)
    await browser.download(browser.entries, into: missing)
    let failed = try await waitFor("download failure") { $0.destinationPath == recoveredFile.path && $0.status == .failed }
    try expect(failed.error?.isEmpty == false, "Failed jobs must include their error")
    try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
    await model.retry(failed.id, on: ssh)
    _ = try await waitFor("failed download retry") {
        $0.destinationPath == recoveredFile.path && $0.id != failed.id && $0.status == .completed
    }
    try expect(try Data(contentsOf: recoveredFile) == payload, "Retry after fixing the destination did not write the file")

    let folder = remote.appending(path: "project")
    let nestedDownload = downloads.appending(path: "project")
    for directory in [folder, nestedDownload] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }
    try payload.write(to: folder.appending(path: "large.bin"))
    let original = Data("keep this until the new file arrives".utf8)
    let replacement = nestedDownload.appending(path: "large.bin")
    try original.write(to: replacement)
    await browser.refresh()
    let entry = try unwrap(browser.entries.first { $0.name == "project" }, "Missing folder in integrated file panel")
    await browser.requestDownload([entry], into: downloads)
    let operation = try unwrap(browser.directoryOperation, "Folder download must open from the integrated browser")
    operation.overwrite = true
    operation.start()
    let staged = try await waitFor("directory download progress") {
        $0.source == .directory && $0.status == .transferring && $0.bytesTransferred > 0
    }
    try expect(staged.ownerId == operation.id && (try Data(contentsOf: replacement)) == original,
               "A running folder transfer must keep its existing destination and carry its operation ID")
    operation.cancel()
    _ = try await waitFor("directory download cancellation") { $0.id == staged.id && $0.status == .cancelled }
    try await waitForDirectoryOperation(operation, phase: .cancelled)
    try expect(try Data(contentsOf: replacement) == original, "Cancelling a folder download damaged the original")
    try expect(try FileManager.default.contentsOfDirectory(atPath: nestedDownload.path) == ["large.bin"],
               "Cancelling a folder download left a staging file")
    await model.retry(staged.id, on: ssh)
    _ = try await waitFor("staged download retry") {
        $0.source == .directory && $0.id != staged.id && $0.status == .completed
    }
    try expect(try Data(contentsOf: replacement) == payload, "The queue could not retry a cancelled folder transfer")

    model.clearCompleted()
    try expect(model.items.allSatisfy { $0.connectionId != connectionId }, "Clear must remove finished queue rows")
    await browser.detach()
    await ssh.close()
}

@MainActor
func fileBrowserAgainstFixture() async throws {
    guard let executable = ProcessInfo.processInfo.environment["SKD_FIXTURE"] else {
        throw TestFailure(message: "SSH fixture executable is missing")
    }
    let fixture = try Fixture(executable: executable)
    defer { fixture.stop() }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }

    let session = try await connectToFixture(fixture, knownHosts: directory)
    let root = FileManager.default.temporaryDirectory
        .appending(path: "skd-browser-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let local = LocalSession()
    for name in ["beta", "alpha"] {
        try await local.createDirectory(root.appending(path: name).path)
    }
    try await local.createFile(root.appending(path: "b.txt").path, data: Data("b".utf8))
    try await local.createFile(root.appending(path: "A.txt").path, data: Data("aaa".utf8))

    let adapter = try await SftpSession(connectionId: "fixture", ssh: session)
    let model = FileBrowserModel()
    await model.attach(adapter, path: root.path)
    try expect(model.error == nil, "attach reported \(model.error ?? "")")
    try expect(model.capabilities == adapter.capabilities, "The browser lost the adapter's capabilities")
    try expect(await adapter.homePath()?.hasPrefix("/") == true,
               "The SFTP adapter must resolve a home directory")

    // Directories first, then a case-insensitive name order.
    try expect(model.visibleEntries.map(\.name) == ["alpha", "beta", "A.txt", "b.txt"],
               "name ascending returned \(model.visibleEntries.map(\.name))")
    model.sort(by: .name)
    try expect(model.visibleEntries.map(\.name) == ["beta", "alpha", "b.txt", "A.txt"],
               "name descending returned \(model.visibleEntries.map(\.name))")
    model.sort(by: .size)
    try expect(model.visibleEntries.map(\.name) == ["alpha", "beta", "b.txt", "A.txt"],
               "size ascending returned \(model.visibleEntries.map(\.name))")
    model.sortField = .name
    model.sortDirection = .ascending

    model.searchTerm = "a"
    try expect(model.visibleEntries.map(\.name) == ["alpha", "beta", "A.txt"],
               "the filter returned \(model.visibleEntries.map(\.name))")
    model.searchTerm = ""

    let visible = model.visibleEntries
    let alpha = visible[0], upper = visible[2], lower = visible[3]
    model.select(alpha)
    try expect(model.selection == [alpha.path] && model.selectionAnchor == alpha.path,
               "a plain click did not select the entry alone")
    model.toggle(lower)
    try expect(model.selection == [alpha.path, lower.path], "⌘-click did not add the entry")
    model.extend(to: upper)
    try expect(model.selection == [upper.path, lower.path],
               "shift-click returned \(model.selection.sorted())")
    try expect(model.selectionAnchor == lower.path, "shift-click moved the anchor")
    model.selectAll()
    try expect(model.selection.count == 4 && model.selectionAnchor == nil, "select all returned \(model.selection.count)")
    model.clearSelection()
    try expect(model.selectedEntries.isEmpty, "clearSelection left entries behind")

    // Navigation keeps a history and drops the selection, which means nothing
    // in another directory.
    model.select(alpha)
    await model.navigate(to: root.appending(path: "alpha").path)
    try expect(model.currentPath == root.appending(path: "alpha").path, "navigate went to \(model.currentPath)")
    try expect(model.selection.isEmpty && model.canGoBack && !model.canGoForward,
               "navigate left the wrong history or selection")
    await model.goBack()
    try expect(model.currentPath == root.path && model.canGoForward, "goBack went to \(model.currentPath)")
    await model.goForward()
    try expect(model.currentPath == root.appending(path: "alpha").path, "goForward went to \(model.currentPath)")
    await model.goUp()
    try expect(model.currentPath == root.path && !model.canGoForward, "goUp went to \(model.currentPath)")

    // Rename, including the names a single path component cannot have.
    let target = model.visibleEntries.first { $0.name == "b.txt" }!
    model.beginRename(target)
    try expect(model.renaming == target.path && model.renameDraft == "b.txt", "beginRename did not seed the draft")
    await model.rename(target, to: "renamed.txt")
    try expect(model.renaming == nil, "rename left the row in edit mode")
    try expect(model.entries.contains { $0.name == "renamed.txt" }, "rename did not land")
    await model.rename(target, to: "../escape")
    try expect(model.error != nil && model.renaming == nil, "A name with a separator was accepted")
    model.dismissError()

    await model.createDirectory(named: "gamma")
    await model.createFile(named: "new.txt")
    try expect(model.entries.contains { $0.name == "gamma" } && model.entries.contains { $0.name == "new.txt" },
               "createDirectory or createFile did not land")

    let doomed = model.visibleEntries.filter { $0.name == "renamed.txt" || $0.name == "A.txt" }
    await model.delete(doomed)
    try expect(!model.entries.contains { $0.name == "renamed.txt" || $0.name == "A.txt" },
               "delete left \(model.entries.map(\.name).sorted())")
    try expect(model.selection.isEmpty && model.message == "Deleted 2 item(s)",
               "delete reported \(model.message ?? "nothing")")

    // Copy into a subdirectory, then cut it back out.
    model.select(model.visibleEntries.first { $0.name == "new.txt" }!)
    model.copySelection()
    try expect(model.clipboard?.count == 1 && model.clipboard?.isCut == false, "copy left \(model.clipboard?.count ?? 0)")
    await model.navigate(to: root.appending(path: "gamma").path)
    await model.paste()
    try expect(model.entries.map(\.name) == ["new.txt"] && model.clipboard == nil,
               "paste produced \(model.entries.map(\.name))")
    model.selectAll()
    model.cutSelection()
    try expect(model.clipboard?.isCut == true, "cut did not mark the clipboard")
    await model.navigate(to: root.path)
    await model.paste()
    try expect(model.entries.contains { $0.name == "new.txt" }, "cut and paste did not move the file")
    await model.navigate(to: root.appending(path: "gamma").path)
    try expect(model.entries.isEmpty, "the cut file is still in \(model.currentPath)")

    // Following the terminal resets the history, and only while it is on.
    model.followTerminalCwd = false
    await model.follow(root.path)
    try expect(model.currentPath == root.appending(path: "gamma").path, "follow ran while it was off")
    model.followTerminalCwd = true
    await model.follow(root.appending(path: "alpha").path)
    try expect(model.currentPath == root.appending(path: "alpha").path, "follow did not navigate")
    try expect(model.history.count == 1 && model.historyIndex == 0, "follow left \(model.history.count) history entries")

    await model.detach()
    try expect(!model.isAttached && model.entries.isEmpty, "detach left the browser populated")
    await adapter.close()
    await session.close()
}

@MainActor
func fileBrowserCopiesDroppedFolders() async throws {
    guard let executable = ProcessInfo.processInfo.environment["SKD_FIXTURE"] else {
        throw TestFailure(message: "SSH fixture executable is missing")
    }
    let fixture = try Fixture(executable: executable)
    defer { fixture.stop() }
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let local = LocalSession()
    let source = root.appending(path: "source")
    let folder = source.appending(path: "folder")
    let empty = source.appending(path: "empty")
    let nested = "folder/nested"
    let payload = Data("folder drop ✓".utf8)
    let connectionId = UUID().uuidString
    let localDestination = root.appending(path: "local")
    let remoteDestination = root.appending(path: "remote")
    for path in [folder.appending(path: "nested"), empty, localDestination, remoteDestination] {
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    }
    try await local.createFile(folder.appending(path: "nested/file.txt").path, data: payload)

    let model = FileBrowserModel()
    await model.attach(local, path: localDestination.path)
    await model.upload(urls: [folder, empty])
    try expect(model.error == nil && model.entries.map(\.name).sorted() == ["empty", "folder"],
               "A local drop must refresh the browser and include the empty folder")
    let copied = try await local.readFile(localDestination.appending(path: "\(nested)/file.txt").path)
    try expect(copied == payload, "A local drop did not copy the nested file")

    let ssh = try await connectToFixture(fixture, knownHosts: root.appending(path: "trust"))
    let sftp = try await SftpSession(connectionId: connectionId, ssh: ssh)
    try await sftp.createDirectory(remoteDestination.appending(path: "folder").path)
    await model.attach(sftp, path: remoteDestination.path)
    await model.upload(urls: [folder, empty])
    try expect(model.error == nil, model.error ?? "")
    try expect(try await sftp.stat(remoteDestination.appending(path: "empty").path).isDirectory,
               "An empty SFTP folder drop must create its destination")

    let queue = nativeTransferQueue()
    let deadline = Date().addingTimeInterval(5)
    var item: NativeTransferItem?
    repeat {
        item = queue.snapshot().items.first { $0.connectionId == connectionId }
        if item?.status == .completed || item?.status == .failed { break }
        try await Task.sleep(for: .milliseconds(20))
    } while Date() < deadline
    try expect(item?.status == .completed, "The nested file transfer did not finish: \(item?.error ?? "no error")")
    let uploaded = try await sftp.readFile(remoteDestination.appending(path: "\(nested)/file.txt").path)
    try expect(uploaded == payload, "An SFTP drop did not upload the nested file")
    await model.detach()
    await ssh.close()
}

@MainActor
func standaloneFileTabsAgainstFixtures() async throws {
    guard let executable = ProcessInfo.processInfo.environment["SKD_FIXTURE"] else {
        throw TestFailure(message: "Fixture executable is missing")
    }
    let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let workspace = Workspace(connections: ConnectionStore(directory: base),
                              settings: AppSettings(directory: base))
    defer { workspace.closeAll() }
    workspace.settings.hostKeyVerification = false
    workspace.settings.bottomPanelVisible = true
    workspace.settings.rightPanelVisible = true
    workspace.settings.enableNotifications = false
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 1400, height: 510),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
    window.installContent(WorkspaceChrome(workspace: workspace))
    workspace.openLocalTerminal()
    let terminalPage = workspace.activePageId

    func waitFor(_ description: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw TestFailure(message: "Timed out waiting for \(description)") }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    for protocolName in ["SFTP", "FTP"] {
        let remote = base.appending(path: "\(protocolName)-remote")
        let local = base.appending(path: "\(protocolName)-local")
        let received = base.appending(path: "\(protocolName)-received")
        for directory in [remote, local, received] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let ftp = protocolName == "FTP"
        let fixture = try Fixture(executable: executable, sftpOnly: !ftp, ftpRoot: ftp ? remote : nil)
        defer { fixture.stop() }
        let request = fixture.request
        if ftp {
            let record = ConnectionRecord(name: "FTP fixture", host: request.host, port: Int(request.port),
                                          username: request.username, protocolName: "FTP", authMethod: "anonymous")
            workspace.connections.upsert(record)
            workspace.connect(record)
        } else {
            workspace.connect(ConnectionRequest(host: request.host, port: Int(request.port), username: request.username,
                                                authMethod: "password", password: request.password,
                                                privateKeySource: "path", privateKeyPath: "", privateKeyContent: "",
                                                passphrase: "", compression: true, keepAlive: true,
                                                keepAliveInterval: 60, serverAliveCountMax: 3, protocolName: "SFTP"))
        }
        guard let files = workspace.activeFilePage else { throw TestFailure(message: "\(protocolName) opened a terminal") }
        try expect(workspace.activePane == nil && !workspace.showsBottomPanel &&
                   !workspace.showsPanelShortcuts && !workspace.showsRightPanel,
                   "Standalone file tabs must suppress both terminal panels")
        try await waitFor("\(protocolName) connection") { files.status == .connected || files.status == .disconnected }
        try expect(files.status == .connected, "\(protocolName) did not connect")
        await files.local.navigateTo(local.path)
        await files.remote.navigateTo(ftp ? "/" : remote.path)
        await files.remote.browser.createDirectory(named: "work")
        try expect(files.remote.browser.entries.contains { $0.name == "work" && $0.isDirectory },
                   "\(protocolName) could not create a remote folder")
        let work = remote.appending(path: "work")
        await files.remote.navigateTo(ftp ? "/work" : work.path)
        try expect(workspace.activeFilePage === files, "A terminal connecting in the background stole the active tab")
        let page = workspace.activePageId
        workspace.split(right: true)
        try expect(workspace.activePage.grid.leafIds.count == 1, "A file page must occupy the full workspace")
        workspace.activatePage(terminalPage)
        try expect(workspace.showsBottomPanel && workspace.showsRightPanel, "File tabs should preserve panel settings")
        workspace.activatePage(page)
        try expect(workspace.activeFilePage === files && files.local.getCurrentPath() == local.path,
                   "Returning to the file tab should keep its session and directory")

        let first = Data("first \(protocolName) file ✓".utf8)
        let second = Data("second \(protocolName) file ✓".utf8)
        try first.write(to: local.appending(path: "first.txt"))
        try second.write(to: local.appending(path: "second.txt"))
        await files.local.refresh()
        files.local.selectAll()
        try expect(files.local.getSelectedEntries().count == 2, "The local panel should select both files")
        let uploadDrag = FilePanelDrag(browser: files.local.browser, entry: files.local.getSelectedEntries()[0])
        try expect(uploadDrag.drop(on: files), "Local panel drag was rejected")
        try await waitFor("\(protocolName) uploads") {
            (try? Data(contentsOf: work.appending(path: "first.txt"))) == first &&
            (try? Data(contentsOf: work.appending(path: "second.txt"))) == second
        }

        await files.remote.refresh()
        // With two files on each side, both lists should start on the same baseline
        // even when one side is too narrow for its path and title to fit together.
        let root = try unwrap(window.contentView, "Missing transfer page")
        func firstRows(in view: NSView) -> [NSRect] {
            if let table = view as? NSTableView, table.numberOfRows == 2 {
                return [table.convert(table.rect(ofRow: 0), to: root)]
            }
            return view.subviews.flatMap { firstRows(in: $0) }
        }
        for width in [1400, 1000] {
            window.setContentSize(NSSize(width: width, height: 510))
            try await waitFor("\(protocolName) aligned file rows at \(width) pt") {
                root.layoutSubtreeIfNeeded()
                let rows = firstRows(in: root)
                return rows.count == 2 && abs(rows[0].midY - rows[1].midY) < 1
                    && rows.allSatisfy { $0.height == 27 }
            }
        }
        try await verifyFinderDrag(files, destination: received, first: first, second: second)
        let original = try unwrap(files.remote.browser.entries.first { $0.name == "second.txt" }, "Remote file was not listed")
        await files.remote.browser.rename(original, to: "renamed.txt")
        try expect(files.remote.browser.entries.contains { $0.name == "renamed.txt" },
                   "\(protocolName) could not rename the remote file")
        await files.local.navigateTo(received.path)
        files.remote.selectAll()
        let source = try unwrap(files.remote.getSelectedEntries().first, "Missing remote drag source")
        let downloadDrag = FilePanelDrag(browser: files.remote.browser, entry: source)
        try expect(downloadDrag.drop(on: files), "Remote panel drag was rejected")
        try await waitFor("\(protocolName) downloads") {
            (try? Data(contentsOf: received.appending(path: "first.txt"))) == first &&
            (try? Data(contentsOf: received.appending(path: "renamed.txt"))) == second
        }
        await files.remote.browser.delete(files.remote.browser.entries)
        try expect(files.remote.browser.entries.isEmpty, "\(protocolName) could not delete remote files")
        try await verifyDirectoryOperations(files, local: local, remote: work, received: received, isFTP: ftp)
        try expect(workspace.closeActiveTab() && files.status == .disconnected,
                   "Closing the file tab must disconnect it")
    }
}

@MainActor
private func waitForDirectoryOperation(_ operation: DirectoryOperation, phase: DirectoryOperation.Phase) async throws {
    let deadline = ContinuousClock.now + .seconds(15)
    while operation.phase != phase {
        if operation.phase == .failed || ContinuousClock.now >= deadline {
            throw TestFailure(message: "Expected directory operation \(phase), got \(operation.phase): \(operation.failures)")
        }
        try await Task.sleep(for: .milliseconds(20))
    }
}

@MainActor
private func verifyDirectoryOperations(_ files: DualPaneModel, local: URL, remote: URL, received: URL,
                                       isFTP: Bool) async throws {
    let manager = FileManager.default
    let upload = local.appending(path: "project")
    let remoteProject = remote.appending(path: "project")
    let download = received.appending(path: "project")
    let relative = "nested quiét/payload.txt"
    let payload = Data("nested contents 检查".utf8)
    for directory in [upload.appending(path: "nested quiét/empty"), download.appending(path: "nested quiét")] {
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    try payload.write(to: upload.appending(path: relative))
    let file = upload.appending(path: relative)
    let oldTime = Date(timeIntervalSince1970: 1_700_000_000)
    try manager.setAttributes([.modificationDate: oldTime, .posixPermissions: 0o640], ofItemAtPath: file.path)
    await files.local.navigateTo(local.path)
    let localEntry = try unwrap(files.local.browser.entries.first { $0.name == "project" }, "Could not select local folder")
    await files.transfer(from: .local, entries: [localEntry])
    let uploadOperation = try unwrap(files.remote.browser.directoryOperation, "Folder upload did not open")
    uploadOperation.start()
    try await waitForDirectoryOperation(uploadOperation, phase: .finished)
    try expect(uploadOperation.completedFiles == 1 && uploadOperation.completedFolders == 3 &&
               uploadOperation.failures.isEmpty, "Folder upload failed: \(uploadOperation.failures)")
    let remoteFile = remoteProject.appending(path: relative)
    try expect(try Data(contentsOf: remoteFile) == payload, "Folder upload changed bytes or paths")
    if !isFTP {
        let date = try manager.attributesOfItem(atPath: remoteFile.path)[.modificationDate] as? Date
        try expect(date == oldTime, "SFTP did not preserve the file modification date")
    }
    files.remote.browser.directoryOperation = nil

    let untouched = Data("original file".utf8)
    try untouched.write(to: download.appending(path: relative))
    await files.local.navigateTo(received.path)
    let remoteEntry = try unwrap(files.remote.browser.entries.first { $0.name == "project" }, "Could not select remote folder")
    for overwrite in [false, true] {
        await files.transfer(from: .remote, entries: [remoteEntry])
        let operation = try unwrap(files.remote.browser.directoryOperation, "Folder download did not open")
        operation.overwrite = overwrite
        operation.start()
        try await waitForDirectoryOperation(operation, phase: .finished)
        try expect(operation.failures.isEmpty, "Folder download failed: \(operation.failures)")
        try expect(try Data(contentsOf: download.appending(path: relative)) == (overwrite ? payload : untouched),
                   "Folder download did not respect the overwrite setting")
        files.remote.browser.directoryOperation = nil
    }
    try expect(manager.fileExists(atPath: download.appending(path: "nested quiét/empty").path),
               "Folder download lost an empty nested directory")
    if !isFTP {
        let date = try manager.attributesOfItem(atPath: download.appending(path: relative).path)[.modificationDate] as? Date
        try expect(date == oldTime, "SFTP download did not preserve the file modification date")
    }

    let remoteOnly = remoteProject.appending(path: "nested quiét/remote-only.txt")
    try payload.write(to: remoteOnly)
    let ignored = remoteProject.appending(path: "nested quiét/cache.log")
    try payload.write(to: ignored)
    let conflict = remoteProject.appending(path: "collision")
    try manager.createDirectory(at: conflict, withIntermediateDirectories: false)
    try payload.write(to: conflict.appending(path: "child.txt"))
    try payload.write(to: download.appending(path: "collision"))
    let orphanTree = download.appending(path: "orphan/nested")
    try manager.createDirectory(at: orphanTree, withIntermediateDirectories: true)
    try payload.write(to: orphanTree.appending(path: "remove.txt"))
    let retained = download.appending(path: "keep-local.txt")
    try payload.write(to: retained)
    if !isFTP {
        try manager.createSymbolicLink(at: remoteProject.appending(path: "link.txt"), withDestinationURL: remoteOnly)
    }
    await files.local.navigateTo(download.path)
    await files.remote.navigateTo(isFTP ? "/work/project" : remoteProject.path)

    files.synchronizeDirectories()
    let sync = try unwrap(files.remote.browser.directoryOperation, "Sync did not open")
    sync.options.direction = .download
    sync.options.criteria = isFTP ? .size : .both
    sync.options.exclude += ", *.log"
    sync.options.deleteOrphans = true
    sync.compare()
    try await waitForDirectoryOperation(sync, phase: .review)
    try expect(sync.items.contains { $0.path == relative && $0.action == .identical } &&
               sync.selection.contains("nested quiét/remote-only.txt"),
               "The reverse sync did not compare or select remote files correctly")
    try expect(sync.items.contains { $0.path == "collision" && $0.action == .conflict } &&
               !sync.items.contains { $0.path.hasPrefix("collision/") || $0.path.hasSuffix(".log") },
               "The sync preview did not prune conflicts and exclusions")
    if !isFTP {
        try expect(sync.items.contains { $0.path == "link.txt" && $0.action == .conflict },
                   "Symbolic links should be reported as conflicts")
    }
    try expect(!sync.selection.contains("keep-local.txt") &&
               sync.items.contains { $0.path == "keep-local.txt" && $0.action == .delete },
               "Orphans must require explicit selection")
    for item in sync.items where item.action == .delete && item.path.hasPrefix("orphan") {
        sync.selection.insert(item.path)
    }
    sync.start()
    try await waitForDirectoryOperation(sync, phase: .finished)
    try expect(sync.deleted == 3 && sync.completedFiles == 1 && sync.failures.isEmpty,
               "The sync did not apply the reviewed plan: \(sync.failures)")
    try expect(try Data(contentsOf: download.appending(path: "nested quiét/remote-only.txt")) == payload &&
               manager.fileExists(atPath: retained.path) && !manager.fileExists(atPath: download.appending(path: "orphan").path),
               "Sync must preserve unchecked files and delete selected directories deepest first")

    sync.compare()
    try await waitForDirectoryOperation(sync, phase: .review)
    try expect(sync.selection.isEmpty, "Recomparison proposed unchanged files")
    files.remote.browser.directoryOperation = nil
}

/// Lists `slowPath` only after the model already moved on to `fastPath`, which
/// is what a slow remote listing looks like from the model's side.
@MainActor
private final class SupersededListingAdapter: FileSystemAdapter {
    let inner: LocalSession
    let slowPath: String
    let fastPath: String
    weak var model: FileBrowserModel?
    var capabilities: AdapterCapabilities { inner.capabilities }

    init(_ inner: LocalSession, slowPath: String, fastPath: String) {
        self.inner = inner
        self.slowPath = slowPath
        self.fastPath = fastPath
    }

    func list(_ path: String) async throws -> [RemoteEntry] {
        if path == slowPath { await model?.load(fastPath) }
        return try await inner.list(path)
    }

    func stat(_ path: String) async throws -> RemoteEntry { try await inner.stat(path) }
    func listRecursive(_ path: String, maxDepth: Int) async throws -> [RecursiveEntry] {
        try await inner.listRecursive(path, maxDepth: maxDepth)
    }
    func createDirectory(_ path: String) async throws { try await inner.createDirectory(path) }
    func createFile(_ path: String, data: Data) async throws { try await inner.createFile(path, data: data) }
    func readFile(_ path: String) async throws -> Data { try await inner.readFile(path) }
    func writeFile(_ path: String, data: Data) async throws { try await inner.writeFile(path, data: data) }
    func copy(_ source: String, to destination: String) async throws { try await inner.copy(source, to: destination) }
    func rename(_ source: String, to destination: String) async throws { try await inner.rename(source, to: destination) }
    func delete(_ path: String, isDirectory: Bool) async throws { try await inner.delete(path, isDirectory: isDirectory) }
    func close() async { await inner.close() }
}

@MainActor
func fileBrowserDiscardsASupersededListing() async throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "skd-stale-\(UUID().uuidString)", directoryHint: .isDirectory)
    let slow = root.appending(path: "slow", directoryHint: .isDirectory)
    let fast = root.appending(path: "fast", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: slow, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: fast, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("slow".utf8).write(to: slow.appending(path: "slow.txt"))
    try Data("fast".utf8).write(to: fast.appending(path: "fast.txt"))

    let adapter = SupersededListingAdapter(LocalSession(), slowPath: slow.path, fastPath: fast.path)
    let model = FileBrowserModel()
    adapter.model = model
    await model.attach(adapter, path: fast.path)
    try expect(model.entries.map(\.name) == ["fast.txt"], "attach listed \(model.entries.map(\.name))")

    // The slow listing answers after the browser already left for `fast`.
    await model.load(slow.path)
    try expect(model.currentPath == fast.path, "The superseded listing moved the browser to \(model.currentPath)")
    try expect(model.entries.map(\.name) == ["fast.txt"],
               "The superseded listing overwrote the entries: \(model.entries.map(\.name))")
    try expect(!model.isLoading, "The superseded listing left the browser loading")
    try expect(model.error == nil, "The superseded listing reported \(model.error ?? "")")

    await model.detach()
}
