import AppKit
import Observation
import SwiftTerm
import SwiftUI

package enum TabStatus {
    case connected, connecting, disconnected, pending
}

package enum BusySessionCloseAction {
    case closeTabs, quit

    @MainActor fileprivate func confirm(count: Int) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch self {
        case .closeTabs:
            alert.messageText = "Command still running"
            alert.informativeText = count == 1
                ? "This session still has a command running. Close it anyway?"
                : "\(count) sessions still have a command running. Close them anyway?"
        case .quit:
            alert.messageText = "Quit skd?"
            let sessions = count == 1 ? "1 session still has" : "\(count) sessions still have"
            alert.informativeText = "\(sessions) a command running. Quit anyway?"
        }
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: self == .quit ? "Quit Anyway" : "Close Anyway").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}

/// One session inside a group, mirroring `TerminalTab` in
/// `src/lib/terminal-group-types.ts`.
@MainActor
package struct WorkspaceTab {
    package let id: String
    package var name: String
    package let isLocal: Bool
    package var host: String
    package var username: String
    private var terminalStatus: TabStatus
    package var status: TabStatus {
        get { filePage?.status ?? terminalStatus }
        set { terminalStatus = newValue }
    }
    fileprivate enum Content {
        case terminal(Pane)
        case files(DualPaneModel)
    }
    fileprivate let content: Content
    package var pane: Pane? {
        if case .terminal(let pane) = content { return pane }
        return nil
    }
    package var filePage: DualPaneModel? {
        if case .files(let model) = content { return model }
        return nil
    }
    /// The saved connection this tab came from, so duplicates share its base id.
    package var originalConnectionId: String?
    /// The request the session started with; reconnect, duplicate and
    /// Save Connection reuse it instead of asking for credentials again.
    package var request: ConnectionRequest?

    package init(id: String, name: String, isLocal: Bool, host: String, username: String,
                 status: TabStatus, pane: Pane,
                 originalConnectionId: String? = nil, request: ConnectionRequest? = nil) {
        self.init(id: id, name: name, isLocal: isLocal, host: host, username: username,
                  status: status, content: .terminal(pane), originalConnectionId: originalConnectionId, request: request)
    }

    fileprivate init(id: String, name: String, isLocal: Bool, host: String, username: String,
                     status: TabStatus, content: Content,
                     originalConnectionId: String? = nil, request: ConnectionRequest? = nil) {
        self.id = id
        self.name = name
        self.isLocal = isLocal
        self.host = host
        self.username = username
        terminalStatus = status
        self.content = content
        self.originalConnectionId = originalConnectionId
        self.request = request
    }

    package var displayName: String { name }
}

/// One visible pane of a page, mirroring `PaneSession`.
@MainActor
package struct PaneSession {
    package let groupId: String
    package let tab: WorkspaceTab
    package let tabs: [WorkspaceTab]
}

/// `SplitDirection` in `src/lib/terminal-group-types.ts`.
package enum SplitDirection: Sendable {
    case up, down, left, right

    /// `insertSplit`: left and right place the panes side by side.
    var horizontal: Bool { self == .left || self == .right }
    /// The new pane takes the first slot for `left` and `up`.
    var placesNewGroupFirst: Bool { self == .left || self == .up }
}

package indirect enum GridNode {
    case leaf(String)
    case branch(horizontal: Bool, children: [GridNode])

    package var leafIds: [String] {
        switch self {
        case .leaf(let id): [id]
        case .branch(_, let children): children.flatMap(\.leafIds)
        }
    }

    package func replacingLeaf(_ groupId: String, with replacement: GridNode) -> GridNode {
        switch self {
        case .leaf(let id): return id == groupId ? replacement : self
        case .branch(let horizontal, let children):
            return .branch(horizontal: horizontal, children: children.map { $0.replacingLeaf(groupId, with: replacement) })
        }
    }

    package func removingLeaf(_ groupId: String) -> GridNode? {
        guard leafIds.contains(groupId) else { return self }
        switch self {
        case .leaf: return nil
        case .branch(let horizontal, let children):
            let kept = children.compactMap { $0.removingLeaf(groupId) }
            if kept.count == 1 { return kept[0] }
            return .branch(horizontal: horizontal, children: kept)
        }
    }
}

@MainActor @Observable
package final class WorkspaceGroup {
    package let id: String
    package var tabs: [WorkspaceTab] = []
    package var activeTabId: String?
    package let surface: GroupSurface

    init(id: String) {
        self.id = id
        self.surface = GroupSurface(groupId: id)
    }

    package var activeTab: WorkspaceTab? { tabs.first { $0.id == activeTabId } }

    /// `getTabDisplayName` in `src/lib/terminal-group-utils.ts`: tabs opened from
    /// the same connection are numbered inside their group.
    package func displayName(of tab: WorkspaceTab) -> String {
        let base = tab.originalConnectionId ?? tab.id
        let siblings = tabs.filter { ($0.originalConnectionId ?? $0.id) == base }
        guard siblings.count > 1, let index = siblings.firstIndex(where: { $0.id == tab.id }) else {
            return tab.name
        }
        return "\(tab.name) (\(index + 1))"
    }
}

@MainActor @Observable
package final class WorkspacePage {
    package let id: String
    package var grid: GridNode
    package var activeGroupId: String
    package var root: NSView

    init(id: String, grid: GridNode, activeGroupId: String, root: NSView) {
        self.id = id
        self.grid = grid
        self.activeGroupId = activeGroupId
        self.root = root
    }
}

