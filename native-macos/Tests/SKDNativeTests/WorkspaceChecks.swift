import AppKit
import Foundation
import SwiftTerm
import SKDNative
import SQLite3

@MainActor
func workspacePagesAndSplitsKeepSessions() throws {
    let workspace = temporaryWorkspace()
    workspace.container.frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    try expect(!workspace.hasAnyTabs, "A fresh workspace must start without tabs")
    try expect(workspace.pages.count == 1 && workspace.groups.count == 1, "The default state is one page and one group")

    workspace.openLocalTerminal()
    try expect(workspace.hasAnyTabs, "The local terminal did not create a tab")
    let firstGroup = workspace.activeGroup.id
    try expect(workspace.activeGroup.tabs.count == 1, "An empty focused group must take the new tab")
    let firstTab = try unwrap(workspace.activeTab, "The local terminal is not active")

    workspace.split(right: true)
    let rightGroup = workspace.activeGroup.id
    try expect(rightGroup != firstGroup, "Splitting right did not create a group")
    try expect(workspace.activePage.grid.leafIds == [firstGroup, rightGroup], "Right split order differs")
    try expect(workspace.groups[firstGroup]?.tabs.map(\.id) == [firstTab.id], "A split must keep the source tab")
    let rightTab = try unwrap(workspace.activeTab, "A split must open a session in the new pane")
    try expect(workspace.activeGroup.tabs.count == 1 && rightTab.isLocal && rightTab.id != firstTab.id
               && rightTab.pane != nil && rightTab.pane !== firstTab.pane,
               "The new pane must run its own local shell")
    try expect(workspace.activePane === rightTab.pane, "The new pane's terminal must become active")
    workspace.split(right: false)
    let downGroup = workspace.activeGroup.id
    try expect(workspace.activePage.grid.leafIds == [firstGroup, rightGroup, downGroup],
               "Splitting down must append the new pane inside the split")
    workspace.container.layoutSubtreeIfNeeded()
    let rightSplit = workspace.activePage.root as? NSSplitView
    try expect(rightSplit?.arrangedSubviews.allSatisfy { $0.frame.width > 300 } == true, "A split collapsed a pane")

    try expect(workspace.groups.values.allSatisfy { $0.tabs.count == 1 }, "No split may leave a blank pane")

    workspace.focus(index: 0)
    try expect(workspace.activeGroup.id == firstGroup, "Focus did not move to the first group")
    workspace.focus(groupId: downGroup)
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
    let panesBeforeMove = workspace.activePage.grid.leafIds.count
    workspace.moveActiveTabToNewGroup(right: true, first: false)
    try expect(workspace.activeGroup.id == sourceGroup && workspace.activePage.grid.leafIds.count == panesBeforeMove,
               "Moving a pane's only tab out of it must not leave a blank pane")
    workspace.duplicateActiveTab()
    let movedTab = workspace.activeTab?.id
    let movedTerminal = try unwrap(workspace.activePane?.terminal, "The duplicate needs a terminal")
    workspace.moveActiveTabToNewGroup(right: true, first: false)
    try expect(workspace.activeGroup.id != sourceGroup, "Moving a tab must focus the new group")
    try expect(workspace.activeGroup.tabs.first?.id == movedTab, "The moved tab did not land in the new group")
    workspace.container.layoutSubtreeIfNeeded()
    try expect(movedTerminal.isDescendant(of: workspace.activeGroup.surface),
               "Refreshing the original pane must not detach the moved terminal from its new pane")
    try expect(workspace.groups[sourceGroup]?.tabs.count == 1, "The source group must keep its other tab")
    try expect(workspace.activePage.grid.leafIds.count == panesBeforeMove + 1,
               "Moving a tab must split its own group")
    try expect(workspace.activePage.grid.leafIds.contains(workspace.activeGroup.id),
               "The new group must belong to the page")

    let empty = temporaryWorkspace()
    empty.split(right: true)
    try expect(empty.groups.count == 1 && empty.activePage.grid.leafIds.count == 1,
               "Splitting without a session must not add a pane")
    try expect(!empty.closeActiveTab(), "Closing without a tab must report that nothing was closed")
    for group in workspace.groups.values {
        for tab in group.tabs { tab.pane?.disconnect() }
    }
}

