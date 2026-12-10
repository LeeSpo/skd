import AppKit
import Foundation
import SKDNative

@MainActor
func foldersOpenedByMacOSStartLocalTerminals() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "skd-open-folders-\(UUID().uuidString)", directoryHint: .isDirectory)
    let first = directory.appending(path: "项目 'one' #100%")
    let second = directory.appending(path: "two")
    let file = directory.appending(path: "file.txt")
    try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
    try Data().write(to: file)
    defer { try? FileManager.default.removeItem(at: directory) }

    let queue = OpenFolders()
    try expect(!queue.enqueue([URL(string: "https://localhost/")!, file,
                               directory.appending(path: "missing")]),
               "Non-file URLs, files and missing paths must not be queued")
    try expect(queue.enqueue([first, file]), "A directory URL must be queued")
    try expect(queue.enqueue([second]), "A second directory URL must be queued")
    try expect(queue.hasPending, "The queue must report the pending folders")
    try expect(queue.takePending() == [first.path, second.path], "Folders must drain in order")
    try expect(queue.takePending().isEmpty, "Draining must empty the queue")

    // `RunEvent::Opened` arrives before the launch finishes when a folder starts
    // the app, so the delegate holds it until then.
    let delegate = AppDelegate(workspace: temporaryWorkspace())
    delegate.application(NSApplication.shared, open: [first])
    try expect(!delegate.workspace.hasAnyTabs, "Folders opened before the launch must wait in the queue")

    let workspace = temporaryWorkspace()
    workspace.openLocalTerminal(initialDirectory: first.path)
    guard let pane = workspace.activeTab?.pane else {
        throw TestFailure(message: "The local terminal did not create a tab")
    }
    for _ in 0..<200 where workspace.activeTab?.status != .connected {
        try await Task.sleep(for: .milliseconds(10))
    }
    try expect(workspace.activeTab?.status == .connected, "The local terminal did not connect")
    try expect(workspace.activeTab?.displayName == first.lastPathComponent,
               "The tab must take the opened folder's name")
    try expect(workspace.sendToActiveTerminal("pwd"), "A connected terminal must accept the command")
    let expected = [first.path, first.resolvingSymlinksInPath().path]
    var started = false
    for _ in 0..<200 where !started {
        // A long path wraps across rows, so the rows join before the search.
        let buffer = String(decoding: pane.terminal.getBufferAsData(), as: UTF8.self)
            .replacingOccurrences(of: "\n", with: "")
        started = expected.contains { buffer.contains($0) }
        if !started { try await Task.sleep(for: .milliseconds(10)) }
    }
    try expect(started, "The shell must start in the opened folder")
    pane.disconnect()
}
