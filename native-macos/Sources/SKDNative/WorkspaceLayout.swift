import AppKit
import Observation

/// One visible pane of a page, mirroring `PaneSession`.
@MainActor
package struct PaneSession {
    package let groupId: String
    package let tab: WorkspaceTab
    package let tabs: [WorkspaceTab]
}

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

    /// Number tabs for the same connection within their group.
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

extension Workspace {
    /// ⌘\ / ⌘⇧\: the new pane opens its own session for the active tab's target
    /// beside it and takes focus. A local shell continues in the directory the
    /// source last reported, else the one it started in; a remote pane reuses
    /// the source's request, so it connects without asking again.
    package func split(right: Bool) {
        guard let tab = activeTab, tab.filePage == nil, let copy = makeDuplicate(of: tab) else {
            toasts.error("Cannot Split Pane")
            return
        }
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
        } else if let pane = tab.pane, pane.connected, pane.terminal.window != nil {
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

    func insertSplit(in page: WorkspacePage, groupId: String, newGroup: WorkspaceGroup,
                     horizontal: Bool, newFirst: Bool) {
        guard let current = groups[groupId]?.surface else { return }
        container.layoutSubtreeIfNeeded()
        let split = WorkspaceSplitView(frame: current.frame)
        split.workspace = self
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

    func collapseSplit(containing groupId: String, in page: WorkspacePage) {
        if let surface = groups[groupId]?.surface,
           let split = surface.superview as? NSSplitView,
           let sibling = split.arrangedSubviews.first(where: { $0 !== surface }) {
            split.removeArrangedSubview(surface)
            surface.removeFromSuperview()
            sibling.isHidden = false
            replace(split, with: sibling, in: page)
        }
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
            replacePageRoot(in: page, with: replacement)
        }
    }
}

/// Keeps split-divider drags on SwiftTerm's live-resize path so horizontal and
/// vertical splits coalesce reflows off the main thread.
@MainActor
private final class WorkspaceSplitView: NSSplitView {
    weak var workspace: Workspace?

    override func mouseDown(with event: NSEvent) {
        workspace?.beginInteractiveResize()
        defer { workspace?.endInteractiveResize() }
        super.mouseDown(with: event)
    }
}