@MainActor
func localSplitStartsInTheCurrentDirectoryAndTakesFocus() async throws {
    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    let target = directory.appending(path: "work; \\测试", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    defer {
        workspace.closeAll()
        try? FileManager.default.removeItem(at: directory)
    }

    let frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    let window = WorkspaceWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.workspace = workspace
    workspace.container.frame = frame
    window.contentView?.addSubview(workspace.container)
    workspace.openLocalTerminal(initialDirectory: directory.path)
    let original = try unwrap(workspace.activePane, "The source pane must host a terminal")

    func waitFor(_ message: String, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try expect(ready(), message)
    }
    try await waitFor("The source shell did not start") { workspace.activeTab?.status == .connected }
    let targetPath = target.resolvingSymlinksInPath().path
    let reportedPath = targetPath.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: ";", with: "\\x3b")
    let report = "printf '\\033]633;P;Cwd=%s\\007' \(shellEscapePath(reportedPath))"
    try expect(workspace.sendToActiveTerminal("cd \(shellEscapePath(targetPath)) && \(report)"),
               "The source shell must accept commands")
    try await waitFor("The source directory was not reported") { original.currentDirectory == targetPath }

    workspace.split(right: true)
    let newPane = try unwrap(workspace.activePane, "The split must host a new terminal")
    try await waitFor("The new shell did not start") { workspace.activeTab?.status == .connected }
    try expect(newPane !== original && window.firstResponder === newPane.terminal,
               "The independent shell must receive keyboard focus")
    try expect(workspace.sendToActiveTerminal("pwd"), "The new shell must accept commands")
    try await waitFor("The new shell did not inherit the source working directory") {
        String(decoding: newPane.terminal.getBufferAsData(), as: UTF8.self)
            .replacingOccurrences(of: "\n", with: "").contains(targetPath)
    }
    try await waitFor("The split shell was still running pwd") { !newPane.isCommandRunning }

    try expect(workspace.closeActiveTab() && workspace.activePane === original
               && window.firstResponder === original.terminal,
               "Closing the split must return keyboard focus to the source shell")
    try expect(workspace.activePage.grid.leafIds.count == 1 && workspace.activeTab?.status == .connected,
               "Closing the split must leave the original shell running")
}

@MainActor
func legacyConnectionsImportOnlyIntoANewLibrary() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let legacy = root.appendingPathComponent("localstorage.sqlite3")
    let native = root.appendingPathComponent("native")
    let records = """
    [{"id":"old-ssh","name":"旧连接","host":"test.invalid","folder":"Servers","hasStoredPassword":true}]
    """
    let folders = """
    [{"id":"old-folder","name":"Servers","path":"Servers"}]
    """
    let bookmarks = """
    [{"id":"old-forward","connectionProfileId":"old-ssh","name":"Fixture HTTP","localBindHost":"127.0.0.1",
      "localPort":8080,"remoteHost":"localhost","remotePort":80,"autoStart":true,
      "createdAt":"2026-01-01T00:00:00.000Z","updatedAt":"2026-01-01T00:00:00.000Z"},
     {"id":"orphan-forward","connectionProfileId":"deleted-connection","name":"Orphan","localBindHost":"127.0.0.1",
      "localPort":9090,"remoteHost":"localhost","remotePort":90,"autoStart":false},
     {"id":"broken-forward","connectionProfileId":"old-ssh","name":"Broken","localBindHost":"127.0.0.1",
      "localPort":8080,"remoteHost":"localhost","remotePort":70000,"autoStart":false}]
    """
    func addLegacyRows() throws {
        var handle: OpaquePointer?
        let status = sqlite3_open(legacy.path, &handle)
        defer { sqlite3_close(handle) }
        try expect(status == SQLITE_OK, "Could not open the legacy test database")
        let rows = [("skd-connections", records), ("skd-connection-folders", folders),
                    ("skd-port-forward-bookmarks", bookmarks)]
        let inserts = rows.map { key, value in
            let bytes = Data(value.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] })
            let hex = bytes.map { String(format: "%02x", $0) }.joined()
            return "INSERT INTO ItemTable VALUES ('\(key)', X'\(hex)');"
        }.joined()
        let sql = "CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value BLOB);" + inserts
        try expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK, "Could not seed the legacy test database")
    }
    try addLegacyRows()
    let original = try Data(contentsOf: legacy)
    let store = ConnectionStore(directory: native)
    try expect(store.importFromInstalledApp(databases: [legacy]) == 1, "The connection should import once")
    let saved = ConnectionStore(directory: native)
    try expect(saved.connection(id: "old-ssh")?.name == "旧连接" &&
               saved.connection(id: "old-ssh")?.hasStoredPassword == true,
               "The import must keep UTF-16 names, connection IDs and Keychain references")
    try expect(saved.folders.contains { $0.id == "old-folder" && $0.path == "Servers" },
               "The legacy folder should keep its identity")
    try expect(saved.portForwardBookmarks == [PortForwardBookmark(id: "old-forward", connectionProfileId: "old-ssh",
                                                                  name: "Fixture HTTP", localBindHost: "127.0.0.1",
                                                                  localPort: 8080, remoteHost: "localhost",
                                                                  remotePort: 80, autoStart: true)],
               "Only the bookmark of an imported connection with valid ports should survive")
    try expect(saved.importFromInstalledApp(databases: [legacy]) == 0, "Existing profiles should take precedence")
    try Data("[]".utf8).write(to: native.appendingPathComponent("connections.json"), options: .atomic)
    let emptied = ConnectionStore(directory: native)
    try expect(emptied.importFromInstalledApp(databases: [legacy]) == 0 && emptied.connections.isEmpty,
               "An intentionally empty native library should stay empty")
    try expect(try Data(contentsOf: legacy) == original, "The legacy database must remain read-only")
}

