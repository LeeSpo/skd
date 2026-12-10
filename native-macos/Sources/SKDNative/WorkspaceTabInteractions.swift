import AppKit
import SwiftUI

/// `ActiveDrag` in `src/lib/tab-drag-state.ts`.
package struct TabDragPayload {
    package let groupId: String
    package let tabId: String

    package init(groupId: String, tabId: String) {
        self.groupId = groupId
        self.tabId = tabId
    }
}

@MainActor
struct TabDragSource: NSViewRepresentable {
    let workspace: Workspace
    let payload: TabDragPayload
    let indicatorColor: NSColor
    let onClick: () -> Void

    func makeNSView(context: Context) -> TabDragSourceView { TabDragSourceView() }

    func updateNSView(_ view: TabDragSourceView, context: Context) {
        view.workspace = workspace
        view.payload = payload
        view.indicatorColor = indicatorColor
        view.onClick = onClick
        workspace.registerTitlebarTab(view)
    }
}

/// Keep tracking the mouse in window coordinates when it crosses between
/// separate SwiftUI hosting views and AppKit terminal panes.
@MainActor
final class TabDragSourceView: NSView {
    weak var workspace: Workspace?
    var payload: TabDragPayload?
    var onClick: (() -> Void)?
    var indicatorColor = NSColor.controlAccentColor
    var insertBefore: Bool? {
        didSet { if oldValue != insertBefore { needsDisplay = true } }
    }
    private var mouseDownPoint: NSPoint?
    private var isDragging = false

    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
            return nil
        }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = event.locationInWindow
        isDragging = false
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            mouseDownPoint = nil
            isDragging = false
        }
        if isDragging {
            workspace?.dropDraggedTab(at: event.locationInWindow)
        } else if mouseDownPoint != nil, bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClick?()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let workspace, let start = mouseDownPoint, let payload else { return }
        let point = event.locationInWindow
        if !isDragging {
            guard abs(point.x - start.x) + abs(point.y - start.y) >= 5 else { return }
            isDragging = true
            workspace.beginTabDrag(payload)
        }
        workspace.previewTabDrop(at: point)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, isDragging { workspace?.cancelTabDrag() }
        super.viewWillMove(toWindow: newWindow)
    }

    func insertionSide(at windowPoint: CGPoint) -> Bool? {
        let point = convert(windowPoint, from: nil)
        guard visibleRect.contains(point) else { return nil }
        return point.x < bounds.midX
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let insertBefore else { return }
        indicatorColor.setFill()
        let x = insertBefore ? bounds.minX : bounds.maxX - 2
        CGRect(x: x, y: bounds.midY - 9, width: 2, height: 18).fill()
    }
}

/// `DropZone` in `src/lib/tab-drag-state.ts`.
package enum TabDropZone: Equatable, Sendable {
    case up, down, left, right, center

    /// `getZoneFromPosition` in `src/components/terminal/drop-zone-overlay.tsx`:
    /// the vertical edges win over the horizontal ones, and the middle merges.
    package init(point: CGPoint, in rect: CGRect) {
        let x = rect.width > 0 ? (point.x - rect.minX) / rect.width : 0.5
        let y = rect.height > 0 ? (rect.maxY - point.y) / rect.height : 0.5
        if y < 0.25 { self = .up }
        else if y > 0.75 { self = .down }
        else if x < 0.25 { self = .left }
        else if x > 0.75 { self = .right }
        else { self = .center }
    }

    package var direction: SplitDirection? {
        switch self {
        case .up: .up
        case .down: .down
        case .left: .left
        case .right: .right
        case .center: nil
        }
    }

    /// The half pane the drop would create, the way `DropZoneOverlay` previews it.
    package func highlight(in rect: CGRect) -> CGRect {
        switch self {
        case .up: CGRect(x: rect.minX, y: rect.midY, width: rect.width, height: rect.height / 2)
        case .down: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height / 2)
        case .left: CGRect(x: rect.minX, y: rect.minY, width: rect.width / 2, height: rect.height)
        case .right: CGRect(x: rect.midX, y: rect.minY, width: rect.width / 2, height: rect.height)
        case .center: rect
        }
    }
}

@MainActor
struct TabContextMenu: View {
    let workspace: Workspace
    let groupId: String
    let tab: WorkspaceTab
    let tabs: [WorkspaceTab]

    var body: some View {
        Button { workspace.reconnectTab(id: tab.id) } label: { menuLabel("Reconnect", .refresh) }
        Divider()
        Button { workspace.duplicateTab(id: tab.id) } label: { menuLabel("Duplicate Tab", .copy) }
        Divider()
        Button { workspace.closeTab(groupId: groupId, tabId: tab.id) } label: { menuLabel("Close Tab", .close) }
        if let pivot = tabs.firstIndex(where: { $0.id == tab.id }) {
            if tabs.count > 1 {
                Button { workspace.closeOtherTabs(groupId: groupId, tabId: tab.id) } label: {
                    menuLabel("Close Other Tabs", .closeOthers)
                }
            }
            if pivot < tabs.count - 1 {
                Button { closeTabs(toLeft: false) } label: { menuLabel("Close Tabs to Right", .arrowRight) }
            }
            if pivot > 0 {
                Button { closeTabs(toLeft: true) } label: { menuLabel("Close Tabs to Left", .arrowLeft) }
            }
        }
        // Moving a pane's only tab out would leave a blank pane behind.
        if tab.filePage == nil, tabs.count > 1 {
            Divider()
            Menu {
                moveButton("Right", .arrowRight, direction: .right)
                moveButton("Left", .arrowLeft, direction: .left)
                moveButton("Down", .arrowDown, direction: .down)
                moveButton("Up", .arrowUp, direction: .up)
            } label: {
                menuLabel("Move Tab to New Group", .moveRight)
            }
        }
    }

    private func closeTabs(toLeft: Bool) {
        guard let pivot = workspace.groups[groupId]?.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        workspace.closeTabs(groupId: groupId, keeping: { toLeft ? $0 >= pivot : $0 <= pivot })
    }

    private func moveButton(_ title: String, _ icon: ChromeIcon, direction: SplitDirection) -> some View {
        Button {
            workspace.activateGroup(groupId)
            workspace.moveTabToNewGroup(groupId: groupId, tabId: tab.id, direction: direction)
        } label: {
            menuLabel(title, icon)
        }
    }

    private func menuLabel(_ title: String, _ icon: ChromeIcon) -> some View {
        HStack(spacing: 8) {
            if let image = icon.menuImage(size: 16) {
                Image(nsImage: image).renderingMode(.template)
            }
            Text(title)
        }
    }
}

/// `DropZoneOverlay` in `src/components/terminal/drop-zone-overlay.tsx`: the
/// preview of the pane the drop would create, drawn over the pane's content.
@MainActor
final class TabDropOverlayView: NSView {
    var zone: TabDropZone? {
        didSet {
            isHidden = zone == nil
            needsDisplay = true
        }
    }

    var primary = NSColor.controlAccentColor {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isHidden = true
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let zone else { return }
        let rect = zone.highlight(in: bounds)
        primary.withAlphaComponent(0.18).setFill()
        rect.fill()
        primary.withAlphaComponent(0.5).setStroke()
        NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }
}
