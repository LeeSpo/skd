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

/// Keeps the checks out of the prototype's real container.
@MainActor
private func temporaryWorkspace() -> Workspace {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "skd-native-checks-\(UUID().uuidString)", directoryHint: .isDirectory)
    return Workspace(connections: ConnectionStore(directory: directory),
                     settings: AppSettings(directory: directory))
}

@main
struct Checks {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        try await sshBridgeAgainstLocalPTY()
        print("Passed SSH authentication, host trust, PTY resize, Unicode, EOF and reconnect.")
        try await connectStagesArriveInOrder()
        print("Passed all seven SSH connect stages in order.")
        try await execReportsBothStreamsAndTheExitStatus()
        print("Passed exec stdout, stderr and exit status.")
        try await sftpRoundTripsFiles()
        print("Passed SFTP list, stat, read, write, rename and delete.")
        try await sftpAdapterRoundTripsAgainstFixture()
        print("Passed the SFTP adapter round trip.")
        try await localAdapterRoundTripsInATemporaryDirectory()
        print("Passed the local adapter round trip.")
        try await transferBindingCoalescesABurstOfDownloads()
        print("Passed the coalesced transfer binding.")
        try await transferQueueRunsFixtureJobs()
        print("Passed native queue upload/download progress, mid-transfer cancel, retry and clear.")
        try await fileBrowserAgainstFixture()
        print("Passed the file browser's browsing, sorting, selection and mutations.")
        try await fileBrowserCopiesDroppedFolders()
        print("Passed file browser folder drops into local and SFTP destinations.")
        try await standaloneFileTabsAgainstFixtures()
        print("Passed standalone SFTP and FTP tabs, dual-pane file operations and transfer round trips.")
        print("Passed recursive folder transfers and directional sync on SFTP and FTP.")
        try await portForwardingAgainstFixture()
        print("Passed port forward bookmarks, auto-start, HTTP forwarding, testing, stop and reconnect.")
        try await monitoringAgainstFixture()
        print("Passed all six monitor feeds over SSH, panel gating, and one GPU probe per session.")
        try await monitorPollRejectsStaleSamples()
        print("Passed monitor polling cancellation, history limit, severity thresholds and panel preferences.")
        try await logMonitoringAgainstFixture()
        print("Passed log discovery, SSH reads, filtering, live tail and the file-browser entry point.")
        try await logMonitoringDiscardsLateReads()
        print("Passed log source and polling cancellation guards.")
        try await remoteEditorAgainstFixture()
        print("Passed remote editor preview, atomic save, stale-edit protection and queued download.")
        try await fileBrowserDiscardsASupersededListing()
        print("Passed the file browser's stale listing guard.")
        try workspacePanelsKeepIndependentPreferences()
        print("Passed workspace panel visibility, Zen mode and size persistence.")
        try pagesGroupsAndTabsFollowTauri()
        print("Passed page/group/tab order, split geometry and close semantics.")
        try await markedTextOnlySendsCommittedBytesToItsOwnTerminal()
        try focusChangeClearsOldComposition()
        print("Passed AppKit marked text, independent UTF-8 commits and focus cleanup.")
        try chromeMatchesOriginalMaterialAndAssets()
        print("Passed AppKit material, light/dark and accessibility colors, and Lucide assets.")
        try palettesDecodeEveryTauriVariant()
        print("Passed palette decoding for the five Tauri palettes.")
        try menuBarMatchesTauri()
        print("Passed menu titles, accelerators and enablement.")
        try shortcutsMatchTauri()
        print("Passed split, focus and sidebar shortcuts.")
        try rebindingShortcutsChangesBehaviour()
        print("Passed rebinding the close and tab shortcuts.")
        try reconnectingALocalTabDoesNotRecurse()
        print("Passed reconnecting a local tab.")
        try await composePaneFollowsTauri()
        print("Passed compose payload shaping, per-connection drafts and terminal delivery.")
        try connectionsAndSettingsFollowTauri()
        print("Passed saved connections, tab naming, menu wiring and settings persistence.")
    }
}

private final class Fixture {
    let process: Process
    let request: NativeConnection
    let fingerprint: String
    let forwardTarget: UInt16?

    init(executable: String, port: UInt16? = nil, sftpDelay: Int? = nil,
         sftpOnly: Bool = false, ftpRoot: URL? = nil, portForwarding: Bool = false,
         execTools: URL? = nil) throws {
        let pipe = Pipe()
        let process = Process()
        self.process = process
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ftpRoot.map { ["--ftp", $0.path] } ?? port.map { [String($0)] } ?? []
        if sftpDelay != nil || sftpOnly || portForwarding || execTools != nil {
            var environment = ProcessInfo.processInfo.environment
            if let sftpDelay { environment["SKD_FIXTURE_SFTP_DELAY_MS"] = String(sftpDelay) }
            if sftpOnly { environment["SKD_FIXTURE_SFTP_ONLY"] = "1" }
            if portForwarding { environment["SKD_FIXTURE_PORT_FORWARD"] = "1" }
            if let execTools { environment["PATH"] = execTools.path + ":" + (environment["PATH"] ?? "/usr/bin:/bin") }
            process.environment = environment
        }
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
            if ftpRoot != nil {
                fingerprint = ""
                request = NativeConnection(host: "127.0.0.1", port: port, username: "anonymous", password: "")
            } else {
                let user = String(try line().dropFirst("Username: ".count))
                let password = String(try line().dropFirst("Password: ".count))
                fingerprint = String(try line().dropFirst("Host key: ".count))
                request = NativeConnection(host: "127.0.0.1", port: port, username: user, password: password)
            }
            forwardTarget = portForwarding ? UInt16(try line().dropFirst("Forward target: ".count)) : nil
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
    let challenge = try await third.connect(request: changed.request, columns: 80, rows: 24)
    guard case .hostKeyChanged(let fingerprint, let expectedFingerprint) = challenge else {
        throw TestFailure(message: "A changed host key must ask for confirmation")
    }
    try expect(!fingerprint.isEmpty && !expectedFingerprint.isEmpty,
               "A changed host key must report both fingerprints")
    try await third.trustHost()
    await third.close()

    let fourth = try NativeSshSession(knownHostsDirectory: directory.path)
    try expect(try await fourth.connect(request: changed.request, columns: 80, rows: 24) == .connected,
               "Trusting a changed key must replace the saved entry")
    await fourth.close()
    changed.stop()
}

private final class StageRecorder: NativeConnectObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    func stage(stage: String) {
        lock.lock()
        recorded.append(stage)
        lock.unlock()
    }

    var stages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

private func connectStagesArriveInOrder() async throws {
    guard let executable = ProcessInfo.processInfo.environment["SKD_FIXTURE"] else {
        throw TestFailure(message: "SSH fixture executable is missing")
    }
    let fixture = try Fixture(executable: executable)
    defer { fixture.stop() }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }

    let session = try NativeSshSession(knownHostsDirectory: directory.path)
    let recorder = StageRecorder()
    let options = NativeSshOptions(timeoutSeconds: 20, keepAliveSeconds: 60,
                                   authMethod: .password(password: fixture.request.password),
                                   hostKeyVerification: false)
    let result = try await session.connectWithObserver(request: fixture.request, columns: 80, rows: 24,
                                                       options: options, observer: recorder,
                                                       keyboardInteractive: nil)
    try expect(result == .connected, "The fixture did not connect")
    await session.close()
    try expect(recorder.stages == ["resolvingDns", "establishingTcp", "sshHandshake",
                                   "verifyingHostKey", "authenticating", "requestingPty",
                                   "connected"],
               "Unexpected connect stages: \(recorder.stages)")
}

/// Connects without a known-hosts entry, so a check only needs the fixture's
/// own credentials.
private func connectToFixture(_ fixture: Fixture, knownHosts: URL) async throws -> NativeSshSession {
    let session = try NativeSshSession(knownHostsDirectory: knownHosts.path)
    let options = NativeSshOptions(timeoutSeconds: 20, keepAliveSeconds: 60,
                                   authMethod: .password(password: fixture.request.password),
                                   hostKeyVerification: false)
    let result = try await session.connectWithObserver(request: fixture.request, columns: 80, rows: 24,
                                                       options: options, observer: nil,
                                                       keyboardInteractive: nil)
    try expect(result == .connected, "The fixture did not connect")
    return session
}