@MainActor
func legacyHostKeysImportKeepsNativeTrust() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let legacy = root.appendingPathComponent("legacy-known_hosts")
    let native = root.appendingPathComponent("native")
    try Data("""
    # installed app
    example.com ssh-ed25519 AAA
    [db.example.com]:2222 ssh-rsa BBB
    stale.example.com,alias.example.com ecdsa-sha2-nistp256 CCC
    broken
    """.utf8).write(to: legacy)
    let original = try Data(contentsOf: legacy)

    try expect(KnownHostsMigration.importFromInstalledApp(into: native, from: legacy) == 3,
               "Every parseable entry of a missing native file should be copied")
    let merged = try String(contentsOf: native.appendingPathComponent("known_hosts"), encoding: .utf8)
    try expect(merged == """
    example.com ssh-ed25519 AAA
    [db.example.com]:2222 ssh-rsa BBB
    stale.example.com,alias.example.com ecdsa-sha2-nistp256 CCC

    """, "The merged file must keep the Rust core's line format")
    try expect(KnownHostsMigration.importFromInstalledApp(into: native, from: legacy) == 0,
               "Importing twice must copy nothing")

    try Data("example.com ssh-ed25519 NATIVE\n".utf8)
        .write(to: native.appendingPathComponent("known_hosts"), options: .atomic)
    try expect(KnownHostsMigration.importFromInstalledApp(into: native, from: legacy) == 2,
               "A host the native library already trusts must not be imported again")
    let preserved = try String(contentsOf: native.appendingPathComponent("known_hosts"), encoding: .utf8)
    try expect(preserved.contains("example.com ssh-ed25519 NATIVE") && !preserved.contains("AAA"),
               "A key trusted or replaced in the native app must win over the installed app's entry")
    try expect(preserved.contains("[db.example.com]:2222 ssh-rsa BBB") &&
               preserved.contains("stale.example.com,alias.example.com ecdsa-sha2-nistp256 CCC"),
               "The hosts the native library lacks must be kept")
    try expect(KnownHostsMigration.importFromInstalledApp(into: native,
                                                          from: root.appendingPathComponent("missing")) == 0,
               "A missing installed file must import nothing")
    try expect(try Data(contentsOf: legacy) == original, "The legacy known_hosts must remain read-only")
}

