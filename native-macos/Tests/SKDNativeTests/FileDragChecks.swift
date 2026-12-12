import AppKit
import SKDNative

@MainActor
func verifyFinderDrag(_ files: DualPaneModel, destination: URL, first: Data, second: Data) async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let local = files.local.browser
    local.selectAll()
    let localWriters = local.dragWriters(for: local.selectedEntries, page: files)
    try expect(board.writeObjects(localWriters), "Local drag could not write to the pasteboard")
    let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
    try expect(urls?.map(\.path) == local.selectedEntries.map(\.path), "A local drag must expose each file URL")

    let remote = files.remote.browser
    await remote.createDirectory(named: "folder")
    let folder = try unwrap(remote.entries.first(where: \.isDirectory), "Missing remote folder")
    remote.select(folder)
    let folderWriters = remote.dragWriters(for: remote.selectedEntries, page: files)
    try expect(folderWriters.count == 1 && folderWriters.first is NSPasteboardItem,
               "A remote folder should support only the panel drop")
    remote.selectAll()
    let writers = remote.dragWriters(for: remote.selectedEntries, page: files)
    try expect(writers.count == 2 && writers.allSatisfy { $0 is NSFilePromiseProvider },
               "Finder should receive a promise per file, skipping the folder")
    board.clearContents()
    try expect(board.writeObjects(writers), "Remote drag could not write to the pasteboard")
    let receivers = try unwrap(board.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver],
                               "AppKit could not read the file promises")
    try expect(receivers.count == 2, "AppKit could not read both promises")
    try expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty,
               "Preparing promises must not download any files")
    remote.clearSelection()
    // A private pasteboard has no dragging session to trigger AppKit's write request.
    // Invoke each delegate with the final filename a receiver would supply.
    for (index, writer) in writers.enumerated() {
        let provider = try unwrap(writer as? NSFilePromiseProvider, "Missing promise")
        let delegate = try unwrap(provider.delegate, "The drag lost its promise delegate")
        let name = delegate.filePromiseProvider(provider, fileNameForType: provider.fileType)
        try expect(name == ["first.txt", "second.txt"][index], "Unexpected promised filename")
        let url = destination.appending(path: "Finder copy \(index) ✓.txt")
        let error = await withCheckedContinuation { continuation in
            delegate.filePromiseProvider(provider, writePromiseTo: url) { continuation.resume(returning: $0) }
        }
        if let error { throw error }
        try expect(try Data(contentsOf: url) == [first, second][index], "The promise ignored Finder's destination")
    }
    let missing = RemoteEntry(path: folder.path + "/missing", name: "missing", size: 1, modifiedUnix: nil,
                              permissions: nil, owner: nil, isDirectory: false, isSymlink: false)
    let failed = try unwrap(remote.dragWriters(for: [missing], page: files).first as? NSFilePromiseProvider,
                            "Missing promise for failure check")
    let delegate = try unwrap(failed.delegate, "Missing file promise delegate")
    let existing = destination.appending(path: "existing.txt")
    try first.write(to: existing)
    let error = await withCheckedContinuation { continuation in
        delegate.filePromiseProvider(failed, writePromiseTo: existing) { continuation.resume(returning: $0) }
    }
    try expect(error != nil, "A failed download must report failure to Finder")
    try expect(try Data(contentsOf: existing) == first, "A failed promise replaced an existing file")
    let names = try FileManager.default.contentsOfDirectory(atPath: destination.path)
    try expect(names.count == 3, "A failed promise left temporary files behind")
    await remote.delete([folder])
}