private func execReportsBothStreamsAndTheExitStatus() async throws {
    guard let executable = ProcessInfo.processInfo.environment["SKD_FIXTURE"] else {
        throw TestFailure(message: "SSH fixture executable is missing")
    }
    let fixture = try Fixture(executable: executable)
    defer { fixture.stop() }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }

    let session = try await connectToFixture(fixture, knownHosts: directory)
    let failed = try await session.exec(
        command: "printf 'out-%s\\n' ok; printf 'err-%s\\n' bad >&2; exit 3", timeoutSeconds: 20)
    try expect(failed.stdout.contains("out-ok"), "exec lost stdout: \(failed.stdout)")
    try expect(failed.stderr.contains("err-bad"), "exec lost stderr: \(failed.stderr)")
    try expect(failed.exitCode == 3, "exec reported \(failed.exitCode.map(String.init) ?? "nil") instead of 3")

    let succeeded = try await session.exec(command: "printf 'only-stdout'", timeoutSeconds: 20)
    try expect(succeeded.exitCode == 0, "A successful command did not exit 0")
    try expect(succeeded.stdout == "only-stdout" && succeeded.stderr.isEmpty,
               "A successful command mixed its streams: \(succeeded)")

    let host = try await session.hostInfo()
    try expect(host.family != .unknown, "The remote OS family was not detected")
    try expect(!host.id.isEmpty && !host.prettyName.isEmpty, "The remote OS probe returned no identity")
    await session.close()
}

private func sftpRoundTripsFiles() async throws {
    guard let executable = ProcessInfo.processInfo.environment["SKD_FIXTURE"] else {
        throw TestFailure(message: "SSH fixture executable is missing")
    }
    let fixture = try Fixture(executable: executable)
    defer { fixture.stop() }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }

    let session = try await connectToFixture(fixture, knownHosts: directory)
    let sftp = try await session.sftp()

    let root = FileManager.default.temporaryDirectory
        .appending(path: "skd-sftp-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let nested = root.appending(path: "nested", directoryHint: .isDirectory)
    try await sftp.createDir(path: nested.path)

    let payload = Data("skd sftp 往返 ✓".utf8)
    let file = root.appending(path: "hello.txt")
    let written = try await sftp.writeFile(path: file.path, data: payload)
    try expect(written == UInt64(payload.count), "writeFile reported \(written) bytes")
    try expect((try await sftp.readFile(path: file.path)) == payload, "readFile returned different bytes")

    let entry = try await sftp.stat(path: file.path)
    try expect(entry.name == "hello.txt" && !entry.isDir && entry.size == UInt64(payload.count),
               "stat returned \(entry)")
    try expect(entry.modifiedUnix != nil, "stat must carry a Unix timestamp")

    let listing = try await sftp.listDir(path: root.path)
    try expect(Set(listing.map(\.name)) == ["hello.txt", "nested"],
               "listDir returned \(listing.map(\.name).sorted())")
    try expect(listing.first { $0.name == "nested" }?.isDir == true, "listDir did not mark the directory")

    let deep = nested.appending(path: "deep.txt")
    _ = try await sftp.writeFile(path: deep.path, data: Data("deep".utf8))
    let recursive = try await sftp.listRecursive(path: root.path, maxDepth: 2)
    try expect(Set(recursive.map(\.relativePath)) == ["hello.txt", "nested", "nested/deep.txt"],
               "listRecursive returned \(recursive.map(\.relativePath).sorted())")
    try expect(recursive.allSatisfy { $0.mtimeUnix != nil }, "listRecursive must carry timestamps")

    let renamed = root.appending(path: "renamed.txt")
    try await sftp.rename(oldPath: file.path, newPath: renamed.path)
    try expect(FileManager.default.fileExists(atPath: renamed.path), "rename did not move the file")

    try await sftp.deleteFile(path: renamed.path)
    try expect(!FileManager.default.fileExists(atPath: renamed.path), "deleteFile left the file behind")
    try await sftp.deleteFile(path: deep.path)
    try await sftp.deleteDir(path: nested.path)
    try expect(!FileManager.default.fileExists(atPath: nested.path), "deleteDir left the directory behind")

    await session.close()
}