@MainActor @Observable
package final class Workspace {
    package enum RightPanelTab: String, CaseIterable { case monitor = "Monitor", logs = "Logs" }
    package enum BottomPanelTab: String, CaseIterable { case fileBrowser, compose }

    package let container = NSView()
    package let appearance = ChromeAppearance()
    package let connections: ConnectionStore
    package let settings: AppSettings
    package let fileBrowser = FileBrowserModel()
    let transferQueue = TransferQueueModel()
    let editorWindows = RemoteEditorWindows()
    package var sidebarVisible = true
    package var zenMode = false
    package var settingsOpen = false
    package var rightPanelTab: RightPanelTab = .monitor
    /// `bottomPanelTab` in `src/App.tsx`, which lives for the session only.
    package var bottomPanelTab: BottomPanelTab = .fileBrowser
    package let composeDrafts = ComposeDraftStore()
    package var connectionDialog: PendingConnection?
    @ObservationIgnored private var tabDrag: TabDragPayload?
    @ObservationIgnored private let titlebarTabs = NSHashTable<TabDragSourceView>.weakObjects()
    @ObservationIgnored private weak var tabDropLabel: TabDragSourceView?
    @ObservationIgnored private weak var tabDropSurface: GroupSurface?
    package private(set) var portForwardDialog: PortForwardSession?
    package let version = "1.3.0"
    /// Persisted with the rest of the layout, so the panel reopens where it was.
    package var bottomPanelVisible: Bool {
        get { settings.bottomPanelVisible }
        set {
            settings.bottomPanelVisible = newValue
            settings.save()
        }
    }
    package var rightPanelVisible: Bool {
        get { settings.rightPanelVisible }
        set {
            settings.rightPanelVisible = newValue
            settings.save()
        }
    }
    package private(set) var pages: [WorkspacePage] = []
    package private(set) var groups: [String: WorkspaceGroup] = [:]
    package private(set) var activePageId = ""
    private var nextGroupId = 1
    private var nextPageId = 1
    @ObservationIgnored private var rootConstraints: [NSLayoutConstraint] = []
    @ObservationIgnored private var shownRoot: NSView?
    @ObservationIgnored private var isConfirmingBusyClose = false
    private let confirmBusyClose: (BusySessionCloseAction, Int) -> Bool

    /// One presentation of the connection dialog: a new connection, or an edit
    /// of a saved record.
    package struct PendingConnection: Identifiable {
        package let id = UUID()
        package let editing: ConnectionRecord?
    }

    package init(connections: ConnectionStore? = nil, settings: AppSettings? = nil,
                 confirmBusyClose: ((BusySessionCloseAction, Int) -> Bool)? = nil) {
        let settings = settings ?? AppSettings()
        self.connections = connections ?? ConnectionStore()
        self.settings = settings
        self.confirmBusyClose = confirmBusyClose ?? { $0.confirm(count: $1) }
        appearance.theme = settings.theme
        appearance.palette = settings.palette
        let group = makeGroup()
        let page = makePage(grid: .leaf(group.id), activeGroupId: group.id, root: group.surface)
        pages = [page]
        activePageId = page.id
        refresh(group)
        show(page)
    }

    // MARK: - Queries

    package var activePage: WorkspacePage { pages.first { $0.id == activePageId } ?? pages[0] }
    package var activeGroup: WorkspaceGroup { groups[activePage.activeGroupId] ?? groups.values.first! }
    package var activeTab: WorkspaceTab? { activeGroup.activeTab }
    package var activePane: Pane? { activeTab?.pane }
    package var activePortForwards: PortForwardSession? { activePane?.portForwards }
    package var activeFilePage: DualPaneModel? { activeTab?.filePage }
    package var showsBottomPanel: Bool { activePane != nil && bottomPanelVisible }
    package var showsRightPanel: Bool { activePane != nil && rightPanelVisible }
    package var activeMonitorSSH: NativeSshSession? {
        guard showsRightPanel, let pane = activePane, pane.connected else { return nil }
        return pane.sshSession
    }
    package var hasAnyTabs: Bool { groups.values.contains { !$0.tabs.isEmpty } }
    package var activeConnectionId: String? { activeTab?.originalConnectionId ?? activeTab?.request?.record?.id }

    func transferSession(for id: String) -> NativeSshSession? {
        guard let tab = groups.values.lazy.flatMap(\.tabs).first(where: { $0.id == id && $0.status == .connected })
        else { return nil }
        return tab.pane?.sshSession ?? tab.filePage?.ssh
    }

    /// `sendToTerminal(connectionId, text, COMPOSE_PANE_SEND_OPTIONS)` in
    /// `src/lib/terminal-input-context.tsx`: the compose draft reaches the active
    /// terminal as raw PTY input.
    package func sendToActiveTerminal(_ text: String) -> Bool {
        guard let pane = activePane, pane.connected else { return false }
        pane.enqueue(Array(ComposePayload.prepare(text).utf8)[...])
        return true
    }

    /// The pane waiting for its host key to be trusted, if any.
    package var paneAwaitingTrust: Pane? {
        for group in groups.values.sorted(by: { (Int($0.id) ?? 0) < (Int($1.id) ?? 0) }) {
            if let tab = group.tabs.first(where: { $0.pane?.fingerprint != nil }) { return tab.pane }
        }
        return nil
    }

    /// The pane waiting for a keyboard-interactive answer, if any.
    package var paneAwaitingKeyboardInteractive: Pane? {
        for group in groups.values.sorted(by: { (Int($0.id) ?? 0) < (Int($1.id) ?? 0) }) {
            if let tab = group.tabs.first(where: { $0.pane?.keyboardInteractive != nil }) { return tab.pane }
        }
        return nil
    }

    package var recentConnections: [WelcomeScreen.RecentConnection] {
        connections.recent(limit: 8).map {
            WelcomeScreen.RecentConnection(id: $0.id, name: $0.name, username: $0.username, host: $0.host)
        }
    }

    package func displayName(of tab: WorkspaceTab) -> String {
        groups.values.first { $0.tabs.contains { $0.id == tab.id } }?.displayName(of: tab) ?? tab.name
    }

    /// Active session of every pane of a page, in grid order.
    package func sessions(of page: WorkspacePage) -> [PaneSession] {
        page.grid.leafIds.compactMap { groupId in
            guard let group = groups[groupId], let tab = group.activeTab else { return nil }
            return PaneSession(groupId: groupId, tab: tab, tabs: group.tabs)
        }
    }

    // MARK: - Tabs

    /// `openLocalTerminal` in `src/App.tsx`: a folder macOS asked the app to open
    /// starts the shell there and names the tab after it.
    package func openLocalTerminal(initialDirectory: String? = nil) {
        let tab = WorkspaceTab(id: "local-\(UUID().uuidString)",
                               name: initialDirectory.map(Self.folderName) ?? "Local", isLocal: true,
                               host: "localhost", username: "", status: .connecting, pane: Pane())
        addTab(tab)
        startSession(for: tab, initialDirectory: initialDirectory)
    }

    /// `initialDirectory.replace(/\/+$/, '').split('/').pop() || '/'` there.
    private static func folderName(of path: String) -> String {
        let trimmed = path.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        let last = trimmed.split(separator: "/").last.map(String.init) ?? ""
        return last.isEmpty ? "/" : last
    }

    package func newConnection() {
        connectionDialog = PendingConnection(editing: nil)
    }

    package func openPortForwarding() { portForwardDialog = activePortForwards }

    /// Check the browser's transport too, since reattaching the bottom panel
    /// after a tab switch can briefly leave the previous filesystem in view.
    package func openInLogMonitor(_ path: String, from ssh: NativeSshSession) {
        guard let pane = activePane, pane.connected, pane.sshSession === ssh else { return }
        pane.logMonitor.openFile(path)
        rightPanelVisible = true
        rightPanelTab = .logs
    }

    func openRemoteFile(_ entry: RemoteEntry, from browser: SftpSession, mode: RemoteFileViewMode) {
        guard !entry.isDirectory, let tab = activeTab, tab.status == .connected,
              let owner = tab.pane.map({ $0 as AnyObject }) ?? tab.filePage.map({ $0 as AnyObject }),
              (tab.pane?.sshSession ?? tab.filePage?.ssh) === browser.ssh else { return }
        let name = displayName(of: tab)
        let key = RemoteEditorWindows.Key(owner: ObjectIdentifier(owner), path: entry.path, mode: mode)
        editorWindows.show(key: key, model: RemoteFileEditorModel(
            entry: entry, mode: mode, connectionID: tab.id, connectionName: name,
            session: { [weak pane = tab.pane, weak files = tab.filePage] in
                if let pane, pane.connected { return pane.sshSession }
                if let files, files.status == .connected { return files.ssh }
                return nil
            }), settings: settings)
    }

    func closePortForwarding() { portForwardDialog = nil }

    package func editConnection(_ record: ConnectionRecord) {
        connectionDialog = PendingConnection(editing: record)
    }

    /// Opens a saved connection. Without stored credentials the dialog opens
    /// pre-filled instead, exactly like `handleOpenSavedConnection`.
    package func connect(_ record: ConnectionRecord) {
        guard hasStoredCredentials(record) else {
            connectionDialog = PendingConnection(editing: record)
            return
        }
        connect(ConnectionRequest(
            record: record, host: record.host, port: record.port, username: record.username,
            authMethod: record.authMethod,
            password: connections.secret(.password, for: record.id) ?? "",
            privateKeySource: record.privateKeySource ?? "path",
            privateKeyPath: record.privateKeyPath ?? "",
            privateKeyContent: connections.secret(.privateKey, for: record.id) ?? "",
            passphrase: connections.secret(.passphrase, for: record.id) ?? "",
            compression: true, keepAlive: true,
            keepAliveInterval: settings.keepAliveInterval, serverAliveCountMax: 3))
    }

    /// Opens a tab for a request built by the connection dialog.
    package func connect(_ request: ConnectionRequest) {
        guard ["SSH", "SFTP", "FTP"].contains(request.protocolName) else {
            if let record = request.record { editConnection(record) }
            return
        }
        let record = request.record
        let existsAnywhere = record.map { record in
            groups.values.flatMap(\.tabs).contains {
                $0.id == record.id || $0.originalConnectionId == record.id
            }
        } ?? false
        let sessionId = record.map { existsAnywhere ? "\($0.id)-dup-\(UUID().uuidString)" : $0.id }
            ?? "\(request.protocolName.lowercased())-\(UUID().uuidString)"
        let name = record?.name.isEmpty == false ? record!.name : request.host
        let content: WorkspaceTab.Content = request.protocolName == "SSH" ? .terminal(Pane())
            : .files(DualPaneModel(id: sessionId, name: name, request: request))
        let tab = WorkspaceTab(id: sessionId, name: name, isLocal: false, host: request.host,
                               username: request.username, status: .connecting, content: content,
                               originalConnectionId: existsAnywhere ? record?.id : nil,
                               request: request)
        addTab(tab)
        if let record { connections.markConnected(record.id) }
        startSession(for: tab)
    }

    /// ⌘S: persists the active remote tab.
    package func saveActiveConnection() {
        guard let tab = activeTab, !tab.isLocal, let request = tab.request else { return }
        let profileId = tab.originalConnectionId ?? request.record?.id ?? tab.id
        var record = connections.connection(id: profileId) ?? request.record ?? ConnectionRecord(
            id: profileId,
            name: tab.name.isEmpty ? request.host : tab.name,
            host: request.host, port: request.port, username: request.username,
            authMethod: request.authMethod)
        record.host = request.host
        record.port = request.port
        record.username = request.username
        record.protocolName = request.protocolName
        record.ftpsEnabled = request.ftpsEnabled
        record.authMethod = request.authMethod
        record.privateKeySource = request.privateKeySource
        record.privateKeyPath = request.privateKeyPath.isEmpty ? nil : request.privateKeyPath
        // `store` replaces every secret of the connection, so the ones the tab
        // no longer holds have to be read back first.
        var secrets: [ConnectionSecretKind: String] = [:]
        for kind in ConnectionSecretKind.allCases {
            if let value = connections.secret(kind, for: record.id), !value.isEmpty { secrets[kind] = value }
        }
        if !request.password.isEmpty { secrets[.password] = request.password }
        if !request.passphrase.isEmpty { secrets[.passphrase] = request.passphrase }
        if !request.privateKeyContent.isEmpty { secrets[.privateKey] = request.privateKeyContent }
        connections.store(secrets, for: record.id)
        record.hasStoredPassword = secrets[.password] != nil
        record.hasStoredPassphrase = secrets[.passphrase] != nil
        record.hasStoredPrivateKey = secrets[.privateKey] != nil
        record.hasStoredPublicKeyCredentials = secrets[.publicKeyCredentials] != nil
        connections.upsert(record)
    }

    private func hasStoredCredentials(_ record: ConnectionRecord) -> Bool {
        switch record.authMethod {
        case "anonymous", "keyboard-interactive": return true
        case "password": return record.hasStoredPassword
        default:
            return record.hasStoredPrivateKey || record.hasStoredPublicKeyCredentials
                || !(record.privateKeyPath ?? "").isEmpty
        }
    }

    private func authMethod(for request: ConnectionRequest) -> NativeAuthMethod {
        switch request.authMethod {
        case "publickey":
            let passphrase = request.passphrase.isEmpty ? nil : request.passphrase
            if request.privateKeySource == "paste", !request.privateKeyContent.isEmpty {
                return .publicKeyContent(content: request.privateKeyContent, passphrase: passphrase)
            }
            return .publicKeyFile(path: request.privateKeyPath, passphrase: passphrase)
        case "keyboard-interactive":
            return .keyboardInteractive
        default:
            return .password(password: request.password)
        }
    }

    /// Starts the session a tab was created for, with the app's connection settings.
    private func startSession(for tab: WorkspaceTab, initialDirectory: String? = nil) {
        if tab.isLocal {
            tab.pane?.startLocal(initialDirectory: initialDirectory)
            return
        }
        guard let request = tab.request else { return }
        let auth = authMethod(for: request)
        let timeout = UInt64(settings.connectionTimeout)
        let keepAlive = UInt64(request.keepAlive ? request.keepAliveInterval : settings.keepAliveInterval)
        if let files = tab.filePage {
            files.start(options: NativeSshOptions(timeoutSeconds: timeout, keepAliveSeconds: keepAlive,
                                                  authMethod: auth, hostKeyVerification: settings.hostKeyVerification))
            return
        }
        guard let pane = tab.pane else { return }
        pane.host = request.host
        pane.port = String(request.port)
        pane.username = request.username
        pane.password = request.password
        pane.auth = auth
        pane.start(auth: auth,
                   hostKeyVerification: settings.hostKeyVerification,
                   timeoutSeconds: timeout, keepAliveSeconds: keepAlive)
    }

    /// `ADD_TAB`: an empty focused group takes the tab, otherwise a new page is opened.
    package func addTab(_ tab: WorkspaceTab) {
        let group = activeGroup
        guard group.tabs.isEmpty, tab.filePage == nil || activePage.grid.leafIds.count == 1 else {
            let fresh = makeGroup()
            fresh.tabs = [tab]
            fresh.activeTabId = tab.id
            let page = makePage(grid: .leaf(fresh.id), activeGroupId: fresh.id, root: fresh.surface)
            observe(tab)
            refresh(fresh)
            activatePage(page.id)
            return
        }
        group.tabs.append(tab)
        group.activeTabId = tab.id
        observe(tab)
        refresh(group)
    }

    package func duplicateActiveTab() {
        guard let tab = activeTab else { return }
        duplicateTab(id: tab.id)
    }

    package func duplicateTab(id: String) {
        guard let tab = groups.values.flatMap(\.tabs).first(where: { $0.id == id }),
              let group = groups.values.first(where: { $0.tabs.contains { $0.id == id } }),
              let copy = makeDuplicate(of: tab) else { return }
        group.tabs.append(copy)
        group.activeTabId = copy.id
        observe(copy)
        refresh(group)
        startSession(for: copy)
    }

    /// A new, independent session for the same target: another local shell, or
    /// a connection that reuses the request the source tab started with.
    private func makeDuplicate(of tab: WorkspaceTab) -> WorkspaceTab? {
        if tab.isLocal {
            return WorkspaceTab(id: "local-\(UUID().uuidString)", name: tab.name, isLocal: true,
                                host: tab.host, username: tab.username, status: .connecting, pane: Pane())
        }
        guard let request = tab.request else { return nil }
        // The duplicate shares the source's base id so the group numbers it.
        let base = tab.originalConnectionId ?? tab.id
        let id = "\(base)-dup-\(UUID().uuidString)"
        let content: WorkspaceTab.Content = tab.filePage == nil ? .terminal(Pane())
            : .files(DualPaneModel(id: id, name: tab.name, request: request))
        return WorkspaceTab(id: id,
                            name: tab.name, isLocal: false, host: tab.host, username: tab.username,
                            status: .connecting, content: content,
                            originalConnectionId: base, request: request)
    }

    package func reconnectTab(id: String) {
        guard let tab = groups.values.flatMap(\.tabs).first(where: { $0.id == id }) else { return }
        if tab.filePage != nil {
            startSession(for: tab)
            return
        }
        guard let pane = tab.pane else { return }
        guard !tab.isLocal, tab.request != nil else {
            pane.reconnect()
            return
        }
        pane.disconnect(message: "Reconnecting…")
        pane.clearScreen()
        startSession(for: tab)
    }

    package func closeActiveTab() -> Bool {
        let group = activeGroup
        if let tab = group.activeTab {
            // An active tab consumes the Close action even if the user cancels.
            closeTabs([tab], in: group)
            return true
        }
        if group.tabs.isEmpty, groups.count > 1 {
            removeGroupIfPossible(group)
            focus(groupId: activeGroup.id)
            return true
        }
        return hasAnyTabs
    }

    package func closeTab(groupId: String, tabId: String) {
        guard let group = groups[groupId], let tab = group.tabs.first(where: { $0.id == tabId }) else { return }
        closeTabs([tab], in: group)
    }

    private func closeTabs(_ tabs: [WorkspaceTab], in group: WorkspaceGroup) {
        guard confirmClosingBusySessions(.closeTabs, among: tabs) else { return }
        let restoresFocus = group.id == activeGroup.id && tabs.contains { $0.id == group.activeTabId }
        for tab in tabs { removeTab(group, tabId: tab.id) }
        if restoresFocus { focus(groupId: activeGroup.id) }
    }

    private func removeTab(_ group: WorkspaceGroup, tabId: String) {
        guard let index = group.tabs.firstIndex(where: { $0.id == tabId }) else { return }
        let tab = group.tabs[index]
        tab.pane?.disconnect()
        tab.filePage?.disconnect()
        group.surface.release(tabId)
        group.tabs.remove(at: index)
        if group.activeTabId == tabId {
            group.activeTabId = group.tabs.indices.contains(index) ? group.tabs[index].id : group.tabs.last?.id
        }
        if group.tabs.isEmpty, groups.count > 1 {
            removeGroupIfPossible(group)
        } else {
            refresh(group)
        }
    }

    package func closeOtherTabs(groupId: String, tabId: String) {
        guard let group = groups[groupId], group.tabs.contains(where: { $0.id == tabId }) else { return }
        closeTabs(group.tabs.filter { $0.id != tabId }, in: group)
    }

    package func closeTabs(groupId: String, keeping: (Int) -> Bool) {
        guard let group = groups[groupId] else { return }
        let tabs = group.tabs.enumerated().reversed().compactMap { keeping($0.offset) ? nil : $0.element }
        closeTabs(tabs, in: group)
    }

    func confirmClosingBusySessions(_ action: BusySessionCloseAction) -> Bool {
        confirmClosingBusySessions(action, among: groups.values.lazy.flatMap(\.tabs))
    }

    private func confirmClosingBusySessions(_ action: BusySessionCloseAction,
                                            among tabs: some Sequence<WorkspaceTab>) -> Bool {
        guard !isConfirmingBusyClose else { return false }
        let count = tabs.count { $0.status == .connected && $0.pane?.isCommandRunning == true }
        guard count > 0 else { return true }
        isConfirmingBusyClose = true
        defer { isConfirmingBusyClose = false }
        return confirmBusyClose(action, count)
    }

    package func activateAdjacentTab(forward: Bool, wrapping: Bool) {
        let group = activeGroup
        guard group.tabs.count > 1, let activeId = group.activeTabId,
              let index = group.tabs.firstIndex(where: { $0.id == activeId }) else { return }
        var next = index + (forward ? 1 : -1)
        if wrapping {
            next = (next + group.tabs.count) % group.tabs.count
        } else {
            guard group.tabs.indices.contains(next) else { return }
        }
        group.activeTabId = group.tabs[next].id
        refresh(group)
    }

    /// `ACTIVATE_TAB`
    package func activateTab(groupId: String, tabId: String) {
        guard let group = groups[groupId], group.tabs.contains(where: { $0.id == tabId }) else { return }
        group.activeTabId = tabId
        refresh(group)
        focus(groupId: groupId)
    }

    /// `REORDER_TAB`: the active tab stays active.
    package func reorderTab(groupId: String, from fromIndex: Int, to toIndex: Int) {
        guard let group = groups[groupId], group.tabs.indices.contains(fromIndex),
              group.tabs.indices.contains(toIndex), fromIndex != toIndex else { return }
        let tab = group.tabs.remove(at: fromIndex)
        group.tabs.insert(tab, at: toIndex)
        refresh(group)
    }

    /// `MOVE_TAB`: the tab joins another group at `index`, or at its end.
    package func moveTab(groupId: String, tabId: String, toGroup targetGroupId: String, index: Int?) {
        guard groupId != targetGroupId,
              let source = groups[groupId], let target = groups[targetGroupId],
              let from = source.tabs.firstIndex(where: { $0.id == tabId }) else { return }
        let affectsFocus = activeGroup.id == groupId || activeGroup.id == targetGroupId
        let tab = source.tabs.remove(at: from)
        if source.activeTabId == tabId {
            source.activeTabId = source.tabs.indices.contains(from) ? source.tabs[from].id : source.tabs.last?.id
        }
        source.surface.transferHost(tabId, to: target.surface)
        target.tabs.insert(tab, at: min(max(0, index ?? target.tabs.count), target.tabs.count))
        target.activeTabId = tab.id
        refresh(target)
        if source.tabs.isEmpty { removeGroupIfPossible(source) }
        else { refresh(source) }
        if affectsFocus { focus(groupId: activeGroup.id) }
    }

    /// `MOVE_TAB_TO_NEW_GROUP`: the tab splits out of `targetGroupId`, which
    /// defaults to its own group. Splitting its own group needs another tab to
    /// stay behind, so no pane is left blank; splitting another group collapses
    /// a source that empties.
    package func moveTabToNewGroup(groupId: String, tabId: String, direction: SplitDirection,
                                   targetGroupId: String? = nil) {
        let splitAt = targetGroupId ?? groupId
        guard let source = groups[groupId], groups[splitAt] != nil,
              splitAt != groupId || source.tabs.count > 1,
              let page = pages.first(where: { $0.grid.leafIds.contains(splitAt) }),
              let from = source.tabs.firstIndex(where: { $0.id == tabId }),
              source.tabs[from].filePage == nil else { return }
        let tab = source.tabs.remove(at: from)
        if source.activeTabId == tabId {
            source.activeTabId = source.tabs.indices.contains(from) ? source.tabs[from].id : source.tabs.last?.id
        }
        let destination = makeGroup()
        source.surface.transferHost(tabId, to: destination.surface)
        destination.tabs = [tab]
        destination.activeTabId = tab.id
        insertSplit(in: page, groupId: splitAt, newGroup: destination,
                    horizontal: direction.horizontal, newFirst: direction.placesNewGroupFirst)
        page.activeGroupId = destination.id
        refresh(destination)
        if source.tabs.isEmpty { removeGroupIfPossible(source) }
        else { refresh(source) }
        if page.id == activePageId { focus(groupId: destination.id) }
    }

    /// `MOVE_TAB_TO_NEW_GROUP` on the active tab; a pane's only tab stays put.
    package func moveActiveTabToNewGroup(right: Bool, first: Bool) {
        guard let tab = activeTab else { return }
        let direction: SplitDirection = right ? (first ? .left : .right) : (first ? .up : .down)
        moveTabToNewGroup(groupId: activeGroup.id, tabId: tab.id, direction: direction)
    }

    // MARK: - Tab dragging

    private enum TabDropTarget {
        case titlebar(TabDragSourceView, index: Int, before: Bool)
        case pane(GroupSurface, TabDropZone)
    }

    func registerTitlebarTab(_ label: TabDragSourceView) {
        titlebarTabs.add(label)
    }

    package func beginTabDrag(_ payload: TabDragPayload) {
        cancelTabDrag()
        tabDrag = payload
    }

    func previewTabDrop(at point: CGPoint) {
        switch tabDropTarget(at: point) {
        case let .titlebar(label, _, before):
            if tabDropLabel !== label { tabDropLabel?.insertBefore = nil }
            label.insertBefore = before
            tabDropLabel = label
            tabDropSurface?.showTabDrop(nil)
            tabDropSurface = nil
        case let .pane(surface, zone):
            if tabDropSurface !== surface { tabDropSurface?.showTabDrop(nil) }
            surface.showTabDrop(zone)
            tabDropSurface = surface
            tabDropLabel?.insertBefore = nil
            tabDropLabel = nil
        case nil:
            clearTabDropPreview()
        }
    }

    @discardableResult
    package func cancelTabDrag() -> Bool {
        guard tabDrag != nil else { return false }
        clearTabDropPreview()
        tabDrag = nil
        return true
    }

    private func clearTabDropPreview() {
        tabDropLabel?.insertBefore = nil
        tabDropLabel = nil
        tabDropSurface?.showTabDrop(nil)
        tabDropSurface = nil
    }

    package func dropDraggedTab(at point: CGPoint) {
        let payload = tabDrag
        let target = tabDropTarget(at: point)
        cancelTabDrag()
        guard let payload, let target else { return }
        switch target {
        case .titlebar(let label, let index, _):
            guard let groupId = label.payload?.groupId else { return }
            if groupId == payload.groupId {
                guard let from = groups[groupId]?.tabs.firstIndex(where: { $0.id == payload.tabId }) else { return }
                reorderTab(groupId: groupId, from: from, to: index > from ? index - 1 : index)
            } else {
                moveTab(groupId: payload.groupId, tabId: payload.tabId, toGroup: groupId, index: index)
            }
        case .pane(let surface, let zone):
            if let direction = zone.direction {
                moveTabToNewGroup(groupId: payload.groupId, tabId: payload.tabId,
                                 direction: direction, targetGroupId: surface.groupId)
            } else {
                moveTab(groupId: payload.groupId, tabId: payload.tabId, toGroup: surface.groupId, index: nil)
            }
        }
    }

    private func tabDropTarget(at point: CGPoint) -> TabDropTarget? {
        guard let payload = tabDrag,
              let tab = groups[payload.groupId]?.tabs.first(where: { $0.id == payload.tabId }) else { return nil }
        if let window = container.window {
            for label in titlebarTabs.allObjects where label.window === window {
                guard let before = label.insertionSide(at: point), let destination = label.payload,
                      let index = groups[destination.groupId]?.tabs.firstIndex(where: { $0.id == destination.tabId })
                else { continue }
                return .titlebar(label, index: before ? index : index + 1, before: before)
            }
        }
        for groupId in activePage.grid.leafIds {
            guard let surface = groups[groupId]?.surface, let zone = surface.tabDropZone(at: point) else { continue }
            // A pane's only tab can neither merge into nor split away from it.
            if groupId == payload.groupId, zone == .center || groups[groupId]?.tabs.count == 1 { return nil }
            if zone != .center, tab.filePage != nil { return nil }
            return .pane(surface, zone)
        }
        return nil
    }

    // MARK: - Groups and pages

    /// ⌘\ / ⌘⇧\: the new pane opens its own session for the active tab's target
    /// beside it and takes focus. A local shell continues in the directory the
    /// source last reported, else the one it started in; a remote pane reuses
    /// the source's request, so it connects without asking again.
    package func split(right: Bool) {
        guard let tab = activeTab, tab.filePage == nil, let copy = makeDuplicate(of: tab) else { return }
        let page = activePage
        let group = activeGroup
        let fresh = makeGroup()
        fresh.tabs = [copy]
        fresh.activeTabId = copy.id
        observe(copy)
        insertSplit(in: page, groupId: group.id, newGroup: fresh, horizontal: right, newFirst: false)
        page.activeGroupId = fresh.id
        refresh(fresh)
        // Start at the pane's final size rather than resizing the new shell at once.
        container.layoutSubtreeIfNeeded()
        focus(groupId: fresh.id)
        let directory = tab.isLocal ? tab.pane?.localDirectoryForSplit : nil
        startSession(for: copy, initialDirectory: directory)
    }

    package func focus(index: Int) {
        let ids = activePage.grid.leafIds
        guard ids.indices.contains(index) else { return }
        focus(groupId: ids[index])
    }

    package func focus(groupId: String) {
        guard let group = groups[groupId] else { return }
        activateGroup(groupId)
        guard let tab = group.activeTab else {
            group.surface.window?.makeFirstResponder(group.surface)
            return
        }
        if let files = tab.filePage {
            files.panel(files.activeSide).focus()
        } else if let pane = tab.pane, pane.connected {
            group.surface.window?.makeFirstResponder(pane.terminal)
        } else {
            group.surface.window?.makeFirstResponder(group.surface)
            tab.pane?.formFocusRequest += 1
        }
    }

    package func activateGroup(_ groupId: String) {
        guard let page = pages.first(where: { $0.grid.leafIds.contains(groupId) }) else { return }
        page.activeGroupId = groupId
        if page.id != activePageId { activatePage(page.id) }
    }

    package func activatePage(_ id: String) {
        guard let page = pages.first(where: { $0.id == id }) else { return }
        activePageId = id
        show(page)
    }

    package func activate(responder: NSResponder?) {
        guard let view = responder as? NSView else { return }
        var ancestor: NSView? = view
        while let next = ancestor {
            if let surface = next as? GroupSurface {
                activateGroup(surface.groupId)
                return
            }
            ancestor = next.superview
        }
    }

    package func closeAll() {
        for group in groups.values {
            for tab in group.tabs {
                tab.pane?.disconnect()
                tab.filePage?.disconnect()
            }
        }
    }

    // MARK: - Internals

    private func makeGroup() -> WorkspaceGroup {
        let group = WorkspaceGroup(id: String(nextGroupId))
        nextGroupId += 1
        group.surface.workspace = self
        groups[group.id] = group
        return group
    }

    private func makePage(grid: GridNode, activeGroupId: String, root: NSView) -> WorkspacePage {
        let page = WorkspacePage(id: String(nextPageId), grid: grid, activeGroupId: activeGroupId, root: root)
        nextPageId += 1
        pages.append(page)
        return page
    }

    private func observe(_ tab: WorkspaceTab) {
        guard let pane = tab.pane else { return }
        let id = tab.id
        pane.autoReconnect = settings.autoReconnect
        pane.onConnect = { [weak self] in self?.updateStatus(of: id, to: .connected) }
        pane.onDisconnect = { [weak self] in self?.updateStatus(of: id, to: .disconnected) }
        pane.onReconnect = { [weak self] in self?.reconnectTab(id: id) }
    }

    private func updateStatus(of tabId: String, to status: TabStatus) {
        guard let group = groups.values.first(where: { $0.tabs.contains { $0.id == tabId } }),
              let index = group.tabs.firstIndex(where: { $0.id == tabId }) else { return }
        group.tabs[index].status = status
        if status == .connected, let pane = group.tabs[index].pane {
            group.tabs[index].host = pane.host
            group.tabs[index].username = pane.username
            let tab = group.tabs[index]
            let profileId = tab.originalConnectionId ?? tab.request?.record?.id ?? tab.id
            let bookmarks = tab.originalConnectionId == nil
                ? connections.portForwardBookmarks.filter { $0.connectionProfileId == profileId && $0.autoStart }
                : []
            pane.preparePortForwards(connectionId: tab.id, profileId: profileId,
                                     name: group.displayName(of: tab), autoStart: bookmarks)
        }
        if portForwardDialog?.isOpen == false { closePortForwarding() }
        refresh(group)
        if status == .connected && activeTab?.id == tabId { focus(groupId: group.id) }
    }

    private func refresh(_ group: WorkspaceGroup) {
        group.surface.show(group.activeTab)
    }

    private func insertSplit(in page: WorkspacePage, groupId: String, newGroup: WorkspaceGroup,
                             horizontal: Bool, newFirst: Bool) {
        guard let current = surface(for: groupId, in: page) else { return }
        container.layoutSubtreeIfNeeded()
        let split = NSSplitView(frame: current.frame)
        split.isVertical = horizontal
        split.dividerStyle = .thin
        replace(current, with: split, in: page)
        let bounds = split.bounds
        let length = horizontal ? bounds.width : bounds.height
        let half = max(0, (length - split.dividerThickness) / 2)
        let firstEdge: CGRectEdge = horizontal ? .minXEdge : (split.isFlipped ? .minYEdge : .maxYEdge)
        let (firstFrame, remainder) = bounds.divided(atDistance: half, from: firstEdge)
        let (_, secondFrame) = remainder.divided(atDistance: split.dividerThickness, from: firstEdge)
        let fresh = newGroup.surface
        current.translatesAutoresizingMaskIntoConstraints = true
        current.autoresizingMask = []
        fresh.autoresizingMask = []
        current.frame = newFirst ? secondFrame : firstFrame
        fresh.frame = newFirst ? firstFrame : secondFrame
        if newFirst {
            split.addArrangedSubview(fresh)
            split.addArrangedSubview(current)
        } else {
            split.addArrangedSubview(current)
            split.addArrangedSubview(fresh)
        }
        split.adjustSubviews()
        let leaves: [GridNode] = newFirst ? [.leaf(newGroup.id), .leaf(groupId)] : [.leaf(groupId), .leaf(newGroup.id)]
        page.grid = page.grid.replacingLeaf(groupId, with: .branch(horizontal: horizontal, children: leaves))
    }

    private func removeGroupIfPossible(_ group: WorkspaceGroup) {
        guard groups.count > 1 else { return }
        guard let page = pages.first(where: { $0.grid.leafIds.contains(group.id) }) else { return }
        if page.grid.leafIds.count == 1 {
            pages.removeAll { $0.id == page.id }
            groups[group.id] = nil
            if activePageId == page.id, let next = pages.last { activatePage(next.id) }
            return
        }
        if let surface = surface(for: group.id, in: page),
           let split = surface.superview as? NSSplitView,
           let sibling = split.arrangedSubviews.first(where: { $0 !== surface }) {
            split.removeArrangedSubview(surface)
            surface.removeFromSuperview()
            sibling.isHidden = false
            replace(split, with: sibling, in: page)
        }
        page.grid = page.grid.removingLeaf(group.id) ?? page.grid
        groups[group.id] = nil
        if page.activeGroupId == group.id { page.activeGroupId = page.grid.leafIds.first ?? page.activeGroupId }
    }

    private func surface(for groupId: String, in page: WorkspacePage) -> NSView? {
        groups[groupId]?.surface
    }

    private func replace(_ view: NSView, with replacement: NSView, in page: WorkspacePage) {
        if let parent = view.superview as? NSSplitView,
           let index = parent.arrangedSubviews.firstIndex(of: view) {
            let frame = view.frame
            parent.removeArrangedSubview(view)
            view.removeFromSuperview()
            replacement.translatesAutoresizingMaskIntoConstraints = true
            replacement.frame = frame
            parent.insertArrangedSubview(replacement, at: index)
            parent.adjustSubviews()
        } else {
            let old = page.root
            page.root = replacement
            if shownRoot === old {
                NSLayoutConstraint.deactivate(rootConstraints)
                old.removeFromSuperview()
                shownRoot = nil
                show(page)
            }
        }
    }

    private func show(_ page: WorkspacePage) {
        guard shownRoot !== page.root else { return }
        NSLayoutConstraint.deactivate(rootConstraints)
        shownRoot?.removeFromSuperview()
        shownRoot = page.root
        page.root.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(page.root)
        rootConstraints = [
            page.root.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            page.root.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            page.root.topAnchor.constraint(equalTo: container.topAnchor),
            page.root.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ]
        NSLayoutConstraint.activate(rootConstraints)
        container.layoutSubtreeIfNeeded()
    }
}

