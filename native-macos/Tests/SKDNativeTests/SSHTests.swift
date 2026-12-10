import AppKit
import Foundation
import SwiftTerm
import SwiftUI
import SKDNative

private struct TestFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func expect(_ result: Bool, _ message: String) throws {
    guard result else { throw TestFailure(message: message) }
}

@main
struct Checks {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        try await sshBridgeAgainstLocalPTY()
        print("Passed SSH authentication, host trust, PTY resize, Unicode, EOF and reconnect.")
        try layoutRetainsExistingTerminalAcrossSplits()
        print("Passed right/down split geometry, focus and terminal reuse.")
        try await markedTextOnlySendsCommittedBytesToItsOwnTerminal()
        try focusChangeClearsOldComposition()
        print("Passed AppKit marked text, independent UTF-8 commits and focus cleanup.")
        try chromeMatchesOriginalMaterialAndAssets()
        print("Passed AppKit material, light/dark and accessibility colors, and Lucide assets.")
    }
}

private final class Fixture {
    let process: Process
    let request: NativeConnection
    let fingerprint: String

    init(executable: String, port: UInt16? = nil) throws {
        let pipe = Pipe()
        let process = Process()
        self.process = process
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = port.map { [String($0)] } ?? []
        process.standardOutput = pipe
        try process.run()
        do {
            let reader = pipe.fileHandleForReading
            func line() throws -> String {
                var bytes = Data()
                while let byte = try reader.read(upToCount: 1), !byte.isEmpty {
                    if byte == Data([10]) { return String(decoding: bytes, as: UTF8.self) }
                    bytes.append(byte)
                }
                throw TestFailure(message: "SSH fixture did not start")
            }
            let address = try line()
            guard let port = address.split(separator: ":").last.flatMap({ UInt16($0) }) else {
                throw TestFailure(message: "SSH fixture did not print a port")
            }
            let user = String(try line().dropFirst("Username: ".count))
            let password = String(try line().dropFirst("Password: ".count))
            fingerprint = String(try line().dropFirst("Host key: ".count))
            request = NativeConnection(host: "127.0.0.1", port: port, username: user, password: password)
        } catch {
            process.terminate()
            process.waitUntilExit()
            throw error
        }
    }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }

    deinit { stop() }
}

private func readThrough(_ marker: String, from session: NativeSshSession) async throws -> String {
    try await withThrowingTaskGroup(of: String.self) { group in
        group.addTask {
            var output = Data()
            let expected = Data(marker.utf8)
            while let bytes = await session.read() {
                output.append(bytes)
                if output.range(of: expected) != nil {
                    return String(decoding: output, as: UTF8.self)
                }
                if output.count > 512 * 1024 { break }
            }
            throw TestFailure(message: "No SSH output matched \(marker)")
        }
        group.addTask {
            try await Task.sleep(for: .seconds(5))
            await session.close()
            throw TestFailure(message: "Timed out waiting for \(marker)")
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

private func sshBridgeAgainstLocalPTY() async throws {
    guard let executable = ProcessInfo.processInfo.environment["SKD_FIXTURE"] else {
        throw TestFailure(message: "SSH fixture executable is missing")
    }
    let fixture = try Fixture(executable: executable)
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }

    let first = try NativeSshSession(knownHostsDirectory: directory.path)
    let second = try NativeSshSession(knownHostsDirectory: directory.path)
    guard case .unknownHost(let hash) = try await first.connect(request: fixture.request, columns: 80, rows: 24)
    else { throw TestFailure(message: "New SSH host must require confirmation") }
    try expect(hash == fixture.fingerprint, "Host key fingerprint differs")
    try await first.trustHost()
    var wrong = fixture.request
    wrong.password = "wrong"
    do {
        _ = try await first.connect(request: wrong, columns: 80, rows: 24)
        throw TestFailure(message: "An incorrect password was accepted")
    } catch let error as NativeSshError {
        try expect(sshMessage(error).localizedCaseInsensitiveContains("password"), "Wrong password returned the wrong error")
    }

    guard case .connected = try await first.connect(request: fixture.request, columns: 80, rows: 24),
          case .connected = try await second.connect(request: fixture.request, columns: 90, rows: 27)
    else { throw TestFailure(message: "Trusted SSH host did not connect") }

    try await first.resize(columns: 101, rows: 35)
    try await first.write(bytes: Data("sleep .15; stty size; printf 'skd-%s\\n' 'first'\r".utf8))
    let dimensions = try await readThrough("skd-first", from: first)
    try expect(dimensions.contains("35 101"), "PTY dimensions after resize differ")
    let pendingRead = Task { await first.read() }
    await first.close()
    await first.close()
    _ = await pendingRead.value
    let closedOutput = await first.read()
    try expect(closedOutput == nil, "Closed SSH session still returns output")

    try await second.write(bytes: Data("printf 'skd-%s-%s\\n' '第二' '个'\r".utf8))
    let output = try await readThrough("skd-第二-个", from: second)
    try expect(output.contains("skd-第二-个"), "Unicode input did not arrive intact")
    try await second.write(bytes: Data("exit\r".utf8))
    let eof = await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            while await second.read() != nil {}
            return true
        }
        group.addTask {
            do { try await Task.sleep(for: .seconds(5)) } catch { return false }
            await second.close()
            return false
        }
        let closed = await group.next() ?? false
        group.cancelAll()
        return closed
    }
    try expect(eof, "SSH shell exit did not produce EOF")
    await second.close()

    let reconnect = try NativeSshSession(knownHostsDirectory: directory.path)
    try expect(try await reconnect.connect(request: fixture.request, columns: 80, rows: 24) == .connected, "Reconnect did not establish a new PTY")
    await reconnect.close()

    fixture.stop()
    let changed = try Fixture(executable: executable, port: fixture.request.port)
    let third = try NativeSshSession(knownHostsDirectory: directory.path)
    do {
        _ = try await third.connect(request: changed.request, columns: 80, rows: 24)
        throw TestFailure(message: "A changed host key was accepted")
    } catch let error as NativeSshError {
        try expect(sshMessage(error).contains("host key has changed"), "Changed host key returned the wrong error")
    }
    await third.close()
}