@MainActor
private func pagesGroupsAndTabsFollowTauri() throws {
    let workspace = temporaryWorkspace()
    workspace.container.frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    try expect(!workspace.hasAnyTabs, "A fresh workspace must start without tabs")
    try expect(workspace.pages.count == 1 && workspace.groups.count == 1, "The default state is one page and one group")

    workspace.openLocalTerminal()
    try expect(workspace.hasAnyTabs, "The local terminal did not create a tab")
    let firstGroup = workspace.activeGroup.id
    try expect(workspace.activeGroup.tabs.count == 1, "An empty focused group must take the new tab")

    workspace.split(right: true)
    let rightGroup = workspace.activeGroup.id
    try expect(rightGroup != firstGroup, "Splitting right did not create a group")
    try expect(workspace.activePage.grid.leafIds == [firstGroup, rightGroup], "Right split order differs")
    try expect(workspace.activeGroup.tabs.isEmpty, "A split must create an empty group")
    workspace.split(right: false)
    let downGroup = workspace.activeGroup.id
    try expect(workspace.activePage.grid.leafIds == [firstGroup, rightGroup, downGroup],
               "Splitting down must append the new pane inside the split")
    workspace.container.layoutSubtreeIfNeeded()
    let rightSplit = workspace.activePage.root as? NSSplitView
    try expect(rightSplit?.arrangedSubviews.allSatisfy { $0.frame.width > 300 } == true, "A split collapsed a pane")

    workspace.focus(index: 0)
    try expect(workspace.activeGroup.id == firstGroup, "Focus did not move to the first group")
    workspace.focus(groupId: downGroup)
    workspace.openLocalTerminal()
    try expect(workspace.activeGroup.tabs.count == 1, "The empty split must take the new tab")
    try expect(workspace.pages.count == 1, "Filling an empty group must not open a page")

    _ = workspace.closeActiveTab()
    try expect(!workspace.activePage.grid.leafIds.contains(downGroup), "Closing the last tab must drop the group")
    try expect(workspace.activePage.grid.leafIds.count == 2, "The split did not collapse")

    workspace.focus(groupId: firstGroup)
    workspace.openLocalTerminal()
    try expect(workspace.pages.count == 2, "A tab in a non-empty group must open a new page")
    try expect(workspace.activePageId == workspace.pages.last?.id, "The new page must become active")
    try expect(workspace.sessions(of: workspace.activePage).count == 1, "The new page must show one session")

    workspace.activatePage(workspace.pages[0].id)
    let sourceGroup = workspace.activeGroup.id
    let movedTab = workspace.activeTab?.id
    let panesBeforeMove = workspace.activePage.grid.leafIds.count
    workspace.moveActiveTabToNewGroup(right: true, first: false)
    try expect(workspace.activeGroup.id != sourceGroup, "Moving a tab must focus the new group")
    try expect(workspace.activeGroup.tabs.first?.id == movedTab, "The moved tab did not land in the new group")
    try expect(workspace.groups[sourceGroup]?.tabs.isEmpty == true, "The source group must keep an empty pane")
    try expect(workspace.activePage.grid.leafIds.count == panesBeforeMove + 1,
               "Moving a tab must split its own group")
    try expect(workspace.activePage.grid.leafIds.contains(workspace.activeGroup.id),
               "The new group must belong to the page")

    let empty = temporaryWorkspace()
    try expect(!empty.closeActiveTab(), "Closing without a tab must report that nothing was closed")
    for group in workspace.groups.values {
        for tab in group.tabs { tab.pane?.disconnect() }
    }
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

    let workspace = temporaryWorkspace()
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

@MainActor
private func palettesDecodeEveryTauriVariant() throws {
    let appearance = temporaryWorkspace().appearance
    try expect(appearance.theme == .dark && appearance.palette == .system, "Defaults differ from Tauri")

    let palettes = ChromeResources.appearance.palettes
    try expect(Set(palettes.keys) == Set(ChromePalette.allCases.map(\.rawValue)),
               "Appearance.json does not cover the five palettes")
    try expect(palettes["system"]?.terminal == "vs-code-dark" && palettes["graphite"]?.terminal == "one-dark"
               && palettes["midnight"]?.terminal == "tokyo-night" && palettes["nordic"]?.terminal == "nord"
               && palettes["cupertino"]?.terminal == "vs-code-dark",
               "Palette terminal themes differ from PALETTE_TERMINAL_THEMES")

    for palette in ChromePalette.allCases {
        for dark in [true, false] {
            let colors = ChromeColors(palette: palette, dark: dark)
            try expect(colors.sidebar.alphaComponent == 1 && colors.terminalBackground.alphaComponent == 1,
                       "\(palette.rawValue) \(dark ? "dark" : "light") tokens did not decode")
        }
    }
    try expect(ChromeColors(palette: .system, dark: true).sidebar == rgb(0x2a2a2a), "System dark sidebar differs")
    try expect(ChromeColors(palette: .cupertino, dark: false).sidebar == rgb(0xeeeef0), "Cupertino light sidebar differs")

    let translucent = ChromeColorValue.color("rgb(255 255 255 / 0.85)")
    try expect(translucent.redComponent == 1 && translucent.alphaComponent == 0.85, "rgb() parsing differs")
    try expect(ChromeColorValue.color("var(--system-accent, #0a84ff)") == NSColor.controlAccentColor,
               "The system accent token must follow macOS")
}

@MainActor
private func menuBarMatchesTauri() throws {
    let delegate = AppDelegate(workspace: temporaryWorkspace())
    let submenus = delegate.buildMenu().items.compactMap(\.submenu)
    try expect(submenus.map(\.title) == ["skd Native", "File", "Edit", "Tools", "Connection", "Window"],
               "Menu bar submenus differ from Tauri")

    func entries(_ title: String) -> [String] {
        (submenus.first { $0.title == title }?.items ?? []).map { $0.isSeparatorItem ? "—" : $0.title }
    }
    try expect(entries("File") == ["New Connection...", "New Local Terminal", "—", "Save Connection", "Close"],
               "File menu differs")
    try expect(entries("Edit") == ["Undo", "Redo", "—", "Cut", "Copy", "Paste", "—", "Select All", "—",
                                   "Find...", "Clear Screen"], "Edit menu differs")
    try expect(entries("Tools") == ["Options...", "—", "Check for Updates"], "Tools menu differs")
    try expect(entries("Connection") == ["New Tab", "Duplicate Tab", "—", "Next Tab", "Previous Tab", "—",
                                         "Reconnect", "Disconnect", "—", "Port Forwarding…"],
               "Connection menu differs")
    try expect(entries("Window") == ["Minimize", "Zoom", "Enter Full Screen"], "Window menu differs")

    func item(_ id: String) throws -> NSMenuItem {
        guard let item = submenus.flatMap(\.items).first(where: { $0.identifier?.rawValue == id }) else {
            throw TestFailure(message: "Missing menu item \(id)")
        }
        return item
    }
    func expectAccelerator(_ id: String, _ key: String, _ mask: NSEvent.ModifierFlags) throws {
        let item = try item(id)
        try expect(item.keyEquivalent == key && item.keyEquivalentModifierMask == mask,
                   "\(id) accelerator is \(item.keyEquivalent) with mask \(item.keyEquivalentModifierMask)")
    }
    try expectAccelerator("new_connection", "n", [.command])
    try expectAccelerator("new_local_terminal", "l", [.command, .shift])
    try expectAccelerator("save_connection", "s", [.command])
    try expectAccelerator("close_connection", "w", [.command])
    try expectAccelerator("find", "f", [.command])
    try expectAccelerator("clear_screen", "l", [.command])
    try expectAccelerator("new_tab", "t", [.command])
    try expectAccelerator("clone_tab", "d", [.command])
    try expectAccelerator("reconnect", f5KeyEquivalent, [])
    for id in ["settings", "check_updates", "next_tab", "prev_tab", "disconnect", "port_forwarding"] {
        try expectAccelerator(id, "", [])
    }

    for id in ["new_connection", "new_tab", "new_local_terminal", "close_connection", "settings"] {
        try expect(delegate.validateMenuItem(try item(id)), "\(id) must stay enabled")
    }
    for id in ["save_connection", "find", "check_updates", "clone_tab", "next_tab",
               "prev_tab", "port_forwarding", "clear_screen", "reconnect", "disconnect"] {
        try expect(!delegate.validateMenuItem(try item(id)), "\(id) must be disabled without a session")
    }
    try expect(NSApp.servicesMenu != nil && NSApp.windowsMenu != nil, "Services and Window menus are not wired")
}

@MainActor
private func shortcutsMatchTauri() throws {
    let workspace = temporaryWorkspace()
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                 styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.workspace = workspace
    workspace.container.frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    window.contentView?.addSubview(workspace.container)
    workspace.openLocalTerminal()

    func key(_ characters: String, _ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                         windowNumber: 0, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
    }

    let firstGroup = workspace.activeGroup.id
    window.sendEvent(key("\\", 42, [.control]))
    try expect(workspace.activePage.grid.leafIds.count == 2, "Ctrl+\\ did not split right")
    try expect(workspace.activeGroup.id != firstGroup, "The new pane did not take focus")
    window.sendEvent(key("|", 42, [.control, .shift]))
    try expect(workspace.activePage.grid.leafIds.count == 3, "Ctrl+Shift+\\ did not split down")
    window.sendEvent(key("1", 18, [.control]))
    try expect(workspace.activeGroup.id == firstGroup, "Ctrl+1 did not focus the first group")

    window.sendEvent(key("b", 11, [.command]))
    try expect(!workspace.sidebarVisible, "⌘B did not hide the sidebar")
    guard let terminal = workspace.activePane?.terminal else {
        throw TestFailure(message: "The focused group has no terminal")
    }
    try expect(window.makeFirstResponder(terminal), "Cannot focus the terminal")
    window.sendEvent(key("b", 11, [.command]))
    try expect(!workspace.sidebarVisible, "⌘B must be ignored while the terminal has focus")
    window.sendEvent(key("\\", 42, [.control]))
    try expect(workspace.activePage.grid.leafIds.count == 4, "Ctrl+\\ must still split under the terminal")

    workspace.focus(groupId: firstGroup)
    workspace.duplicateActiveTab()
    let tabs = workspace.activeGroup.tabs.map(\.id)
    try expect(tabs.count == 2, "Duplicating a local tab must add it to the same group")
    window.sendEvent(key("\t", 48, [.control]))
    try expect(workspace.activeGroup.activeTabId == tabs[0], "⌃Tab did not wrap to the first tab")
    window.sendEvent(key("\t", 48, [.control, .shift]))
    try expect(workspace.activeGroup.activeTabId == tabs[1], "⌃⇧Tab did not move back")
    workspace.activateAdjacentTab(forward: true, wrapping: false)
    try expect(workspace.activeGroup.activeTabId == tabs[1], "The menu item must clamp at the last tab")

    for group in workspace.groups.values {
        for tab in group.tabs { tab.pane?.disconnect() }
    }
}

@MainActor
private func rebindingShortcutsChangesBehaviour() throws {
    let workspace = temporaryWorkspace()
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                 styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.workspace = workspace
    workspace.container.frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    window.contentView?.addSubview(workspace.container)
    workspace.openLocalTerminal()
    workspace.duplicateActiveTab()
    let tabs = workspace.activeGroup.tabs.map(\.id)
    try expect(tabs.count == 2, "Duplicating a local tab must add it to the same group")

    func key(_ characters: String, _ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                         windowNumber: 0, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
    }

    workspace.settings.nextTabShortcut = "⌘+]"
    workspace.settings.previousTabShortcut = "⌘+["
    window.sendEvent(key("\t", 48, [.control]))
    try expect(workspace.activeGroup.activeTabId == tabs[1], "⌃Tab must be inert once next tab is rebound")
    window.sendEvent(key("]", 30, [.command]))
    try expect(workspace.activeGroup.activeTabId == tabs[0], "⌘] did not wrap to the first tab")
    window.sendEvent(key("[", 33, [.command]))
    try expect(workspace.activeGroup.activeTabId == tabs[1], "⌘[ did not move back")

    // The Close menu item owns ⌘W, so the default binding must not close here too.
    window.sendEvent(key("w", 13, [.command]))
    try expect(workspace.activeGroup.tabs.count == 2, "⌘W must stay with the Close menu item")
    workspace.settings.closeTabShortcut = "⌘+⇧+W"
    window.sendEvent(key("W", 13, [.command, .shift]))
    try expect(workspace.activeGroup.tabs.count == 1, "The rebound close shortcut did not close a tab")

    for group in workspace.groups.values {
        for tab in group.tabs { tab.pane?.disconnect() }
    }
}

@MainActor
private func reconnectingALocalTabDoesNotRecurse() throws {
    let workspace = temporaryWorkspace()
    workspace.container.frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    workspace.openLocalTerminal()
    guard let tab = workspace.activeTab else {
        throw TestFailure(message: "The local terminal did not create a tab")
    }
    // `Workspace.reconnectTab` calls back into `Pane.reconnect`, which must not
    // delegate through `onReconnect` a second time.
    workspace.reconnectTab(id: tab.id)
    try expect(workspace.activeGroup.tabs.count == 1, "Reconnecting must keep the tab")
    tab.pane?.disconnect()
}

@MainActor
private func composePaneFollowsTauri() async throws {
    try expect(ComposePayload.prepare("echo hi") == "echo hi\r",
               "A draft without a line break must be submitted with Enter")
    try expect(ComposePayload.prepare("echo one\necho two\n") == "echo one\recho two\r",
               "Draft newlines must become Enter submissions")
    try expect(ComposePayload.prepare("echo one\r\necho two\r") == "echo one\recho two\r",
               "CRLF and CR line breaks must normalize to Enter")
    try expect(ComposePayload.prepare("") == "", "An empty draft must stay empty")

    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "skd-native-checks-\(UUID().uuidString)", directoryHint: .isDirectory)
    let workspace = Workspace(connections: ConnectionStore(directory: directory),
                              settings: AppSettings(directory: directory))
    let drafts = workspace.composeDrafts
    drafts.save("conn-1", "echo hi")
    try expect(drafts.load("conn-1") == "echo hi" && drafts.load("conn-2").isEmpty,
               "Drafts must be kept per connection")
    drafts.save("conn-1", "")
    try expect(drafts.load("conn-1").isEmpty, "An empty draft must drop the stored one")

    workspace.settings.composeClearAfterSend = true
    workspace.settings.save()
    try expect(AppSettings(directory: directory).composeClearAfterSend,
               "Clear after send must persist like the localStorage preference")

    try expect(!workspace.sendToActiveTerminal("echo hi"),
               "A workspace without a connected terminal must refuse the draft")
    workspace.openLocalTerminal()
    guard let pane = workspace.activeTab?.pane else {
        throw TestFailure(message: "The local terminal did not create a tab")
    }
    for _ in 0..<200 where workspace.activeTab?.status != .connected {
        try await Task.sleep(for: .milliseconds(10))
    }
    try expect(workspace.activeTab?.status == .connected, "The local terminal did not connect")
    try expect(workspace.sendToActiveTerminal("echo skd-compose-check"),
               "A connected terminal must accept the draft")
    var delivered = false
    for _ in 0..<200 where !delivered {
        delivered = String(decoding: pane.terminal.getBufferAsData(), as: UTF8.self)
            .contains("skd-compose-check")
        if !delivered { try await Task.sleep(for: .milliseconds(10)) }
    }
    try expect(delivered, "The draft did not reach the terminal")
    workspace.closeAll()
}