@MainActor
func reconnectingALocalTabDoesNotRecurse() throws {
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
func composePaneKeepsDraftsAndSendsInput() async throws {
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

@MainActor
func connectionsAndSettingsPersist() throws {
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
func workspacePanelsKeepIndependentPreferences() throws {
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
    try expect(!workspace.showsBottomPanel && !workspace.showsPanelShortcuts && !workspace.showsRightPanel,
               "Panels should be hidden without a terminal tab")

    let tab = WorkspaceTab(id: "panel-check", name: "Local", isLocal: true, host: "localhost",
                           username: "", status: .pending, pane: Pane())
    workspace.addTab(tab)
    workspace.zenMode = true
    try expect(!workspace.showsBottomPanel && !workspace.showsPanelShortcuts && workspace.showsRightPanel,
               "Zen should hide the drawer without interrupting monitoring")
    workspace.zenMode = false
    try expect(workspace.showsBottomPanel && workspace.showsRightPanel,
               "Leaving Zen mode should restore the drawer")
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

    try Data(#"{"bottomPanelVisible":true,"bottomPanelSize":0}"#.utf8)
        .write(to: directory.appending(path: "settings.json"))
    let collapsed = AppSettings(directory: directory)
    try expect(!collapsed.bottomPanelVisible && collapsed.bottomPanelSize == 30,
               "A previously collapsed panel must start closed with a usable opening height")
}

@MainActor
func workspaceBottomPanelResizesBelowTerminal() async throws {
    let available: CGFloat = 746
    let shortcutHeight: CGFloat = 32 + 2 * 7
    let sizing = BottomPanelSizing(available: available, savedSize: 30)
    try expect(abs(sizing.height() - 223.8) < 0.01, "Opening the panel must use its saved percentage")
    try expect(abs(sizing.height(translation: -60) - 283.8) < 0.01, "Dragging up must enlarge the bottom panel")
    try expect(sizing.height(translation: -1000) == available, "The panel must stop at the top of the workspace")
    try expect(sizing.height(translation: 1000) == 0, "The panel must collapse at the bottom of the workspace")

    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    defer { try? FileManager.default.removeItem(at: directory) }
    let tab = WorkspaceTab(id: "bottom-panel-check", name: "Local", isLocal: true, host: "localhost",
                           username: "", status: .pending, pane: Pane())
    workspace.addTab(tab)
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
    window.isMovableByWindowBackground = true
    window.installContent(WorkspaceChrome(workspace: workspace))
    let content = try unwrap(window.contentView, "The workspace did not install its content")

    func expectTerminalFrame(bottom: CGFloat) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            content.layoutSubtreeIfNeeded()
            let frame = workspace.container.convert(workspace.container.bounds, to: content)
            if abs(frame.minY - bottom) < 1, abs(frame.maxY - available) < 1 { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        let frame = workspace.container.convert(workspace.container.bounds, to: content)
        throw TestFailure(message: "Expected terminal to span \(bottom)...\(available) above the bottom edge, got \(frame)")
    }

    func divider(_ offset: CGFloat) -> NSView? {
        content.layoutSubtreeIfNeeded()
        let terminal = workspace.container.convert(workspace.container.bounds, to: nil)
        return content.hitTest(content.convert(NSPoint(x: terminal.midX, y: terminal.minY + offset), from: nil))
    }

    func dragDivider(from height: CGFloat, by distance: CGFloat, closes: Bool = false) async throws {
        let terminal = workspace.container.convert(workspace.container.bounds, to: nil)
        let start = NSPoint(x: terminal.midX, y: terminal.minY - 0.5)
        let end = NSPoint(x: start.x, y: start.y + distance)
        let handle = try unwrap(content.hitTest(content.convert(start, from: nil)), "The divider did not hit a view")
        try expect(handle.identifier?.rawValue == "skd-bottom-panel-divider", "The divider must hit the native resize handle")
        try expect(!handle.mouseDownCanMoveWindow, "The divider's mouse press must never start a window drag")
        let initialWindowFrame = window.frame
        let initialPercent = workspace.settings.bottomPanelSize
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try unwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil,
                                         eventNumber: 0, clickCount: 1, pressure: 1),
                       "Could not create divider mouse event")
        }

        handle.mouseDown(with: try event(.leftMouseDown, at: start))
        handle.mouseDragged(with: try event(.leftMouseDragged, at: end))
        let draggedBottom = max(0, height + distance)
        try await expectTerminalFrame(bottom: draggedBottom)
        try expect(workspace.bottomPanelVisible, "The divider must stay visible until the mouse is released")
        try expect(workspace.settings.bottomPanelSize == initialPercent, "The height must be saved on release")
        handle.mouseUp(with: try event(.leftMouseUp, at: end))
        try await expectTerminalFrame(bottom: closes ? shortcutHeight : draggedBottom)
        try expect(window.frame == initialWindowFrame, "Dragging the divider should leave the window frame in place")
    }

    try expect(workspace.showsPanelShortcuts && !workspace.showsBottomPanel,
               "A new terminal should expose only the compact shortcuts")
    try await expectTerminalFrame(bottom: shortcutHeight)
    workspace.zenMode = true
    try await expectTerminalFrame(bottom: 0)
    workspace.zenMode = false
    try await expectTerminalFrame(bottom: shortcutHeight)
    workspace.bottomPanelVisible = true
    let initialHeight = sizing.height()
    try await expectTerminalFrame(bottom: initialHeight)
    try expect(divider(4)?.identifier?.rawValue == "skd-bottom-panel-divider",
               "The hit area must reach into the terminal above the divider")
    try expect(divider(-4)?.identifier?.rawValue == "skd-bottom-panel-divider",
               "The hit area must reach into the panel below the divider")
    try await dragDivider(from: initialHeight, by: 60)
    let expandedHeight = initialHeight + 60
    let reloaded = BottomPanelSizing(available: available, savedSize: AppSettings(directory: directory).bottomPanelSize)
    try expect(abs(reloaded.height() - expandedHeight) < 0.01, "The dragged height must round-trip through settings")
    let lastOpenPercent = workspace.settings.bottomPanelSize
    try await dragDivider(from: expandedHeight, by: -expandedHeight - 8, closes: true)
    try expect(!workspace.bottomPanelVisible && !workspace.showsBottomPanel && workspace.showsPanelShortcuts,
               "Dragging to the bottom must turn off the toolbar toggle and remove the panel")
    let closed = AppSettings(directory: directory)
    try expect(!closed.bottomPanelVisible && closed.bottomPanelSize == lastOpenPercent,
               "Closing by dragging must save visibility and keep the previous open height")

    workspace.bottomPanelVisible.toggle()
    try await expectTerminalFrame(bottom: expandedHeight)
    workspace.bottomPanelTab = .compose
    try await dragDivider(from: expandedHeight, by: 12 - expandedHeight)
    try await dragDivider(from: 12, by: available - 12)
    try expect(AppSettings(directory: directory).bottomPanelSize == 100, "The fully expanded height must persist")
    try await dragDivider(from: available, by: -30)
    try expect(workspace.activePane === tab.pane, "Resizing and toggling the panel must preserve the terminal")
}

@MainActor
func composeOpensWithFocusAndReleasesItToTheTerminal() async throws {
    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
        workspace.closeAll()
        try? FileManager.default.removeItem(at: directory)
    }
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
    window.workspace = workspace
    window.installContent(WorkspaceChrome(workspace: workspace))
    workspace.openLocalTerminal(initialDirectory: directory.path)

    func waitFor(_ message: String, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw TestFailure(message: message)
    }
    try await waitFor("No local shell") { workspace.activeTab?.status == .connected }
    try expect(workspace.showsPanelShortcuts && !workspace.fileBrowser.isAttached,
               "Showing shortcuts must not open the file browser")
    workspace.bottomPanelTab = .compose
    workspace.bottomPanelVisible = true
    try await waitFor("Opening Compose should focus the editor") { window.firstResponder is NSTextView }
    workspace.bottomPanelVisible = false
    try await waitFor("Collapsing Compose should return focus to the shell") {
        window.firstResponder === workspace.activePane?.terminal
    }
    workspace.bottomPanelVisible = true
    try await waitFor("Reopening Compose should restore editor focus") { window.firstResponder is NSTextView }
    workspace.split(right: true)
    try await waitFor("A split should take focus even with Compose open") {
        workspace.activeTab?.status == .connected && window.firstResponder === workspace.activePane?.terminal
    }
}