@MainActor
private func layoutRetainsExistingTerminalAcrossSplits() throws {
    let workspace = Workspace()
    workspace.container.frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    let first = workspace.active
    workspace.split(right: true)
    let second = workspace.active
    try expect(first !== second, "Right split did not create a pane")
    let rightSplit = workspace.container.subviews.first as? NSSplitView
    try expect(rightSplit?.arrangedSubviews.count == 2, "Right split does not contain two views")
    try expect(rightSplit?.arrangedSubviews.allSatisfy { $0.frame.width > 300 } == true, "Right split collapsed a pane")
    workspace.split(right: false)
    let third = workspace.active
    try expect(second !== third, "Down split did not create a pane")
    guard let downSplit = rightSplit?.arrangedSubviews.last as? NSSplitView,
          downSplit.arrangedSubviews.count == 2 else {
        throw TestFailure(message: "Down split is missing its two views")
    }
    let (firstY, secondY) = (downSplit.arrangedSubviews[0].frame.midY, downSplit.arrangedSubviews[1].frame.midY)
    try expect(downSplit.isFlipped ? firstY < secondY : firstY > secondY, "New pane is not below the original")
    workspace.focus(index: 0)
    try expect(workspace.active === first, "Focus did not move to the original pane")
    workspace.focus(index: 2)
    try expect(workspace.active === third, "Focus did not move to the last pane")
    workspace.closeActive()
    try expect(workspace.active === second, "Closing a split did not focus its sibling")
    workspace.focus(index: 0)
    try expect(workspace.active.terminal === first.terminal, "Original terminal was replaced")
    workspace.focus(index: 1)
    workspace.closeActive()
    workspace.container.layoutSubtreeIfNeeded()
    let survivor = workspace.container.subviews.first
    try expect(workspace.active === first, "Closing the last split changed the remaining session")
    try expect(survivor?.frame == workspace.container.bounds,
               "Remaining pane frame: \(String(describing: survivor?.frame)); container: \(workspace.container.bounds)")
    try expect(survivor?.isHidden == false, "Remaining pane was hidden")
    try expect(survivor?.subviews.first?.frame.size == workspace.container.bounds.size,
               "Remaining pane's hosting view frame: \(String(describing: survivor?.subviews.first?.frame))")
}