private func rgb(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}

@MainActor
private func connectionsAndSettingsFollowTauri() throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "skd-native-checks-\(UUID().uuidString)", directoryHint: .isDirectory)
    let workspace = Workspace(connections: ConnectionStore(directory: directory),
                              settings: AppSettings(directory: directory))
    let delegate = AppDelegate(workspace: workspace)

    workspace.newConnection()
    try expect(workspace.connectionDialog != nil, "New Connection must open the dialog")
    try expect(!workspace.hasAnyTabs, "New Connection must not create a tab")
    workspace.connectionDialog = nil

    let record = ConnectionRecord(id: "checks-1", name: "Prod", host: "prod.example.com",
                                  port: 2222, username: "root")
    workspace.connections.upsert(record)
    try expect(workspace.connections.connections.count == 1, "The record was not stored")
    try expect(workspace.connections.search("prod").count == 1, "Search must match the host")
    try expect(ConnectionStore(directory: directory).connections.contains { $0.id == record.id },
               "Connections did not round-trip through the store's own file")
    workspace.connections.markConnected(record.id)
    try expect(workspace.connections.recent(limit: 5).first?.id == record.id,
               "Recent connections must follow lastConnected")

    workspace.connect(record)
    try expect(workspace.connectionDialog?.editing?.id == record.id,
               "A connection without stored credentials must open the dialog")
    workspace.connectionDialog = nil

    // Tabs of one connection are numbered inside their group, like
    // `getTabDisplayName`; `addTab` would put the second one on a new page.
    let request = ConnectionRequest(record: record, host: record.host, port: record.port,
                                    username: record.username, authMethod: "password",
                                    password: "", privateKeySource: "path", privateKeyPath: "",
                                    privateKeyContent: "", passphrase: "", compression: true,
                                    keepAlive: true, keepAliveInterval: 60, serverAliveCountMax: 3)
    let first = WorkspaceTab(id: record.id, name: record.name, isLocal: false, host: record.host,
                             username: record.username, status: .pending, pane: Pane(), request: request)
    workspace.addTab(first)
    let second = WorkspaceTab(id: "\(record.id)-dup-1", name: record.name, isLocal: false,
                              host: record.host, username: record.username, status: .pending,
                              pane: Pane(), originalConnectionId: record.id, request: request)
    let group = workspace.activeGroup
    group.tabs.append(second)
    group.activeTabId = second.id
    try expect(workspace.displayName(of: first) == "Prod (1)",
               "Tabs of one connection must be numbered from the first one")
    try expect(workspace.displayName(of: second) == "Prod (2)", "Duplicates must be numbered")

    let items = delegate.buildMenu().items.compactMap(\.submenu).flatMap(\.items)
    func item(_ id: String) throws -> NSMenuItem {
        guard let item = items.first(where: { $0.identifier?.rawValue == id }) else {
            throw TestFailure(message: "Missing menu item \(id)")
        }
        return item
    }
    try expect(delegate.validateMenuItem(try item("save_connection")),
               "Save Connection must be enabled for an SSH tab")
    try expect(delegate.validateMenuItem(try item("clone_tab")),
               "Duplicate Tab must be enabled for an SSH tab")
    try expect(!delegate.validateMenuItem(try item("find")),
               "Find must stay disabled without a live session")

    let settings = AppSettings(directory: directory)
    settings.fontSize = 18
    settings.terminalThemeId = "dracula"
    settings.theme = .light
    settings.bottomPanelVisible = true
    settings.bottomPanelSize = 42
    settings.save()
    let reloaded = AppSettings(directory: directory)
    try expect(reloaded.fontSize == 18 && reloaded.terminalThemeId == "dracula" && reloaded.theme == .light,
               "Settings did not round-trip through the prototype's own container")
    try expect(reloaded.bottomPanelVisible && reloaded.bottomPanelSize == 42,
               "The bottom panel's geometry did not round-trip")
    try expect(Workspace(settings: reloaded).bottomPanelVisible,
               "The workspace must adopt the saved panel visibility")
    try expect(Workspace(settings: reloaded).appearance.theme == .light,
               "The workspace must adopt the saved theme")

    for group in workspace.groups.values {
        for tab in group.tabs { tab.pane?.disconnect() }
    }
}

