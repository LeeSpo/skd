import AppKit
import SwiftUI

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
        detachCurrent()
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

    private func detachCurrent() {
        NSLayoutConstraint.deactivate(pinnedConstraints)
        pinnedConstraints.removeAll()
        current?.removeFromSuperview()
        current = nil
    }

    func release(_ tabId: String) {
        if let host = hosts.removeValue(forKey: tabId), host === current { detachCurrent() }
    }

    func transferHost(_ tabId: String, to destination: GroupSurface) {
        guard let host = hosts.removeValue(forKey: tabId) else { return }
        // The source may refresh after the destination has already installed this host.
        if host === current { detachCurrent() }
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
                               isActiveSplit: { [weak workspace, weak pane] in
                                   guard let workspace, let pane, !workspace.pages.isEmpty else { return false }
                                   return workspace.activePage.grid.leafIds.count > 1 && workspace.activePane === pane
                               },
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
                guard let workspace else { return }
                guard let record = workspace.connections.connection(id: id) else {
                    workspace.toasts.error("Connection Not Found",
                                           description: "The connection could not be found. It may have been deleted.")
                    return
                }
                workspace.activateGroup(groupId)
                workspace.connect(record)
            }))
    }
}