@MainActor
private final class TerminalInputCapture: TerminalViewDelegate {
    var bytes = Data()
    func send(source: TerminalView, data: ArraySlice<UInt8>) { bytes.append(contentsOf: data) }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func scrolled(source: TerminalView, position: Double) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

@MainActor
private func markedTextOnlySendsCommittedBytesToItsOwnTerminal() async throws {
    let first = TerminalView(frame: CGRect(x: 0, y: 0, width: 480, height: 300))
    let second = TerminalView(frame: first.frame)
    let firstInput = TerminalInputCapture()
    let secondInput = TerminalInputCapture()
    first.terminalDelegate = firstInput
    second.terminalDelegate = secondInput
    let insertion = NSRange(location: NSNotFound, length: 0)

    first.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: insertion)
    try expect(first.hasMarkedText(), "AppKit did not keep marked text")
    try expect(firstInput.bytes.isEmpty, "Marked text reached the terminal before commit")
    first.insertText("你好", replacementRange: insertion)
    second.insertText("世界", replacementRange: insertion)
    for _ in 0..<30 {
        if !firstInput.bytes.isEmpty && !secondInput.bytes.isEmpty { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    try expect(!first.hasMarkedText(), "Marked text survived commit")
    try expect(firstInput.bytes == Data("你好".utf8), "First pane did not receive exactly one UTF-8 commit")
    try expect(secondInput.bytes == Data("世界".utf8), "Second pane did not receive exactly one UTF-8 commit")
}

@MainActor
private func focusChangeClearsOldComposition() throws {
    let first = TerminalView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
    let second = TerminalView(frame: CGRect(x: 300, y: 0, width: 300, height: 200))
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 200),
                                 styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView?.addSubview(first)
    window.contentView?.addSubview(second)
    try expect(window.makeFirstResponder(first), "Cannot focus first terminal")
    first.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0),
                        replacementRange: NSRange(location: NSNotFound, length: 0))
    try expect(window.makeFirstResponder(second), "Cannot focus second terminal")
    try expect(!first.hasMarkedText() && !second.hasMarkedText(), "Old terminal retained its composition")
}

@MainActor
private func chromeMatchesOriginalMaterialAndAssets() throws {
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                 styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.installContent(EmptyView())
    let layers = window.contentView?.subviews ?? []
    guard layers.count == 2, let visualEffect = layers.first as? NSVisualEffectView else {
        throw TestFailure(message: "The material must sit behind the content")
    }
    try expect(visualEffect.material == .sidebar, "Expected the original AppKit sidebar material")
    try expect(visualEffect.blendingMode == .behindWindow, "Expected behind-window blending")
    try expect(visualEffect.state == .followsWindowActiveState, "Expected AppKit to follow window activation")

    let workspace = Workspace()
    workspace.appearance.attach(to: window)
    try expect(window.appearance?.name == .darkAqua, "Dark theme did not reach AppKit")
    workspace.appearance.theme = .light
    try expect(window.appearance?.name == .aqua, "Light theme did not reach AppKit")
    workspace.appearance.theme = .automatic
    try expect(window.appearance == nil, "Automatic theme must inherit the system appearance")

    let dark = ChromeColors(palette: .cupertino, dark: true)
    let light = ChromeColors(palette: .cupertino, dark: false)
    let reduced = ChromeColors(palette: .cupertino, dark: true, reduceTransparency: true)
    let contrast = ChromeColors(palette: .cupertino, dark: false, increaseContrast: true)
    try expect(dark.sidebarOpacity == 0.46 && light.sidebarOpacity == 0.58, "Sidebar tint differs from Tauri")
    try expect(dark.sidebar == rgb(0x242426) && light.sidebar == rgb(0xeeeef0), "Sidebar tokens differ")
    try expect(dark.terminalBackground == rgb(0x161618) && light.terminalBackground == rgb(0xffffff),
               "Terminal backgrounds differ")
    try expect(!reduced.usesMaterial && reduced.sidebarOpacity == 1, "Reduce Transparency needs an opaque sidebar")
    try expect(!contrast.usesMaterial && contrast.sidebarOpacity == 1, "Increase Contrast needs an opaque sidebar")
    try expect(ChromeIcon.allCases.allSatisfy { $0.image?.size == NSSize(width: 24, height: 24) },
               "Missing or invalid Lucide SVG resource")
}

private func rgb(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}