@MainActor
private func workspacePanelsKeepIndependentPreferences() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data(#"{"bottomPanelSize":42}"#.utf8).write(to: directory.appending(path: "settings.json"))
    let workspace = Workspace(connections: ConnectionStore(directory: directory),
                              settings: AppSettings(directory: directory))
    try expect(!workspace.bottomPanelVisible && !workspace.rightPanelVisible &&
               workspace.settings.rightPanelWidth == nil && workspace.settings.bottomPanelSize == 42,
               "Existing settings must keep the bottom size while adopting monitor defaults")

    workspace.bottomPanelVisible = true
    workspace.rightPanelVisible = true
    try expect(!workspace.showsBottomPanel && !workspace.showsRightPanel,
               "Panels should be hidden without a terminal tab")

    let tab = WorkspaceTab(id: "panel-check", name: "Local", isLocal: true, host: "localhost",
                           username: "", status: .pending, pane: Pane())
    workspace.addTab(tab)
    workspace.zenMode = true
    try expect(workspace.showsBottomPanel && workspace.showsRightPanel,
               "Zen mode should preserve both panels")
    workspace.settings.rightPanelWidth = 310
    workspace.rightPanelVisible = false
    try expect(workspace.showsBottomPanel && !workspace.showsRightPanel,
               "Closing the monitor should leave the file browser visible")
    var reloaded = AppSettings(directory: directory)
    try expect(reloaded.bottomPanelVisible && !reloaded.rightPanelVisible && reloaded.rightPanelWidth == 310,
               "Panel visibility and width must persist after changing the monitor toggle")
    workspace.rightPanelVisible = true
    reloaded = AppSettings(directory: directory)
    try expect(reloaded.rightPanelVisible, "Reopening the monitor must persist")
}