@MainActor
func animatedBottomPanelToggleResizesCleanlyWithoutLeakingLiveResize() async throws {
    let available: CGFloat = 746
    let collapsedHeight: CGFloat = 46
    let sizing = BottomPanelSizing(available: available, savedSize: 30)
    let openHeight = sizing.height()

    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    defer {
        workspace.closeAll()
        try? FileManager.default.removeItem(at: directory)
    }
    let pane = Pane()
    let tab = WorkspaceTab(id: "animated-bottom-panel-check", name: "Local", isLocal: true, host: "localhost",
                           username: "", status: .connected, pane: pane)
    workspace.addTab(tab)
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
    window.workspace = workspace
    window.installContent(WorkspaceChrome(workspace: workspace))
    let content = try unwrap(window.contentView, "The workspace did not install its content")

    func waitFor(_ message: String, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            content.layoutSubtreeIfNeeded()
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw TestFailure(message: message)
    }

    func terminalBottom() -> CGFloat {
        content.layoutSubtreeIfNeeded()
        return workspace.container.convert(workspace.container.bounds, to: content).minY
    }

    try await waitFor("Collapsed drawer must start at bar height") { abs(terminalBottom() - collapsedHeight) < 1 }
    try expect(!pane.terminal.inLiveResize, "Terminal should not be in live resize while idle")

    workspace.bottomPanelTab = .compose
    workspace.requestBottomPanelToggle()
    try await waitFor("Animated open must settle at the saved height and finish live resize") {
        workspace.showsBottomPanel && !pane.terminal.inLiveResize && abs(terminalBottom() - openHeight) < 1
    }

    // Rapid double toggle mid-animation must keep interactive resize reference counts balanced.
    workspace.requestBottomPanelToggle()
    try await Task.sleep(for: .milliseconds(30))
    workspace.requestBottomPanelToggle()
    try await waitFor("Interrupted close/reopen must stay open and clear live resize") {
        workspace.showsBottomPanel && !pane.terminal.inLiveResize && abs(terminalBottom() - openHeight) < 1
    }

    workspace.requestBottomPanelToggle()
    try await waitFor("Animated close must return to bar height and clear live resize") {
        !workspace.showsBottomPanel && !pane.terminal.inLiveResize && abs(terminalBottom() - collapsedHeight) < 1
    }
}

@MainActor
func workspaceFileToolbarAdaptsToWidth() async throws {
    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    defer {
        workspace.activePane?.disconnect()
        try? FileManager.default.removeItem(at: directory)
    }
    workspace.bottomPanelVisible = true
    workspace.settings.sidebarWidth = 240
    workspace.settings.rightPanelWidth = 300
    workspace.openLocalTerminal(initialDirectory: directory.path)
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 640),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
    window.installContent(WorkspaceChrome(workspace: workspace))
    let content = try unwrap(window.contentView, "Missing file browser host")

    func tableScrollView(in view: NSView) -> NSScrollView? {
        if let table = view as? NSTableView { return table.enclosingScrollView }
        for child in view.subviews {
            if let scrollView = tableScrollView(in: child) { return scrollView }
        }
        return nil
    }

    // The shared column header sits below the tabs and any wrapped file controls.
    func expectBar(height: CGFloat) async throws {
        var actual: CGFloat?
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            content.layoutSubtreeIfNeeded()
            if let table = tableScrollView(in: content) {
                let terminal = workspace.container.convert(workspace.container.bounds, to: content)
                let files = table.convert(table.bounds, to: content)
                let gap = terminal.minY - files.maxY
                if abs(gap - height) < 1 && abs(files.width - terminal.width) < 2 { return }
                actual = gap
            }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw TestFailure(message: "Expected a \(height) pt file toolbar, measured \(String(describing: actual))")
    }

    try await expectBar(height: 46 + 28)
    let pane = workspace.activePane
    workspace.rightPanelVisible = true
    try await expectBar(height: 46 + 32 + 28)
    workspace.rightPanelVisible = false
    try await expectBar(height: 46 + 28)
    try expect(workspace.activePane === pane, "Adapting file controls must preserve the terminal")
}

