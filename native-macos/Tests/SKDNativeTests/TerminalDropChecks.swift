import AppKit
import Foundation
import SKDNative
import SwiftTerm

/// `TerminalInputCapture` in `WorkspaceChecks.swift` is private to that file.
@MainActor
private final class DroppedInputCapture: TerminalViewDelegate {
    var bytes = Data()
    func send(source: TerminalView, data: ArraySlice<UInt8>) { bytes.append(contentsOf: data) }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func scrolled(source: TerminalView, position: Double) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

@MainActor
func terminalDropsInsertShellEscapedPaths() async throws {
    try expect(shellEscapePath("/Users/a/b.txt") == "/Users/a/b.txt"
               && shellEscapePath("/tmp/build_1") == "/tmp/build_1"
               && shellEscapePath("/Users/me/file@v1.2") == "/Users/me/file@v1.2",
               "Safe absolute paths must stay unquoted")
    try expect(shellEscapePath("") == "''", "An empty path must become empty quotes")
    try expect(shellEscapePath("/Users/a/My File.txt") == "'/Users/a/My File.txt'",
               "A path with spaces must be single-quoted")
    try expect(shellEscapePath("/tmp/it's") == "'/tmp/it'\\''s'",
               "Embedded single quotes must be escaped")
    try expect(shellEscapePath("/tmp/a$(x)") == "'/tmp/a$(x)'"
               && shellEscapePath("/tmp/a&b") == "'/tmp/a&b'"
               && shellEscapePath("/tmp/a*") == "'/tmp/a*'",
               "Shell metacharacters must be quoted")
    try expect(formatPathsForShell(["/tmp/a", "/tmp/b c", "/tmp/d"]) == "/tmp/a '/tmp/b c' /tmp/d",
               "Several paths must join with single spaces")
    try expect(formatPathsForShell(["/tmp/a", "", "/tmp/b"]) == "/tmp/a /tmp/b",
               "Empty entries must be dropped")
    try expect(formatPathsForShell([]) == "" && formatPathsForShell([""]) == "",
               "No paths must produce no text")

    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 300),
                                 styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let idle = Pane()
    window.contentView?.addSubview(idle.terminal)
    try expect(idle.terminal.registeredDraggedTypes.contains(.fileURL),
               "The terminal must accept OS file drops")
    let idleInput = DroppedInputCapture()
    idle.terminal.terminalDelegate = idleInput
    idle.insertDroppedPaths(["/tmp/a"])
    try await Task.sleep(for: .milliseconds(100))
    try expect(idleInput.bytes.isEmpty, "A pane without a session must ignore dropped paths")

    let workspace = temporaryWorkspace()
    workspace.openLocalTerminal()
    guard let pane = workspace.activeTab?.pane else {
        throw TestFailure(message: "The local terminal did not create a tab")
    }
    for _ in 0..<200 where workspace.activeTab?.status != .connected {
        try await Task.sleep(for: .milliseconds(10))
    }
    try expect(workspace.activeTab?.status == .connected, "The local terminal did not connect")
    let input = DroppedInputCapture()
    pane.terminal.terminalDelegate = input
    pane.insertDroppedPaths(["/tmp/skd-drop-check", "/tmp/skd drop check"])
    for _ in 0..<200 where input.bytes.isEmpty {
        try await Task.sleep(for: .milliseconds(10))
    }
    try expect(String(decoding: input.bytes, as: UTF8.self)
        .contains("/tmp/skd-drop-check '/tmp/skd drop check'"),
               "A drop must insert the shell-escaped paths at the cursor")
    pane.disconnect()
}