@MainActor
private func sftpAdapterRoundTripsAgainstFixture() async throws {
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
private func localAdapterRoundTripsInATemporaryDirectory() async throws {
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
    try expect(entry.owner != nil, "The local adapter must report an owner")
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
private func transferBindingCoalescesABurstOfDownloads() async throws {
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
private func transferQueueRunsFixtureJobs() async throws {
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
private func fileBrowserAgainstFixture() async throws {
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
private func fileBrowserCopiesDroppedFolders() async throws {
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
private func standaloneFileTabsAgainstFixtures() async throws {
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
        try expect(workspace.activePane == nil && !workspace.showsBottomPanel && !workspace.showsRightPanel,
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
        await files.transfer(from: .local)
        try await waitFor("\(protocolName) uploads") {
            (try? Data(contentsOf: work.appending(path: "first.txt"))) == first &&
            (try? Data(contentsOf: work.appending(path: "second.txt"))) == second
        }

        await files.remote.refresh()
        let original = try unwrap(files.remote.browser.entries.first { $0.name == "second.txt" }, "Remote file was not listed")
        await files.remote.browser.rename(original, to: "renamed.txt")
        try expect(files.remote.browser.entries.contains { $0.name == "renamed.txt" },
                   "\(protocolName) could not rename the remote file")
        await files.local.navigateTo(received.path)
        files.remote.selectAll()
        await files.transfer(from: .remote)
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

private func unwrap<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw TestFailure(message: message) }
    return value
}

@MainActor
private func portForwardingAgainstFixture() async throws {
    let executable = try unwrap(ProcessInfo.processInfo.environment["SKD_FIXTURE"], "Missing SSH fixture")
    let fixture = try Fixture(executable: executable, portForwarding: true)
    let target = try unwrap(fixture.forwardTarget, "Missing HTTP fixture port")
    let workspace = temporaryWorkspace()
    defer {
        workspace.closeAll()
        try? FileManager.default.removeItem(at: workspace.connections.directory)
    }
    workspace.settings.hostKeyVerification = false
    let record = ConnectionRecord(name: "Forward fixture", host: fixture.request.host,
                                  port: Int(fixture.request.port), username: fixture.request.username)
    workspace.connections.upsert(record)
    let bookmark = PortForwardBookmark(connectionProfileId: record.id, name: "Fixture HTTP", localBindHost: "127.0.0.1",
                                       localPort: 0, remoteHost: "127.0.0.1", remotePort: target, autoStart: true)
    let manual = PortForwardBookmark(connectionProfileId: record.id, name: "Manual", localBindHost: "127.0.0.1",
                                     localPort: 0, remoteHost: "127.0.0.1", remotePort: target, autoStart: false)
    try workspace.connections.savePortForwardBookmark(bookmark)
    try workspace.connections.savePortForwardBookmark(manual)
    let reloaded = ConnectionStore(directory: workspace.connections.directory)
    try expect(reloaded.portForwardBookmarks == [bookmark, manual], "Port forward bookmarks did not round-trip")

    let delegate = AppDelegate(workspace: workspace)
    let menu = delegate.buildMenu().items.compactMap(\.submenu).flatMap(\.items)
    let action = try unwrap(menu.first { $0.identifier?.rawValue == "port_forwarding" }, "Missing Port Forwarding menu")
    try expect(!delegate.validateMenuItem(action), "Port forwarding must require a connected SSH tab")
    workspace.connect(ConnectionRequest(record: record, host: record.host, port: record.port, username: record.username,
                                        authMethod: "password", password: fixture.request.password,
                                        privateKeySource: "path", privateKeyPath: "", privateKeyContent: "",
                                        passphrase: "", compression: true, keepAlive: true, keepAliveInterval: 60,
                                        serverAliveCountMax: 3))

    func waitFor<Value>(_ description: String, _ read: () -> Value?) async throws -> Value {
        let deadline = ContinuousClock.now + .seconds(12)
        repeat {
            if let value = read() { return value }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        throw TestFailure(message: "Timed out waiting for \(description)")
    }
    func request(_ port: UInt16) async throws -> Data {
        let url = try unwrap(URL(string: "http://127.0.0.1:\(port)/"), "Invalid forwarding URL")
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        return try await URLSession.shared.data(for: request).0
    }

    let session = try await waitFor("SSH port forwarding context") { workspace.activePortForwards }
    let forward = try await waitFor("bookmark auto-start") {
        session.forwards.first { $0.bookmarkId == bookmark.id && $0.targetStatus == "reachable" }
    }
    try expect(forward.localPort > 0 && session.forwards.count == 1, "Only the auto-start bookmark should bind")
    try expect(try await request(forward.localPort) == Data("skd forwarded".utf8), "HTTP bytes did not traverse SSH")
    try expect(delegate.validateMenuItem(action), "Connected SSH must enable the forwarding menu")
    let selector = try unwrap(action.action, "Port Forwarding has no action")
    _ = NSApp.sendAction(selector, to: action.target, from: action)
    try expect(workspace.portForwardDialog === session, "The menu must open the active SSH port forwards")

    let probe = try await session.test(forward.id)
    try expect(probe?.targetStatus == "reachable" && probe?.lastCheckedAt != nil, "Test did not refresh target status")
    let unreachable = try await session.start(NativeLocalForwardConfig(
        bookmarkId: nil, name: nil, localBindHost: "::1", localPort: 0,
        remoteHost: "127.0.0.1", remotePort: target == 1 ? 2 : 1))
    let failedTarget = try unwrap(unreachable, "The IPv6 forward should have bound")
    try expect(failedTarget.localStatus == "listening" && failedTarget.targetStatus == "unreachable",
               "A rejected target must be distinct from a listener failure")
    try await session.stop(failedTarget.id)
    try expect(!session.forwards.contains { $0.id == failedTarget.id }, "Stopped forwarding remained listed")

    let updated = PortForwardBookmark(id: bookmark.id, connectionProfileId: record.id, name: "Fixed port",
                                      localBindHost: bookmark.localBindHost, localPort: forward.localPort,
                                      remoteHost: bookmark.remoteHost, remotePort: target, autoStart: true)
    try workspace.connections.savePortForwardBookmark(updated)
    try workspace.connections.deletePortForwardBookmark(id: manual.id)
    reloaded.reload()
    try expect(reloaded.portForwardBookmarks == [updated], "Editing or deleting a saved forward did not persist")

    workspace.reconnectTab(id: record.id)
    let reconnected = try await waitFor("replacement SSH forwarding context") {
        workspace.activePortForwards.flatMap { $0 === session ? nil : $0 }
    }
    let restarted = try await waitFor("rebound fixed port") {
        reconnected.forwards.first { $0.bookmarkId == bookmark.id && $0.targetStatus == "reachable" }
    }
    try expect(restarted.localPort == forward.localPort, "Reconnect did not release and rebind the fixed port")
    try expect(workspace.portForwardDialog == nil, "Reconnect left a dialog attached to the old session")
    workspace.duplicateActiveTab()
    let duplicate = try await waitFor("duplicate SSH forwarding context") {
        workspace.activePortForwards.flatMap { $0 === reconnected ? nil : $0 }
    }
    await duplicate.refresh()
    try expect(duplicate.forwards.isEmpty, "A duplicate SSH tab must not auto-start the profile's forwards again")
    _ = workspace.closeActiveTab()
    try expect(workspace.activePortForwards === reconnected, "Closing a duplicate must preserve the original forwards")
    try await reconnected.stop(restarted.id)
    do {
        _ = try await request(restarted.localPort)
        throw TestFailure(message: "A stopped listener still forwarded HTTP")
    } catch is URLError {
        // Expected once the local listener has closed.
    }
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
private func fileBrowserDiscardsASupersededListing() async throws {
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

@MainActor
private func monitoringAgainstFixture() async throws {
    let executable = try unwrap(ProcessInfo.processInfo.environment["SKD_FIXTURE"], "Missing SSH fixture")
    let workspace = temporaryWorkspace()
    let tools = workspace.connections.directory.appending(path: "monitor-tools", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
    defer {
        workspace.closeAll()
        try? FileManager.default.removeItem(at: workspace.connections.directory)
    }
    let nvidia = tools.appending(path: "nvidia-smi")
    try """
    #!/bin/sh
    case "$1" in
        --query-gpu=index,name,driver_version)
            echo probe >> "$(dirname "$0")/probe.log"
            echo '0, Fixture GPU, 555.1' ;;
        --query-gpu=index,name,utilization.gpu,*)
            echo '0, Fixture GPU, 90, 512, 1024, 85, 40, 100, 32, 20, 18' ;;
        *) echo 'CUDA Version: 12.4' ;;
    esac
    """.write(to: nvidia, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: nvidia.path)

    let fixture = try Fixture(executable: executable, execTools: tools)
    defer { fixture.stop() }
    workspace.settings.hostKeyVerification = false
    workspace.connect(ConnectionRequest(record: nil, host: fixture.request.host, port: Int(fixture.request.port),
                                        username: fixture.request.username, authMethod: "password",
                                        password: fixture.request.password, privateKeySource: "path", privateKeyPath: "",
                                        privateKeyContent: "", passphrase: "", compression: true, keepAlive: true,
                                        keepAliveInterval: 60, serverAliveCountMax: 3))
    try expect(workspace.activeMonitorSSH == nil, "A closed monitor should have no active feed")
    workspace.rightPanelVisible = true
    let deadline = ContinuousClock.now + .seconds(10)
    while workspace.activeMonitorSSH == nil && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    let session = try unwrap(workspace.activeMonitorSSH, "The connected SSH terminal should activate the monitor")
    workspace.zenMode = true
    try expect(workspace.activeMonitorSSH === session, "Zen mode must keep the monitor active")
    workspace.rightPanelVisible = false
    try expect(workspace.activeMonitorSSH == nil, "Hiding the inspector must deactivate the feed")
    workspace.rightPanelVisible = true

    async let overview = session.monitorOverview()
    async let disks = session.monitorDisks()
    async let network = session.monitorBandwidth()
    async let latency = session.monitorLatency()
    let stats = try await overview
    try expect((0...100).contains(stats.cpuPercent) && stats.memory.used > 0 && stats.memory.used <= stats.memory.total,
               "The macOS overview returned invalid CPU or memory statistics")
    let volumes = try await disks
    try expect(volumes.contains { $0.path == "/" && !$0.total.isEmpty }, "The root volume did not reach the monitor")
    let rates = try await network
    try expect(!rates.isEmpty && rates.allSatisfy { $0.rxBytesPerSec >= 0 && $0.txBytesPerSec >= 0 },
               "The macOS network sample did not supply valid per-interface rates")
    try expect(try await latency > 0, "SSH latency did not measure the fixture round trip")
    for sort in [MonitorProcessSort.cpu, .memory] {
        let processes = try await session.monitorProcesses(sort: sort)
        try expect(processes.count == 8 && processes.allSatisfy { $0.pid > 0 && !$0.command.isEmpty },
                   "The monitor must supply the eight leading macOS processes")
        let usage = processes.map { sort == .cpu ? $0.cpuPercent : $0.memoryPercent }
        try expect(usage == usage.sorted(by: >), "The process feed did not respect the selected metric")
    }

    async let first = session.monitorDetectGpu()
    async let second = session.monitorDetectGpu()
    let detections = try await [first, second]
    try expect(detections.allSatisfy { $0.available && $0.vendor == .nvidia && $0.gpus.first?.cudaVersion == "12.4" },
               "The GPU probe did not return the fixture metadata")
    let gpu = try unwrap(try await session.monitorGpuStats().first, "Missing GPU readings")
    try expect(gpu.utilization == 90 && gpu.memoryPercent == 50 && gpu.temperature == 85 && gpu.encoderUtil == 20,
               "Incorrect GPU values crossed the bridge")
    let probeLog = try String(contentsOf: tools.appending(path: "probe.log"), encoding: .utf8)
    try expect(probeLog == "probe\n", "Concurrent GPU requests must share one probe per SSH connection")

    let sshPage = workspace.activePageId
    workspace.openLocalTerminal()
    try expect(workspace.activeMonitorSSH == nil, "A local terminal must not sample the inactive SSH host")
    workspace.activatePage(sshPage)
    try expect(workspace.activeMonitorSSH === session, "Switching back must use the focused SSH transport")
}

@MainActor
private func monitorPollRejectsStaleSamples() async throws {
    let poll = MonitorPoll(0)
    var requests = 0
    await poll.run(active: false, every: .milliseconds(1), fetch: {
        requests += 1
        return 1
    }) { _, _ in false }
    try expect(requests == 0, "An inactive monitor section must not sample")

    let started = AsyncStream<Void>.makeStream()
    let finishOld = AsyncStream<Void>.makeStream()
    let oldTask = Task {
        await poll.run(active: true, every: .seconds(5), fetch: {
            started.continuation.yield(())
            for await _ in finishOld.stream { break }
            return -1
        }) { value, sample in
            value = sample
            return false
        }
    }
    for await _ in started.stream { break }
    await poll.run(active: true, every: .milliseconds(1), fetch: {
        requests += 1
        return requests
    }) { value, sample in
        value = sample
        return sample < 2
    }
    finishOld.continuation.yield(())
    await oldTask.value
    try expect(poll.value == 2 && requests == 2, "A replaced poll published an obsolete response")

    let clock = ContinuousClock()
    let sleeping = Task {
        await poll.run(active: true, every: .seconds(60), fetch: { 3 }) { value, sample in
            value = sample
            return true
        }
    }
    let deadline = clock.now + .seconds(2)
    while poll.value != 3 && clock.now < deadline { await Task.yield() }
    sleeping.cancel()
    await sleeping.value
    try expect(poll.value == 3 && clock.now < deadline, "Cancelling the section must interrupt its sleep")

    var history = MonitorHistory<Int>()
    for value in 0..<65 { history.append(value) }
    try expect(history.samples.map(\.value) == Array(5..<65), "Monitor history must be capped at 60 samples")
    try expect(MonitorPanel.overview.interval == .seconds(5) && MonitorPanel.processes.interval == .seconds(10)
               && MonitorPanel.disk.interval == .seconds(60) && MonitorPanel.gpu.interval == .seconds(5)
               && MonitorPanel.network.interval == .seconds(5) && MonitorPanel.latency.interval == .seconds(10),
               "Monitor intervals must match the migration plan")
    try expect(MonitorSeverity(49.9) == .normal && MonitorSeverity(50) == .warning
               && MonitorSeverity(89.9) == .warning && MonitorSeverity(90) == .critical
               && MonitorSeverity(59.9, temperature: true) == .normal
               && MonitorSeverity(60, temperature: true) == .warning
               && MonitorSeverity(84.9, temperature: true) == .warning
               && MonitorSeverity(85, temperature: true) == .critical,
               "Usage and GPU temperature thresholds must include their lower bounds")

    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    defer { try? FileManager.default.removeItem(at: directory) }
    try expect(workspace.settings.monitorPanels == [.overview], "Older preferences should enable the overview")
    workspace.settings.monitorPanels = [.gpu, .network, .latency]
    workspace.settings.save()
    try expect(AppSettings(directory: directory).monitorPanels == [.gpu, .network, .latency],
               "The monitor panel selection did not round-trip")
    workspace.settings.monitorPanels = []
    workspace.settings.save()
    try expect(AppSettings(directory: directory).monitorPanels.isEmpty, "Explicitly disabling all panels must persist")
}

@MainActor
private func logMonitoringAgainstFixture() async throws {
    let executable = try unwrap(ProcessInfo.processInfo.environment["SKD_FIXTURE"], "Missing SSH fixture")
    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    let tools = directory.appending(path: "log-tools", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
    defer {
        workspace.closeAll()
        try? FileManager.default.removeItem(at: directory)
    }

    func tool(_ name: String, _ script: String) throws {
        let url = tools.appending(path: name)
        try ("#!/bin/sh\n" + script + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
    try tool("find", #"printf '%s\n' "$(dirname "$0")/today's service.log""#)
    try tool("systemctl", "echo 'fixture.service loaded active running Fixture'")
    try tool("journalctl", """
        test "$1" = "--unit=fixture.service" || exit 2
        echo 'Dec 10 15:35:44 fixture: notice journal ready'
        """)
    try tool("docker", #"""
        case "$1" in
            ps) printf 'fixture-web\tUp 2 minutes\n' ;;
            logs)
                test "$4" = "--" && test "$5" = "fixture-web" || exit 2
                echo '15:35:45 debug stdout'
                echo '15:35:46 error stderr' >&2 ;;
            *) exit 2 ;;
        esac
        """#)

    let file = tools.appending(path: "today's service.log")
    let contents = "2026-12-10T15:35:42.000Z INFO ready 你好\n\n[2026-12-10 15:35:43] WARN retry [1]\nworker PANIC\n"
    try contents.write(to: file, atomically: true, encoding: .utf8)
    let empty = tools.appending(path: "empty.log")
    try Data().write(to: empty)
    let large = tools.appending(path: "large.log")
    try Data(repeating: 65, count: 1024 * 1024 + 1).write(to: large)

    let fixture = try Fixture(executable: executable, execTools: tools)
    defer { fixture.stop() }
    workspace.settings.hostKeyVerification = false
    workspace.connect(ConnectionRequest(record: nil, host: fixture.request.host, port: Int(fixture.request.port),
                                        username: fixture.request.username, authMethod: "password",
                                        password: fixture.request.password, privateKeySource: "path", privateKeyPath: "",
                                        privateKeyContent: "", passphrase: "", compression: true, keepAlive: true,
                                        keepAliveInterval: 60, serverAliveCountMax: 3))
    let deadline = ContinuousClock.now + .seconds(10)
    while workspace.activePortForwards == nil && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    let pane = try unwrap(workspace.activePane, "Missing log monitor pane")
    let session = try unwrap(pane.sshSession, "Missing log monitor SSH transport")
    let model = pane.logMonitor
    let sftp = try await SftpSession(connectionId: "log-fixture", ssh: session)
    await workspace.fileBrowser.attach(sftp, path: tools.path)
    let selected = try unwrap(workspace.fileBrowser.entries.first { $0.name == file.lastPathComponent },
                              "The SFTP browser did not find the test log")
    workspace.openInLogMonitor(selected.path, from: sftp.ssh)
    try expect(workspace.showsRightPanel && workspace.rightPanelTab == .logs && model.selectedSource?.path == file.path,
               "Open in Log Monitor did not reveal Logs and select the right file")

    await model.discover { try await session.monitorLogSources() }
    try expect(model.discoveryError == nil && model.sources.filter { $0.path == file.path }.count == 1,
               "Source discovery duplicated a file already selected from the browser")
    let discovered = try await session.monitorLogSources()
    try expect(discovered.contains { $0.path == file.path && $0.sizeHuman != nil },
               "Discovery lost the literal filename or did not read its size")
    let journal = try unwrap(model.sources.first { $0.path == "fixture.service" }, "Missing journal source")
    let container = try unwrap(model.sources.first { $0.path == "fixture-web" }, "Missing Docker source")
    try expect(container.sizeHuman == "Up 2 minutes", "Docker name and status were not split correctly")

    func fetch(_ request: LogMonitorModel.ReadRequest) async throws -> LogSnapshot {
        try await session.monitorReadLog(kind: request.kind, path: request.path, lines: request.lineCount)
    }
    func load() async throws {
        let request = try unwrap(model.readRequest, "The selected log did not create a request")
        await model.read(request, using: fetch)
    }

    try await load()
    let snapshot = try unwrap(model.snapshot, model.readError ?? "Missing log snapshot")
    try expect(snapshot.output == contents, "Export text must preserve the remote tail verbatim")
    try expect(snapshot.lines.map(\.lineNumber) == [1, 2, 3] &&
               snapshot.lines.map(\.level) == [.info, .warn, .error] &&
               snapshot.lines.first?.timestamp == "2026-12-10T15:35:42.000Z" &&
               snapshot.lines[1].message == "WARN retry [1]", "Log timestamps, line numbers or levels were wrong")
    model.levels = [.warn]
    try expect(model.visibleLines(matching: LogSearch("RETRY [1]", regex: false)).count == 1,
               "Literal search and severity filter must combine")
    let invalid = LogSearch("[", regex: true)
    try expect(invalid.invalidRegex && model.visibleLines(matching: invalid).count == 1,
               "An invalid regex should fall back to literal search")
    model.levels = []
    try expect(model.visibleLines(matching: LogSearch(#"你好|pani."#, regex: true)).count == 2,
               "Regex search should match the Unicode log and ignore case")

    model.select(journal)
    try await load()
    try expect(model.snapshot?.lines.first?.timestamp == "Dec 10 15:35:44", "Journal read lost the syslog timestamp")
    model.select(container)
    try await load()
    try expect(model.snapshot?.lines.map(\.level) == [.debug, .error], "Docker logs lost container stderr")

    model.openFile(empty.path)
    try await load()
    try expect(model.snapshot?.output == "" && model.readError == nil, "An empty log must load successfully")
    model.openFile(tools.appending(path: "missing.log").path)
    try await load()
    try expect(model.snapshot == nil && model.readError?.contains("missing.log") == true, "Missing files need an SSH error")
    model.openFile(large.path)
    try await load()
    try expect(model.snapshot == nil && model.readError?.contains("exceeds") == true, "Oversized logs must fail within the output limit")

    model.openFile(file.path)
    model.refreshSeconds = 1
    model.liveTail = true
    let polling = try unwrap(model.readRequest, "Missing live tail request")
    let task = Task { await model.read(polling, using: fetch) }
    defer { task.cancel() }
    let firstSample = ContinuousClock.now + .seconds(5)
    while model.snapshot?.output != contents && ContinuousClock.now < firstSample {
        try await Task.sleep(for: .milliseconds(25))
    }
    try expect(model.snapshot?.output == contents, "Live tail did not load the initial snapshot")
    let updated = contents + "15:36:03 TRACE new log line\n"
    try updated.write(to: file, atomically: true, encoding: .utf8)
    let refreshed = ContinuousClock.now + .seconds(5)
    while model.snapshot?.output != updated && ContinuousClock.now < refreshed {
        try await Task.sleep(for: .milliseconds(25))
    }
    try expect(model.snapshot?.output == updated, "Live tail did not pick up modified remote content")
    task.cancel()
    await task.value

    let sshPage = workspace.activePageId
    workspace.openLocalTerminal()
    workspace.openInLogMonitor(file.path, from: session)
    try expect(workspace.activePane?.logMonitor.selectedSource == nil && workspace.activeMonitorSSH == nil,
               "A stale file-browser action must not open a log on a different tab")
    workspace.activatePage(sshPage)
    try expect(workspace.activePane?.logMonitor === model && model.selectedSource?.path == file.path,
               "Switching tabs must keep the log sources and selections isolated")
}

@MainActor
private func logMonitoringDiscardsLateReads() async throws {
    let model = LogMonitorModel()
    model.openFile("/previous.log")
    let oldRequest = try unwrap(model.readRequest, "Missing initial log request")
    let started = AsyncStream<Void>.makeStream()
    let finish = AsyncStream<Void>.makeStream()

    let old = Task {
        await model.read(oldRequest) { _ in
            started.continuation.yield(())
            for await _ in finish.stream { break }
            return LogSnapshot(output: "obsolete", lines: [])
        }
    }
    for await _ in started.stream { break }
    model.openFile("/current.log")
    model.lineCount = 50
    let current = try unwrap(model.readRequest, "Missing replacement log request")
    try expect(current.lineCount == 50 && current.path == "/current.log", "Changing the source/line count must create a new request")
    await model.read(current) { _ in LogSnapshot(output: "current", lines: []) }
    finish.continuation.yield(())
    await old.value
    try expect(model.snapshot?.output == "current", "An obsolete SSH reply replaced another source")

    model.liveTail = true
    model.refreshSeconds = 10
    let live = try unwrap(model.readRequest, "Missing live log request")
    let sampled = AsyncStream<Void>.makeStream()
    var reads = 0
    let polling = Task {
        await model.read(live) { _ in
            reads += 1
            sampled.continuation.yield(())
            return LogSnapshot(output: "first sample", lines: [])
        }
    }
    for await _ in sampled.stream { break }
    polling.cancel()
    await polling.value
    try expect(reads == 1, "Cancelling the inspector task must stop live tail")
}

@MainActor
private func remoteEditorAgainstFixture() async throws {
    let executable = try unwrap(ProcessInfo.processInfo.environment["SKD_FIXTURE"], "Missing SSH fixture")
    let directory = FileManager.default.temporaryDirectory.appending(path: "editor-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let file = directory.appending(path: "sample's settings.txt")
    let bom = Data([0xef, 0xbb, 0xbf])
    try (bom + Data("first = 你好\r\nsecond = off\r\n".utf8)).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
    let link = directory.appending(path: "settings-link.txt")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    let binary = directory.appending(path: "opaque.unknown")
    let payload = Data([0x47, 0, 0xfe, 0xff])
    try payload.write(to: binary)
    let png = directory.appending(path: "photo.png")
    try unwrap(Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgcGgAAAEEAMGam+LMAAAAAElFTkSuQmCC"),
               "Invalid embedded image fixture").write(to: png)

    let fixture = try Fixture(executable: executable, sftpOnly: true)
    defer { fixture.stop() }
    let session = try NativeSshSession(knownHostsDirectory: directory.path)
    let options = NativeSshOptions(timeoutSeconds: 15, keepAliveSeconds: 60,
                                   authMethod: .password(password: fixture.request.password), hostKeyVerification: false)
    let result = try await session.connectFilesWithObserver(request: fixture.request, options: options, observer: nil,
                                                           keyboardInteractive: nil)
    try expect(result == .connected, "Could not connect the SFTP-only editor fixture")
    let browser = try await SftpSession(connectionId: UUID().uuidString, ssh: session)
    var currentSession: NativeSshSession? = session
    func model(_ file: URL, mode: RemoteFileViewMode) async throws -> RemoteFileEditorModel {
        let entry = try await browser.stat(file.path)
        return RemoteFileEditorModel(entry: entry, mode: mode, connectionID: browser.connectionId,
                                     connectionName: "Editor fixture", session: { currentSession })
    }

    let readOnly = try await model(file, mode: .preview)
    await readOnly.load()
    try expect(readOnly.error == nil && readOnly.text == "first = 你好\r\nsecond = off\r\n",
               "Read-only preview did not load the original UTF-8 text")
    readOnly.text = "this must not be written"
    await readOnly.save()
    try expect(try Data(contentsOf: file).starts(with: bom) && !readOnly.canSave,
               "Pressing Save in read-only mode must not write")

    let editor = try await model(link, mode: .edit)
    await editor.load()
    let replacement = "first = é\r\nsecond = on\r\n"
    editor.text = replacement
    try expect(editor.isDirty && editor.canSave, "Changing an editable draft should enable Save")
    await editor.save()
    try expect(editor.error == nil && !editor.isDirty && editor.message == "Saved", editor.error ?? "Save did not clear dirty state")
    try expect(try Data(contentsOf: file) == bom + Data(replacement.utf8),
               "Save must preserve the UTF-8 BOM, CRLF line endings and Unicode")
    try expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == file.path,
               "Saving through a symlink must keep the link intact")
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    try expect(attributes[.posixPermissions] as? Int == 0o640, "Atomic save must preserve the original file permissions")

    editor.text = "my unsaved draft"
    try Data("someone else's edit".utf8).write(to: file)
    await editor.save()
    try expect(editor.isDirty && editor.error?.contains("changed") == true,
               "A conflicting save must retain the draft and explain the conflict")
    try expect(try String(contentsOf: file, encoding: .utf8) == "someone else's edit",
               "A conflicting save must not overwrite the new remote contents")
    await editor.load()
    try expect(editor.text == "my unsaved draft", "Automatic reload must preserve an unsaved draft")
    await editor.load(discardChanges: true)
    try expect(editor.text == "someone else's edit" && !editor.isDirty, "Explicit reload did not replace the draft")
    editor.text = ""
    await editor.save()
    try expect(editor.error == nil && !editor.isDirty && (try Data(contentsOf: file)).isEmpty,
               "Saving an empty file must replace, not append to, the remote contents")
    try expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).allSatisfy { !$0.hasPrefix(".skd-edit-") },
               "The editor left temporary files in the remote directory")

    editor.text = "offline draft"
    currentSession = nil
    await editor.save()
    try expect(editor.isDirty && editor.text == "offline draft" && !editor.canSave,
               "Connection loss must preserve the unsaved draft")
    currentSession = session

    let image = try await model(png, mode: .preview)
    await image.load()
    try expect(image.kind == .image && image.error == nil, image.error ?? "Image preview failed")
    let opaque = try await model(binary, mode: .edit)
    await opaque.load()
    try expect(opaque.kind == .binary && !opaque.canSave, "Non-text bytes must not be offered as editable text")
    let downloaded = try unwrap(await opaque.downloadForLocalOpening(), opaque.error ?? "Editor download failed")
    defer { try? FileManager.default.removeItem(at: downloaded.deletingLastPathComponent()) }
    try expect(try Data(contentsOf: downloaded) == payload &&
               downloaded.lastPathComponent == binary.lastPathComponent,
               "Queued external opening must use an isolated local copy with the original filename")

    let settings = AppSettings(directory: directory)
    settings.editorOptions.fontSize = 19
    settings.editorOptions.tabSize = 4
    settings.editorOptions.theme = .light
    settings.editorOptions.wordWrap = false
    settings.save()
    try expect(AppSettings(directory: directory).editorOptions == settings.editorOptions,
               "Remote editor preferences did not round-trip")

    for document in [readOnly, editor, image, opaque] { document.close() }
    await browser.close()
    await session.close()
}