@MainActor
func workspaceSidebarResizesAndPersists() async throws {
    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    defer { try? FileManager.default.removeItem(at: directory) }
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
    window.isMovableByWindowBackground = true
    window.installContent(WorkspaceChrome(workspace: workspace))
    let content = try unwrap(window.contentView, "The workspace did not install its content")

    func dividerPoint(offset: CGFloat = -2) -> NSPoint {
        content.layoutSubtreeIfNeeded()
        let container = workspace.container.convert(workspace.container.bounds, to: nil)
        return NSPoint(x: container.minX + offset, y: container.midY)
    }

    func divider(at offset: CGFloat) -> NSView? {
        content.hitTest(content.convert(dividerPoint(offset: offset), from: nil))
    }

    func sidebarWidth() -> CGFloat? {
        guard let hit = divider(at: -2), hit.identifier?.rawValue == "skd-sidebar-divider" else { return nil }
        return hit.convert(hit.bounds, to: content).maxX
    }

    func expectWidth(_ expected: CGFloat) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        var last: CGFloat?
        repeat {
            last = sidebarWidth()
            if let last, abs(last - expected) < 1 { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw TestFailure(message: "Expected the sidebar to be \(expected) wide, got \(String(describing: last))")
    }

    func dragDivider(by distance: CGFloat, to width: CGFloat) async throws {
        let handle = try unwrap(divider(at: -2), "The sidebar divider did not hit a view")
        try expect(handle.identifier?.rawValue == "skd-sidebar-divider",
                   "The divider must hit the native resize handle")
        try expect(!handle.mouseDownCanMoveWindow, "The divider's mouse press must never start a window drag")
        let frame = handle.convert(handle.bounds, to: nil)
        let start = NSPoint(x: frame.midX, y: frame.midY)
        let end = NSPoint(x: start.x + distance, y: start.y)
        let initialWindowFrame = window.frame
        let savedBefore = workspace.settings.sidebarWidth
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try unwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil,
                                         eventNumber: 0, clickCount: 1, pressure: 1),
                       "Could not create sidebar mouse event")
        }

        handle.mouseDown(with: try event(.leftMouseDown, at: start))
        handle.mouseDragged(with: try event(.leftMouseDragged, at: end))
        try await expectWidth(width)
        try expect(workspace.settings.sidebarWidth == savedBefore, "The width must be saved on release")
        handle.mouseUp(with: try event(.leftMouseUp, at: end))
        try await expectWidth(width)
        try expect(window.frame == initialWindowFrame, "Dragging the divider should leave the window frame in place")
    }

    let initialWidth = content.bounds.width * 0.18
    try await expectWidth(initialWidth)
    content.layoutSubtreeIfNeeded()
    let contentEdge = workspace.container.convert(workspace.container.bounds, to: content).minX
    try expect(abs(contentEdge - initialWidth) < 1,
               "The divider must not take layout width away from the workspace")
    try expect(divider(at: -7)?.identifier?.rawValue == "skd-sidebar-divider" &&
               divider(at: -9)?.identifier?.rawValue != "skd-sidebar-divider",
               "The resize target must stay inside the 8pt gap beside the sidebar card")
    try expect(divider(at: 2)?.identifier?.rawValue != "skd-sidebar-divider",
               "The hit area must not take presses from the terminal's left edge")
    try await dragDivider(by: 60, to: initialWidth + 60)
    try expect(AppSettings(directory: directory).sidebarWidth == Double(initialWidth + 60),
               "The dragged width must round-trip through settings")

    try await dragDivider(by: 1000, to: 360)
    try expect(AppSettings(directory: directory).sidebarWidth == 360, "The sidebar must stop at its maximum width")
    try await dragDivider(by: -1000, to: 200)
    try expect(AppSettings(directory: directory).sidebarWidth == 200, "The sidebar must stop at its minimum width")

    workspace.sidebarVisible = false
    workspace.sidebarVisible = true
    try await expectWidth(200)

    try Data(#"{"sidebarWidth":9999}"#.utf8).write(to: directory.appending(path: "settings.json"))
    try expect(AppSettings(directory: directory).sidebarWidth == 360,
               "A stored width outside the range must clamp on load")
    try expect(AppSettings(directory: directory).rightPanelWidth == nil,
               "The sidebar width must not disturb the right panel's own geometry")
}

