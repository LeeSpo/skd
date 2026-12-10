import AppKit
import Foundation
import SKDNative

@MainActor
func portForwardingAgainstFixture() async throws {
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

    let originalGroup = workspace.activeGroup
    let originalSSH = try unwrap(workspace.activePane?.sshSession, "Missing source SSH session")
    workspace.split(right: false)
    let split = try await waitFor("independent SSH session in the split") {
        workspace.activePortForwards.flatMap { $0 === reconnected ? nil : $0 }
    }
    let splitSSH = try unwrap(workspace.activePane?.sshSession, "Missing split SSH session")
    try expect(workspace.activePage.grid.leafIds == [originalGroup.id, workspace.activeGroup.id]
               && splitSSH !== originalSSH && originalGroup.activeTab?.pane?.sshSession === originalSSH,
               "An SSH split must reuse the connection request without replacing the source session")
    await split.refresh()
    try expect(split.forwards.isEmpty, "An SSH split must not bind the original's saved forwards again")
    try expect(workspace.closeActiveTab() && workspace.activePane?.sshSession === originalSSH,
               "Closing the split must leave the source session connected")
    try expect(try await request(restarted.localPort) == Data("skd forwarded".utf8),
               "Splitting and closing must keep the original listener running")
    try await reconnected.stop(restarted.id)
    do {
        _ = try await request(restarted.localPort)
        throw TestFailure(message: "A stopped listener still forwarded HTTP")
    } catch is URLError {
        // Expected once the local listener has closed.
    }
}
