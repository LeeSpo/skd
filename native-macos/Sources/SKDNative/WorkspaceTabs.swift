extension Workspace {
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
        guard let tab = activeTab else {
            toasts.error("Cannot Duplicate Tab")
            return
        }
        duplicateTab(id: tab.id)
    }

    package func duplicateTab(id: String) {
        guard let tab = groups.values.flatMap(\.tabs).first(where: { $0.id == id }),
              let group = groups.values.first(where: { $0.tabs.contains { $0.id == id } }),
              let copy = makeDuplicate(of: tab) else {
            toasts.error("Cannot Duplicate Tab")
            return
        }
        group.tabs.append(copy)
        group.activeTabId = copy.id
        observe(copy)
        refresh(group)
        startSession(for: copy)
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
        tab.pane?.terminal.closeRenderer()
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

    func refresh(_ group: WorkspaceGroup) {
        group.surface.show(group.activeTab)
    }
}
