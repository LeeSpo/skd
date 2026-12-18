import AppKit
import Observation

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
    package let toasts = ToastCenter.shared
    package let updates: UpdateMonitor
    let editorWindows = RemoteEditorWindows()
    package var sidebarVisible = true
    package var zenMode = false
    package let settingsWindow = SettingsWindowController()
    package func openSettings() { settingsWindow.show(in: self) }
    package var rightPanelTab: RightPanelTab = .monitor
    /// `bottomPanelTab` in `src/App.tsx`, which lives for the session only.
    package var bottomPanelTab: BottomPanelTab = .fileBrowser
    package let composeDrafts = ComposeDraftStore()
    package var connectionDialog: PendingConnection?
    @ObservationIgnored let tabDragState = WorkspaceTabDragState()
    package private(set) var portForwardDialog: PortForwardSession?
    package let version = "2.0.0-rc.1"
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
    @ObservationIgnored private(set) weak var previousPage: WorkspacePage?
    private var nextGroupId = 1
    private var nextPageId = 1
    @ObservationIgnored private var rootConstraints: [NSLayoutConstraint] = []
    @ObservationIgnored private var shownRoot: NSView?
    @ObservationIgnored private var isConfirmingBusyClose = false
    @ObservationIgnored private var interactiveResizeDepth = 0
    @ObservationIgnored var onRequestAnimatedBottomPanelToggle: (() -> Void)?
    private let confirmBusyClose: (BusySessionCloseAction, Int) -> Bool

    /// One presentation of the connection dialog: a new connection, or an edit
    /// of a saved record.
    package struct PendingConnection: Identifiable {
        package let id = UUID()
        package let editing: ConnectionRecord?
    }

    package init(connections: ConnectionStore? = nil, settings: AppSettings? = nil,
                 updates: UpdateMonitor = UpdateMonitor(),
                 confirmBusyClose: ((BusySessionCloseAction, Int) -> Bool)? = nil) {
        let settings = settings ?? AppSettings()
        self.connections = connections ?? ConnectionStore()
        self.settings = settings
        self.updates = updates
        self.confirmBusyClose = confirmBusyClose ?? { $0.confirm(count: $1) }
        appearance.theme = settings.theme
        appearance.palette = settings.palette
        toasts.attach(settings: settings)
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
    package var showsBottomPanel: Bool { activePane != nil && !zenMode && bottomPanelVisible }
    package var showsPanelShortcuts: Bool { activePane != nil && !zenMode && !bottomPanelVisible }

    func toggleBottomPanel() {
        guard activePane != nil else { return }
        let open = !showsBottomPanel
        zenMode = false
        bottomPanelVisible = open
    }

    package func requestBottomPanelToggle() {
        if let onRequestAnimatedBottomPanelToggle {
            onRequestAnimatedBottomPanelToggle()
        } else {
            toggleBottomPanel()
        }
    }

    /// Coalesces terminal reflow and PTY resize notifications while dragging a panel or split divider.
    func beginInteractiveResize() {
        interactiveResizeDepth += 1
        guard interactiveResizeDepth == 1 else { return }
        setTerminalsInteractiveResizing(true)
    }

    func endInteractiveResize() {
        guard interactiveResizeDepth > 0 else { return }
        interactiveResizeDepth -= 1
        guard interactiveResizeDepth == 0 else { return }
        setTerminalsInteractiveResizing(false)
    }

    private func setTerminalsInteractiveResizing(_ active: Bool) {
        for group in groups.values {
            for tab in group.tabs {
                tab.pane?.terminal.setInteractiveResizing(active)
            }
        }
    }

    package var showsRightPanel: Bool { activePane != nil && rightPanelVisible }
    package var activeMonitorSSH: NativeSshSession? {
        guard showsRightPanel, let pane = activePane, pane.connected else { return nil }
        return pane.sshSession
    }
    package var hasAnyTabs: Bool { groups.values.contains { !$0.tabs.isEmpty } }
    package var activeConnectionId: String? { activeTab?.originalConnectionId ?? activeTab?.request?.record?.id }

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

    // MARK: - Panels and windows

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

    // MARK: - Busy session confirmation

    func confirmClosingBusySessions(_ action: BusySessionCloseAction) -> Bool {
        confirmClosingBusySessions(action, among: groups.values.lazy.flatMap(\.tabs))
    }

    func confirmClosingBusySessions(_ action: BusySessionCloseAction,
                                    among tabs: some Sequence<WorkspaceTab>) -> Bool {
        guard !isConfirmingBusyClose else { return false }
        let count = tabs.count { $0.status == .connected && $0.pane?.isCommandRunning == true }
        guard count > 0 else { return true }
        isConfirmingBusyClose = true
        defer { isConfirmingBusyClose = false }
        return confirmBusyClose(action, count)
    }

    // MARK: - Pages and groups

    package func activatePage(_ id: String) {
        guard let page = pages.first(where: { $0.id == id }) else { return }
        if id != activePageId { previousPage = pages.first { $0.id == activePageId } }
        activePageId = id
        show(page)
    }

    func makeGroup() -> WorkspaceGroup {
        let group = WorkspaceGroup(id: String(nextGroupId))
        nextGroupId += 1
        group.surface.workspace = self
        groups[group.id] = group
        return group
    }

    func makePage(grid: GridNode, activeGroupId: String, root: NSView) -> WorkspacePage {
        let page = WorkspacePage(id: String(nextPageId), grid: grid, activeGroupId: activeGroupId, root: root)
        nextPageId += 1
        pages.append(page)
        return page
    }

    func removeGroupIfPossible(_ group: WorkspaceGroup) {
        guard groups.count > 1 else { return }
        guard let page = pages.first(where: { $0.grid.leafIds.contains(group.id) }) else { return }
        if page.grid.leafIds.count == 1 {
            pages.removeAll { $0.id == page.id }
            groups[group.id] = nil
            if activePageId == page.id, let next = pages.last { activatePage(next.id) }
            return
        }
        collapseSplit(containing: group.id, in: page)
        page.grid = page.grid.removingLeaf(group.id) ?? page.grid
        groups[group.id] = nil
        if page.activeGroupId == group.id { page.activeGroupId = page.grid.leafIds.first ?? page.activeGroupId }
    }

    func replacePageRoot(in page: WorkspacePage, with replacement: NSView) {
        let old = page.root
        page.root = replacement
        if shownRoot === old {
            NSLayoutConstraint.deactivate(rootConstraints)
            old.removeFromSuperview()
            shownRoot = nil
            show(page)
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