@MainActor
func draggingForegroundTerminalSplitsWithPreviousPage() async throws {
    let workspace = temporaryWorkspace()
    let frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    let window = WorkspaceWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.workspace = workspace
    workspace.container.frame = frame
    window.contentView?.addSubview(workspace.container)
    defer { workspace.closeAll() }

    func drag(_ zone: TabDropZone, cancel: Bool = false) throws {
        let group = workspace.activeGroup
        let id = try unwrap(group.activeTabId, "Missing drag source")
        workspace.container.layoutSubtreeIfNeeded()
        let bounds = group.surface.bounds
        let point = CGPoint(x: zone == .right ? bounds.maxX - 5 : bounds.midX, y: bounds.midY)
        workspace.beginTabDrag(TabDragPayload(groupId: group.id, tabId: id))
        if cancel { _ = workspace.cancelTabDrag() }
        workspace.dropDraggedTab(at: group.surface.convert(point, to: nil))
    }

    workspace.openLocalTerminal()
    let first = workspace.activeGroup
    try drag(.right)
    try expect(workspace.groups.count == 1, "A lone tab must not create an empty split")
    workspace.openLocalTerminal()
    let second = workspace.activeGroup
    workspace.openLocalTerminal()
    let third = workspace.activeGroup
    workspace.activatePage(workspace.pages[0].id)
    let moved = try unwrap(first.activeTab?.pane, "Missing terminal to move")
    let deadline = ContinuousClock.now + .seconds(5)
    while first.activeTab?.status != .connected && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    workspace.focus(groupId: first.id)
    try drag(.center)
    try drag(.right, cancel: true)
    try expect(workspace.pages.count == 3 && workspace.activeGroup === first,
               "A center drop or cancellation must not change pages")
    try drag(.right)
    workspace.container.layoutSubtreeIfNeeded()
    try expect(workspace.pages.count == 2 && workspace.groups[second.id] === second
               && workspace.activePage.grid.leafIds == [third.id, workspace.activeGroup.id],
               "The active tab should split beside the previously viewed terminal")
    try expect(workspace.activePane === moved && window.firstResponder === moved.terminal
               && moved.terminal.isDescendant(of: workspace.activeGroup.surface)
               && third.activeTab?.pane?.terminal.isDescendant(of: third.surface) == true,
               "Both live terminals must stay attached and the dragged one must have focus")
    try expect(workspace.sendToActiveTerminal("printf 'split-%s\\n' ready"), "Moved shell rejected input")
    let outputDeadline = ContinuousClock.now + .seconds(5)
    while !String(decoding: moved.terminal.getBufferAsData(), as: UTF8.self).contains("split-ready") {
        guard ContinuousClock.now < outputDeadline else { throw TestFailure(message: "Moved shell did not respond") }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor
func tabMovesAndBulkCloseKeepSessions() throws {
    let pane = CGRect(x: 0, y: 0, width: 200, height: 100)
    try expect(TabDropZone(point: CGPoint(x: 100, y: 50), in: pane) == .center,
               "The middle of a pane must merge")
    try expect(TabDropZone(point: CGPoint(x: 100, y: 95), in: pane) == .up
               && TabDropZone(point: CGPoint(x: 100, y: 5), in: pane) == .down,
               "The top and bottom quarters must split")
    try expect(TabDropZone(point: CGPoint(x: 10, y: 50), in: pane) == .left
               && TabDropZone(point: CGPoint(x: 190, y: 50), in: pane) == .right,
               "The left and right quarters must split")
    try expect(TabDropZone(point: CGPoint(x: 10, y: 95), in: pane) == .up,
               "A vertical edge must win over a horizontal one")
    try expect(TabDropZone.up.highlight(in: pane) == CGRect(x: 0, y: 50, width: 200, height: 50),
               "The preview must cover the half pane the drop would create")

    let workspace = temporaryWorkspace()
    workspace.container.frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    workspace.openLocalTerminal()
    let group = workspace.activeGroup.id
    workspace.duplicateActiveTab()
    workspace.duplicateActiveTab()
    let ids = workspace.activeGroup.tabs.map(\.id)
    try expect(ids.count == 3, "Duplicating twice must leave three tabs in one group")

    let surface = try unwrap(workspace.groups[group]?.surface, "The group must own a surface")
    workspace.container.layoutSubtreeIfNeeded()
    try expect(surface.subviews.count == 2, "A pane must host its content and the drop preview")
    try expect(surface.subviews[0].frame == surface.bounds,
               "All tabs belong to the titlebar, leaving the full pane for its content")

    workspace.reorderTab(groupId: group, from: 2, to: 0)
    try expect(workspace.activeGroup.tabs.map(\.id) == [ids[2], ids[0], ids[1]],
               "REORDER_TAB must move the tab and keep the active one")
    try expect(workspace.activeGroup.activeTabId == ids[2], "Reordering must not change the active tab")
    workspace.reorderTab(groupId: group, from: 0, to: 0)
    try expect(workspace.activeGroup.tabs.map(\.id) == [ids[2], ids[0], ids[1]],
               "A reorder onto the same index must change nothing")

    workspace.activateTab(groupId: group, tabId: ids[0])
    try expect(workspace.activeGroup.activeTabId == ids[0], "ACTIVATE_TAB must select the tab")

    workspace.closeTabs(groupId: group, keeping: { $0 >= 1 })
    try expect(workspace.activeGroup.tabs.map(\.id) == [ids[0], ids[1]],
               "Close to left must drop the tabs before the pivot")
    workspace.closeTabs(groupId: group, keeping: { $0 <= 0 })
    try expect(workspace.activeGroup.tabs.map(\.id) == [ids[0]],
               "Close to right must drop the tabs after the pivot")
    workspace.closeOtherTabs(groupId: group, tabId: ids[0])
    try expect(workspace.activeGroup.tabs.map(\.id) == [ids[0]], "Close others must keep the pivot")

    // A second pane on the same page takes the tab that leaves the first one.
    workspace.split(right: true)
    let rightGroup = workspace.activeGroup.id
    let rightTab = try unwrap(workspace.activeTab?.id, "The split must open a session in the new pane")
    try expect(workspace.activePage.grid.leafIds == [group, rightGroup], "The split must add a pane")
    try expect(workspace.groups[rightGroup]?.surface.subviews.count == 2,
               "A split pane must not add a second tab bar")

    let terminalHost = surface.subviews[0]
    workspace.moveTab(groupId: group, tabId: ids[0], toGroup: rightGroup, index: 0)
    try expect(workspace.groups[rightGroup]?.tabs.map(\.id) == [ids[0], rightTab],
               "MOVE_TAB must insert at the requested index")
    try expect(workspace.groups[rightGroup]?.activeTabId == ids[0], "The moved tab must become active")
    try expect(workspace.groups[rightGroup]?.surface.subviews[0] === terminalHost,
               "Moving a tab must preserve its live terminal host")
    try expect(workspace.groups[group] == nil, "An emptied source group must collapse")
    try expect(workspace.activePage.grid.leafIds == [rightGroup], "The split must collapse with its empty pane")

    // An edge drop on another pane splits that pane instead.
    workspace.split(right: true)
    let thirdGroup = workspace.activeGroup.id
    let thirdTab = try unwrap(workspace.activeTab?.id, "The second split must open a session")
    let rightSurface = try unwrap(workspace.groups[rightGroup]?.surface, "Missing target pane")
    let thirdSurface = try unwrap(workspace.groups[thirdGroup]?.surface, "Missing source pane")
    workspace.container.layoutSubtreeIfNeeded()
    workspace.beginTabDrag(TabDragPayload(groupId: thirdGroup, tabId: thirdTab))
    workspace.dropDraggedTab(at: thirdSurface.convert(CGPoint(x: 5, y: thirdSurface.bounds.midY), to: nil))
    try expect(workspace.activePage.grid.leafIds == [rightGroup, thirdGroup]
               && workspace.groups[thirdGroup]?.activeTabId == thirdTab,
               "Dropping a pane's only tab on its own edge must not leave a blank pane")
    let leftEdge = rightSurface.convert(CGPoint(x: 5, y: rightSurface.bounds.midY), to: nil)
    workspace.beginTabDrag(TabDragPayload(groupId: thirdGroup, tabId: thirdTab))
    try expect(workspace.cancelTabDrag(), "An active drag must be cancellable")
    workspace.dropDraggedTab(at: leftEdge)
    try expect(workspace.groups[thirdGroup]?.activeTabId == thirdTab, "A cancelled drag must leave the source intact")
    workspace.beginTabDrag(TabDragPayload(groupId: thirdGroup, tabId: thirdTab))
    workspace.dropDraggedTab(at: leftEdge)
    let newGroup = workspace.activeGroup.id
    try expect(newGroup != rightGroup && newGroup != thirdGroup, "The edge drop must create a group")
    try expect(workspace.activePage.grid.leafIds == [newGroup, rightGroup],
               "A drop on the left edge must place the new pane first")
    try expect(workspace.groups[thirdGroup] == nil, "The emptied source pane must collapse")
    try expect(workspace.activeGroup.tabs.map(\.id) == [thirdTab], "The dropped tab must land in the new pane")

    for group in workspace.groups.values {
        for tab in group.tabs { tab.pane?.disconnect() }
    }
}