@MainActor
package final class GroupSurface: NSView {
    package let groupId: String
    weak var workspace: Workspace?
    private var hosts: [String: NSView] = [:]
    private var current: NSView?
    private var pinnedConstraints: [NSLayoutConstraint] = []
    private let dropOverlay = TabDropOverlayView()

    init(groupId: String) {
        self.groupId = groupId
        super.init(frame: .zero)
        dropOverlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dropOverlay)
        NSLayoutConstraint.activate([
            dropOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            dropOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            dropOverlay.topAnchor.constraint(equalTo: topAnchor),
            dropOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    package override var acceptsFirstResponder: Bool { true }

    func show(_ tab: WorkspaceTab?) {
        let next: NSView
        if let tab {
            next = hosts[tab.id] ?? makeHost(tab)
        } else {
            next = makeEmptyView()
        }
        guard next !== current else { return }
        NSLayoutConstraint.deactivate(pinnedConstraints)
        current?.removeFromSuperview()
        current = next
        next.translatesAutoresizingMaskIntoConstraints = false
        addSubview(next, positioned: .below, relativeTo: dropOverlay)
        pinnedConstraints = [
            next.leadingAnchor.constraint(equalTo: leadingAnchor),
            next.trailingAnchor.constraint(equalTo: trailingAnchor),
            next.topAnchor.constraint(equalTo: topAnchor),
            next.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]
        NSLayoutConstraint.activate(pinnedConstraints)
    }

    func release(_ tabId: String) {
        hosts.removeValue(forKey: tabId)?.removeFromSuperview()
    }

    func transferHost(_ tabId: String, to destination: GroupSurface) {
        guard let host = hosts.removeValue(forKey: tabId) else { return }
        host.removeFromSuperview()
        destination.hosts[tabId] = host
    }

    // MARK: - Tab drops

    func tabDropZone(at windowPoint: CGPoint) -> TabDropZone? {
        let point = convert(windowPoint, from: nil)
        guard visibleRect.contains(point) else { return nil }
        return TabDropZone(point: point, in: bounds)
    }

    func showTabDrop(_ zone: TabDropZone?) {
        if zone != nil { dropOverlay.primary = colors.primary }
        dropOverlay.zone = zone
    }

    private var colors: ChromeColors {
        let dark = window?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return ChromeColors(palette: workspace?.appearance.palette ?? .system, dark: dark)
    }

    private func makeHost(_ tab: WorkspaceTab) -> NSView {
        let workspace = self.workspace
        if let files = tab.filePage, let workspace {
            let id = tab.id
            let record = tab.request?.record
            let edit: (() -> Void)? = record.map { record in
                { [weak workspace] in workspace?.editConnection(workspace?.connections.connection(id: record.id) ?? record) }
            }
            let host = NSHostingView(rootView: DualPanePage(
                model: files, appearance: workspace.appearance, transferQueue: workspace.transferQueue,
                transferSession: { [weak workspace] in workspace?.transferSession(for: $0) },
                reconnect: { [weak workspace] in workspace?.reconnectTab(id: id) }, editConnection: edit,
                onOpenRemoteFile: { [weak workspace] entry, browser, mode in
                    workspace?.openRemoteFile(entry, from: browser, mode: mode)
                }))
            hosts[tab.id] = host
            return host
        }
        guard let pane = tab.pane else { return NSView() }
        let host = PaneSurface(pane: pane,
                               appearance: workspace?.appearance ?? ChromeAppearance(),
                               settings: workspace?.settings ?? AppSettings(),
                               isLocal: tab.isLocal,
                               name: tab.name,
                               onRetry: { [weak workspace] in workspace?.reconnectTab(id: tab.id) },
                               onEdit: { [weak workspace] in
                                   guard let workspace else { return }
                                   if let record = workspace.connections.connection(id: tab.id)
                                       ?? tab.request?.record {
                                       workspace.editConnection(record)
                                   } else {
                                       workspace.newConnection()
                                   }
                               })
        hosts[tab.id] = host
        return host
    }

    private func makeEmptyView() -> NSView {
        guard let workspace else { return NSView() }
        let groupId = self.groupId
        return NSHostingView(rootView: WelcomeScreen(
            appearance: workspace.appearance,
            version: workspace.version,
            recentConnections: workspace.recentConnections,
            onNewConnection: { [weak workspace] in
                workspace?.activateGroup(groupId)
                workspace?.newConnection()
            },
            onNewLocalTerminal: { [weak workspace] in
                workspace?.activateGroup(groupId)
                workspace?.openLocalTerminal()
            },
            onOpenSettings: { [weak workspace] in workspace?.settingsOpen = true },
            onQuickConnect: { [weak workspace] id in
                guard let workspace, let record = workspace.connections.connection(id: id) else { return }
                workspace.activateGroup(groupId)
                workspace.connect(record)
            }))
    }
}

@MainActor
final class PaneSurface: NSView {
    let pane: Pane
    override var acceptsFirstResponder: Bool { true }

    init(pane: Pane, appearance: ChromeAppearance, settings: AppSettings, isLocal: Bool,
         name: String, onRetry: @escaping () -> Void, onEdit: @escaping () -> Void) {
        self.pane = pane
        super.init(frame: .zero)
        let hosting = NSHostingView(rootView: PaneContent(pane: pane, appearance: appearance,
                                                          settings: settings, isLocal: isLocal,
                                                          name: name, onRetry: onRetry, onEdit: onEdit))
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor
private extension Pane {
    /// `backgroundAlpha` is 0 when a background image sits under the
    /// terminal (its fill must be fully clear for the image to show), the
    /// opacity slider's fraction over the native material, or 1 normally.
    func applyAppearance(_ colors: ChromeColors, settings: AppSettings, backgroundAlpha: CGFloat) {
        let theme = colors.terminalTheme(override: settings.terminalThemeId)
        terminal.nativeBackgroundColor = theme.background.withAlphaComponent(backgroundAlpha)
        terminal.nativeForegroundColor = theme.foreground
        terminal.caretColor = theme.cursor
        terminal.installColors(theme.ansi.map { color in
            let rgb = color.usingColorSpace(.sRGB) ?? color
            return SwiftTerm.Color(red: UInt16(rgb.redComponent * 255) * 257,
                                   green: UInt16(rgb.greenComponent * 255) * 257,
                                   blue: UInt16(rgb.blueComponent * 255) * 257)
        })
        terminal.collapseBrightColorsToBase = false
        terminal.selectedTextBackgroundColor = theme.selection
        terminal.font = NSFont(name: settings.fontFamily ?? "Menlo", size: settings.fontSize)
            ?? NSFont.monospacedSystemFont(ofSize: settings.fontSize, weight: .regular)
        terminal.lineSpacing = CGFloat(settings.lineHeight)
        terminal.changeScrollback(settings.scrollback)
        terminal.setCursorStyle(CursorStyle(settings.cursorStyle, blink: settings.cursorBlink))
    }
}

private extension CursorStyle {
    init(_ style: String, blink: Bool) {
        switch style {
        case "underline": self = blink ? .blinkUnderline : .steadyUnderline
        case "bar": self = blink ? .blinkBar : .steadyBar
        default: self = blink ? .blinkBlock : .steadyBlock
        }
    }
}

@MainActor
struct ExistingView: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

@MainActor
private struct PaneContent: View {
    @Bindable var pane: Pane
    let appearance: ChromeAppearance
    let settings: AppSettings
    let isLocal: Bool
    let name: String
    let onRetry: () -> Void
    let onEdit: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// Everything that changes how the terminal is drawn, so a single
    /// `onChange` covers the palette, the settings dialog and the system appearance.
    private struct Snapshot: Equatable {
        let palette: ChromePalette
        let dark: Bool
        let reduceTransparency: Bool
        let increaseContrast: Bool
        let terminalThemeId: String
        let fontFamily: String?
        let fontSize: Double
        let lineHeight: Double
        let cursorStyle: String
        let cursorBlink: Bool
        let scrollback: Int
        let backgroundAlpha: CGFloat
    }

    private var transparent: Bool {
        settings.allowTransparency && !reduceTransparency && contrast != .increased
    }

    /// A background image clears the terminal fill completely, like the
    /// `#00000000` theme background `getTerminalOptions` uses for it.
    private var backgroundAlpha: CGFloat {
        settings.visibleBackgroundImage == nil ? containerBackgroundAlpha : 0
    }

    /// Behind the image, the container keeps the theme color (thinned by the
    /// opacity slider when transparency is on), matching
    /// `terminalContainerBackground` under the image div in the web app.
    private var containerBackgroundAlpha: CGFloat {
        transparent ? CGFloat(settings.opacity) / 100 : 1
    }

    private var snapshot: Snapshot {
        Snapshot(palette: appearance.palette, dark: scheme == .dark,
                 reduceTransparency: reduceTransparency, increaseContrast: contrast == .increased,
                 terminalThemeId: settings.terminalThemeId, fontFamily: settings.fontFamily,
                 fontSize: settings.fontSize, lineHeight: settings.lineHeight,
                 cursorStyle: settings.cursorStyle, cursorBlink: settings.cursorBlink,
                 scrollback: settings.scrollback, backgroundAlpha: backgroundAlpha)
    }

    private var showsProgress: Bool { !pane.connected && (pane.busy || pane.fingerprint != nil) }

    /// A session that ended on its own keeps its terminal; only a connection
    /// that never came up shows the failure view.
    private var showsFailure: Bool {
        !pane.connected && !pane.busy && pane.fingerprint == nil
            && pane.connectStage != "connected" && pane.status != "New SSH connection"
    }

    private var attempt: ConnectionAttempt {
        if pane.fingerprint != nil {
            return ConnectionAttempt(currentStage: pane.connectStage, status: .awaitingHostKey)
        }
        if pane.busy {
            return ConnectionAttempt(currentStage: pane.connectStage, status: .connecting)
        }
        return ConnectionAttempt(currentStage: nil, failedStage: pane.connectStage,
                                 status: .failed, message: pane.status)
    }

    var body: some View {
        let colors = ChromeColors(palette: appearance.palette, dark: scheme == .dark,
                                  reduceTransparency: reduceTransparency,
                                  increaseContrast: contrast == .increased)
        let showsTerminal = pane.connected || isLocal
        let backgroundImage = settings.visibleBackgroundImage
        ZStack {
            // Keep the same terminal instance through layout, theme and status updates.
            ExistingView(view: pane.terminal)
                .opacity(showsTerminal ? 1 : 0)
                .allowsHitTesting(showsTerminal)
                .accessibilityHidden(!showsTerminal)
            if pane.isFileDragOver {
                // `ring-1 ring-inset ring-primary/40` while an OS file drag hovers.
                Rectangle()
                    .strokeBorder(SwiftUI.Color(nsColor: colors.primary).opacity(0.4), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            if !isLocal {
                if showsFailure {
                    ConnectionFailureView(attempt: attempt, colors: colors,
                                          onRetry: onRetry, onEdit: onEdit)
                } else if showsProgress {
                    progress(colors)
                }
            }
            if pane.searchVisible {
                TerminalSearchBar(isVisible: $pane.searchVisible, colors: colors,
                                  onFind: { query, caseSensitive, regex, forward in
                                      if forward {
                                          pane.findNext(query: query, caseSensitive: caseSensitive, regex: regex)
                                      } else {
                                          pane.findPrevious(query: query, caseSensitive: caseSensitive, regex: regex)
                                      }
                                  },
                                  onClose: { pane.clearSearch() })
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if let backgroundImage {
                TerminalBackgroundImage(data: backgroundImage,
                                        opacityPercent: settings.backgroundImageOpacity,
                                        blur: settings.backgroundImageBlur,
                                        position: settings.backgroundImagePosition)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        // Without an image, transparency leaves the container clear so the
        // window material shows through the terminal's own thinned fill.
        .background(backgroundImage != nil || !transparent
                    ? SwiftUI.Color(nsColor: colors.terminalTheme(override: settings.terminalThemeId).background
                        .withAlphaComponent(containerBackgroundAlpha))
                    : SwiftUI.Color.clear)
        .onChange(of: snapshot, initial: true) { _, snapshot in
            pane.applyAppearance(colors, settings: settings, backgroundAlpha: snapshot.backgroundAlpha)
        }
    }

    private func progress(_ colors: ChromeColors) -> some View {
        ZStack {
            SwiftUI.Color(nsColor: colors.background)
            VStack(alignment: .leading, spacing: 12) {
                Text("Connecting to \(name)")
                    .font(.system(size: 13, weight: .medium))
                ConnectionProgressSegments(attempt: attempt, colors: colors)
            }
            .frame(maxWidth: 576, alignment: .leading)
            .padding(20)
            .background(SwiftUI.Color(nsColor: colors.background))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(SwiftUI.Color(nsColor: colors.border), lineWidth: 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
            .padding(24)
        }
    }
}
