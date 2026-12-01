import type {
  GridNode,
  SplitDirection,
  TerminalGroup,
  TerminalGroupAction,
  TerminalGroupState,
  TerminalTab,
  WorkspacePage,
} from './terminal-group-types';

// ── Grid tree helpers ──

/** Find the path (array of child indices) to a leaf with the given groupId */
export function findLeafPath(node: GridNode, groupId: string): number[] | null {
  if (node.type === 'leaf') {
    return node.groupId === groupId ? [] : null;
  }
  for (let i = 0; i < node.children.length; i++) {
    const sub = findLeafPath(node.children[i], groupId);
    if (sub !== null) return [i, ...sub];
  }
  return null;
}

/** Replace a leaf node identified by groupId with a new branch containing old + new leaf */
export function insertSplit(
  node: GridNode,
  groupId: string,
  newGroupId: string,
  direction: SplitDirection,
): GridNode {
  if (node.type === 'leaf') {
    if (node.groupId !== groupId) return node;
    const branchDir: 'horizontal' | 'vertical' =
      direction === 'left' || direction === 'right' ? 'horizontal' : 'vertical';
    const oldLeaf: GridNode = { type: 'leaf', groupId };
    const newLeaf: GridNode = { type: 'leaf', groupId: newGroupId };
    const children =
      direction === 'right' || direction === 'down'
        ? [oldLeaf, newLeaf]
        : [newLeaf, oldLeaf];
    return { type: 'branch', direction: branchDir, children, sizes: [50, 50] };
  }
  return {
    ...node,
    children: node.children.map((c) => insertSplit(c, groupId, newGroupId, direction)),
  };
}

/** Remove a leaf with the given groupId from the tree. Returns null if the leaf was the root. */
export function removeLeaf(node: GridNode, groupId: string): GridNode | null {
  if (node.type === 'leaf') {
    return node.groupId === groupId ? null : node;
  }
  const newChildren: GridNode[] = [];
  const newSizes: number[] = [];
  for (let i = 0; i < node.children.length; i++) {
    const result = removeLeaf(node.children[i], groupId);
    if (result !== null) {
      newChildren.push(result);
      newSizes.push(node.sizes[i]);
    }
  }
  if (newChildren.length === 0) return null;
  if (newChildren.length === node.children.length) {
    // Nothing was removed at this level — but a deeper child may have changed
    const anyChanged = newChildren.some((c, i) => c !== node.children[i]);
    if (!anyChanged) return node;
  }
  return { ...node, children: newChildren, sizes: normalizeSizes(newSizes) };
}

/** Collapse single-child branch nodes */
export function simplifyTree(node: GridNode): GridNode {
  if (node.type === 'leaf') return node;
  const simplified = node.children.map(simplifyTree);
  if (simplified.length === 1) return simplified[0];
  return { ...node, children: simplified };
}

/** Navigate the tree by path and update sizes at that branch node */
export function updateSizes(node: GridNode, path: number[], sizes: number[]): GridNode {
  if (path.length === 0) {
    if (node.type === 'branch') {
      return { ...node, sizes };
    }
    return node;
  }
  if (node.type === 'leaf') return node;
  const [idx, ...rest] = path;
  if (idx < 0 || idx >= node.children.length) return node;
  const newChildren = [...node.children];
  newChildren[idx] = updateSizes(newChildren[idx], rest, sizes);
  return { ...node, children: newChildren };
}

/** Normalize sizes so they sum to 100 */
function normalizeSizes(sizes: number[]): number[] {
  const sum = sizes.reduce((a, b) => a + b, 0);
  if (sum === 0) return sizes.map(() => 100 / sizes.length);
  return sizes.map((s) => (s / sum) * 100);
}

/** Collect all leaf groupIds from the tree */
function collectLeafIds(node: GridNode): string[] {
  if (node.type === 'leaf') return [node.groupId];
  return node.children.flatMap(collectLeafIds);
}

function gridContains(node: GridNode, groupId: string): boolean {
  return node.type === 'leaf'
    ? node.groupId === groupId
    : node.children.some((child) => gridContains(child, groupId));
}

export function getActivePage(state: TerminalGroupState): WorkspacePage {
  const page = state.pages.find(({ id }) => id === state.activePageId);
  if (!page) throw new Error('Active workspace page is missing');
  return page;
}

function replacePage(pages: WorkspacePage[], updated: WorkspacePage): WorkspacePage[] {
  return pages.map((page) => page.id === updated.id ? updated : page);
}

// ── Default state ──

export function createDefaultState(): TerminalGroupState {
  const groupId = '1';
  const pageId = '1';
  const gridLayout: GridNode = { type: 'leaf', groupId };
  return {
    groups: {
      [groupId]: { id: groupId, tabs: [], activeTabId: null },
    },
    nextGroupId: 2,
    tabToGroupMap: {},
    pages: [{ id: pageId, gridLayout, activeGroupId: groupId }],
    activePageId: pageId,
    nextPageId: 2,
  };
}

// ── Adjacent tab activation helper ──

/** After removing a tab at `removedIndex`, pick the next active tab (prefer right, fallback left) */
function pickAdjacentTab(tabs: TerminalTab[], removedIndex: number): string | null {
  if (tabs.length === 0) return null;
  // prefer right (same index, which is now the next element), fallback left
  if (removedIndex < tabs.length) return tabs[removedIndex].id;
  return tabs[tabs.length - 1].id;
}

// ── Remove empty group helper ──

function maybeRemoveEmptyGroup(state: TerminalGroupState, groupId: string): TerminalGroupState {
  const group = state.groups[groupId];
  if (!group || group.tabs.length > 0) return state;
  // Don't remove the last group
  if (Object.keys(state.groups).length <= 1) return state;
  return removeGroupFromState(state, groupId);
}

function dropGroupRecords(state: TerminalGroupState, groupId: string): Pick<TerminalGroupState, 'groups' | 'tabToGroupMap'> {
  const group = state.groups[groupId];
  const groups = { ...state.groups };
  delete groups[groupId];
  const tabToGroupMap = { ...state.tabToGroupMap };
  if (group) {
    for (const tab of group.tabs) delete tabToGroupMap[tab.id];
  }
  return { groups, tabToGroupMap };
}

function removeGroupFromState(state: TerminalGroupState, groupId: string): TerminalGroupState {
  const pageIndex = state.pages.findIndex((page) => gridContains(page.gridLayout, groupId));
  if (pageIndex < 0) return state;

  const page = state.pages[pageIndex];
  const records = dropGroupRecords(state, groupId);
  const remainingGrid = removeLeaf(page.gridLayout, groupId);
  if (remainingGrid) {
    const gridLayout = simplifyTree(remainingGrid);
    const activeGroupId = page.activeGroupId === groupId ? collectLeafIds(gridLayout)[0] : page.activeGroupId;
    return {
      ...state,
      ...records,
      pages: replacePage(state.pages, { ...page, gridLayout, activeGroupId }),
    };
  }

  // A leaf page disappears with its only group. The caller keeps the last group.
  const pages = state.pages.filter((candidate) => candidate.id !== page.id);
  const activePageId = page.id === state.activePageId
    ? pages[Math.min(pageIndex, pages.length - 1)].id
    : state.activePageId;
  return { ...state, ...records, pages, activePageId };
}

function appendTab(state: TerminalGroupState, groupId: string, tab: TerminalTab): TerminalGroupState {
  const group = state.groups[groupId];
  if (!group) return state;
  return {
    ...state,
    groups: {
      ...state.groups,
      [groupId]: { ...group, tabs: [...group.tabs, tab], activeTabId: tab.id },
    },
    tabToGroupMap: { ...state.tabToGroupMap, [tab.id]: groupId },
  };
}

function openTabOnNewPage(state: TerminalGroupState, tab: TerminalTab): TerminalGroupState {
  const newGroupId = String(state.nextGroupId);
  const newPageId = String(state.nextPageId);
  const newGroup: TerminalGroup = { id: newGroupId, tabs: [tab], activeTabId: tab.id };
  const gridLayout: GridNode = { type: 'leaf', groupId: newGroupId };
  return {
    ...state,
    groups: { ...state.groups, [newGroupId]: newGroup },
    nextGroupId: state.nextGroupId + 1,
    nextPageId: state.nextPageId + 1,
    activePageId: newPageId,
    pages: [...state.pages, { id: newPageId, gridLayout, activeGroupId: newGroupId }],
    tabToGroupMap: { ...state.tabToGroupMap, [tab.id]: newGroupId },
  };
}

// ── Main reducer ──

export function terminalGroupReducer(
  state: TerminalGroupState,
  action: TerminalGroupAction,
): TerminalGroupState {
  switch (action.type) {
    case 'SPLIT_GROUP': {
      const { groupId, direction, newTab } = action;
      if (!state.groups[groupId]) return state;
      const page = getActivePage(state);
      if (!gridContains(page.gridLayout, groupId)) return state;

      const newGroupId = String(state.nextGroupId);
      const newGroup: TerminalGroup = {
        id: newGroupId,
        tabs: newTab ? [newTab] : [],
        activeTabId: newTab?.id ?? null,
      };

      return {
        ...state,
        groups: { ...state.groups, [newGroupId]: newGroup },
        pages: replacePage(state.pages, {
          ...page,
          gridLayout: insertSplit(page.gridLayout, groupId, newGroupId, direction),
          activeGroupId: newGroupId,
        }),
        nextGroupId: state.nextGroupId + 1,
        tabToGroupMap: newTab ? { ...state.tabToGroupMap, [newTab.id]: newGroupId } : state.tabToGroupMap,
      };
    }

    case 'REMOVE_GROUP': {
      const { groupId } = action;
      if (!state.groups[groupId]) return state;
      if (Object.keys(state.groups).length <= 1) {
        // Preserve last group — clear its tabs and clean up map
        const group = state.groups[groupId];
        const newTabToGroupMap = { ...state.tabToGroupMap };
        for (const tab of group.tabs) {
          delete newTabToGroupMap[tab.id];
        }
        return {
          ...state,
          groups: {
            [groupId]: { ...group, tabs: [], activeTabId: null },
          },
          tabToGroupMap: newTabToGroupMap,
        };
      }
      return removeGroupFromState(state, groupId);
    }

    case 'ACTIVATE_GROUP': {
      const { groupId } = action;
      if (!state.groups[groupId]) return state;
      const page = state.pages.find((candidate) => gridContains(candidate.gridLayout, groupId));
      if (!page) return state;
      const pages = page.activeGroupId === groupId
        ? state.pages
        : replacePage(state.pages, { ...page, activeGroupId: groupId });
      if (pages === state.pages && page.id === state.activePageId) return state;
      return { ...state, pages, activePageId: page.id };
    }

    case 'ACTIVATE_PAGE': {
      const { pageId } = action;
      if (pageId === state.activePageId || !state.pages.some((page) => page.id === pageId)) return state;
      return { ...state, activePageId: pageId };
    }

    case 'REORDER_PAGE': {
      const fromIndex = state.pages.findIndex((page) => page.id === action.pageId);
      const targetIndex = state.pages.findIndex((page) => page.id === action.targetPageId);
      if (fromIndex < 0 || targetIndex < 0 || fromIndex === targetIndex) return state;
      const insertionIndex = targetIndex + (action.placement === 'after' ? 1 : 0);
      const toIndex = insertionIndex - (fromIndex < insertionIndex ? 1 : 0);
      if (fromIndex === toIndex) return state;

      // Only the page order changes. Keep the grid, groups and session objects
      // intact so a split page moves as a unit without reconnecting its PTYs.
      const pages = [...state.pages];
      const [page] = pages.splice(fromIndex, 1);
      pages.splice(toIndex, 0, page);
      return { ...state, pages };
    }

    case 'ADD_TAB': {
      const focused = state.groups[getActivePage(state).activeGroupId];
      if (!focused) return state;
      // An empty focused pane is the place a session belongs: startup, or the
      // blank half of a split. A pane that already has a session opens a page.
      if (focused.tabs.length === 0) return appendTab(state, focused.id, action.tab);
      return openTabOnNewPage(state, action.tab);
    }

    case 'REMOVE_TAB': {
      const { groupId, tabId } = action;
      const group = state.groups[groupId];
      if (!group) return state;
      const tabIndex = group.tabs.findIndex((t) => t.id === tabId);
      if (tabIndex === -1) return state;

      const newTabs = group.tabs.filter((t) => t.id !== tabId);
      let newActiveTabId = group.activeTabId;
      if (group.activeTabId === tabId) {
        newActiveTabId = pickAdjacentTab(newTabs, tabIndex);
      }

      const newTabToGroupMap = { ...state.tabToGroupMap };
      delete newTabToGroupMap[tabId];

      const newState = {
        ...state,
        groups: {
          ...state.groups,
          [groupId]: { ...group, tabs: newTabs, activeTabId: newActiveTabId },
        },
        tabToGroupMap: newTabToGroupMap,
      };
      return maybeRemoveEmptyGroup(newState, groupId);
    }

    case 'ACTIVATE_TAB': {
      const group = state.groups[action.groupId];
      if (!group) return state;
      if (!group.tabs.some((t) => t.id === action.tabId)) return state;
      return {
        ...state,
        groups: {
          ...state.groups,
          [action.groupId]: { ...group, activeTabId: action.tabId },
        },
      };
    }

    case 'MOVE_TAB': {
      const { sourceGroupId, targetGroupId, tabId, targetIndex } = action;
      const sourceGroup = state.groups[sourceGroupId];
      const targetGroup = state.groups[targetGroupId];
      if (!sourceGroup || !targetGroup) return state;

      const tab = sourceGroup.tabs.find((t) => t.id === tabId);
      if (!tab) return state;

      // Remove from source
      const newSourceTabs = sourceGroup.tabs.filter((t) => t.id !== tabId);
      const removedIndex = sourceGroup.tabs.findIndex((t) => t.id === tabId);
      let newSourceActiveTabId = sourceGroup.activeTabId;
      if (sourceGroup.activeTabId === tabId) {
        newSourceActiveTabId = pickAdjacentTab(newSourceTabs, removedIndex);
      }

      // Add to target
      let newTargetTabs: TerminalTab[];
      if (sourceGroupId === targetGroupId) {
        // Same group — this is effectively a reorder
        newTargetTabs = [...newSourceTabs];
        const idx = targetIndex !== undefined ? Math.min(targetIndex, newTargetTabs.length) : newTargetTabs.length;
        newTargetTabs.splice(idx, 0, tab);
        return {
          ...state,
          groups: {
            ...state.groups,
            [sourceGroupId]: {
              ...sourceGroup,
              tabs: newTargetTabs,
              activeTabId: tab.id,
            },
          },
        };
      }

      // Different groups - update map
      newTargetTabs = [...targetGroup.tabs];
      const idx = targetIndex !== undefined ? Math.min(targetIndex, newTargetTabs.length) : newTargetTabs.length;
      newTargetTabs.splice(idx, 0, tab);

      let newState: TerminalGroupState = {
        ...state,
        groups: {
          ...state.groups,
          [sourceGroupId]: {
            ...sourceGroup,
            tabs: newSourceTabs,
            activeTabId: newSourceActiveTabId,
          },
          [targetGroupId]: {
            ...targetGroup,
            tabs: newTargetTabs,
            activeTabId: tab.id,
          },
        },
        tabToGroupMap: { ...state.tabToGroupMap, [tabId]: targetGroupId },
      };

      newState = maybeRemoveEmptyGroup(newState, sourceGroupId);
      return newState;
    }

    case 'REORDER_TAB': {
      const { groupId, fromIndex, toIndex } = action;
      const group = state.groups[groupId];
      if (!group) return state;
      if (fromIndex < 0 || fromIndex >= group.tabs.length) return state;
      if (toIndex < 0 || toIndex >= group.tabs.length) return state;
      if (fromIndex === toIndex) return state;

      const newTabs = [...group.tabs];
      const [moved] = newTabs.splice(fromIndex, 1);
      newTabs.splice(toIndex, 0, moved);

      return {
        ...state,
        groups: {
          ...state.groups,
          [groupId]: { ...group, tabs: newTabs },
        },
      };
    }

    case 'CLOSE_OTHER_TABS': {
      const { groupId, tabId } = action;
      const group = state.groups[groupId];
      if (!group) return state;
      const tab = group.tabs.find((t) => t.id === tabId);
      if (!tab) return state;
      const newTabToGroupMap = { ...state.tabToGroupMap };
      for (const t of group.tabs) {
        if (t.id !== tabId) delete newTabToGroupMap[t.id];
      }
      return {
        ...state,
        groups: {
          ...state.groups,
          [groupId]: { ...group, tabs: [tab], activeTabId: tab.id },
        },
        tabToGroupMap: newTabToGroupMap,
      };
    }

    case 'CLOSE_TABS_TO_RIGHT': {
      const { groupId, tabId } = action;
      const group = state.groups[groupId];
      if (!group) return state;
      const idx = group.tabs.findIndex((t) => t.id === tabId);
      if (idx === -1) return state;
      const newTabs = group.tabs.slice(0, idx + 1);
      const removedTabs = group.tabs.slice(idx + 1);
      const newTabToGroupMap = { ...state.tabToGroupMap };
      for (const t of removedTabs) delete newTabToGroupMap[t.id];
      const newActiveTabId =
        group.activeTabId && newTabs.some((t) => t.id === group.activeTabId)
          ? group.activeTabId
          : newTabs[newTabs.length - 1]?.id ?? null;
      return {
        ...state,
        groups: {
          ...state.groups,
          [groupId]: { ...group, tabs: newTabs, activeTabId: newActiveTabId },
        },
        tabToGroupMap: newTabToGroupMap,
      };
    }

    case 'CLOSE_TABS_TO_LEFT': {
      const { groupId, tabId } = action;
      const group = state.groups[groupId];
      if (!group) return state;
      const idx = group.tabs.findIndex((t) => t.id === tabId);
      if (idx === -1) return state;
      const newTabs = group.tabs.slice(idx);
      const removedTabs = group.tabs.slice(0, idx);
      const newTabToGroupMap = { ...state.tabToGroupMap };
      for (const t of removedTabs) delete newTabToGroupMap[t.id];
      const newActiveTabId =
        group.activeTabId && newTabs.some((t) => t.id === group.activeTabId)
          ? group.activeTabId
          : newTabs[0]?.id ?? null;
      return {
        ...state,
        groups: {
          ...state.groups,
          [groupId]: { ...group, tabs: newTabs, activeTabId: newActiveTabId },
        },
        tabToGroupMap: newTabToGroupMap,
      };
    }

    case 'MOVE_TAB_TO_NEW_GROUP': {
      const { groupId, tabId, direction, targetGroupId } = action;
      const sourceGroupId = groupId;
      const splitAt = targetGroupId ?? groupId;

      const sourceGroup = state.groups[sourceGroupId];
      if (!sourceGroup) return state;
      if (!state.groups[splitAt]) return state;
      const page = getActivePage(state);
      if (!gridContains(page.gridLayout, splitAt)) return state;

      const tab = sourceGroup.tabs.find((t) => t.id === tabId);
      if (!tab) return state;

      // Remove tab from source group
      const newSourceTabs = sourceGroup.tabs.filter((t) => t.id !== tabId);
      const removedIndex = sourceGroup.tabs.findIndex((t) => t.id === tabId);
      let newSourceActiveTabId = sourceGroup.activeTabId;
      if (sourceGroup.activeTabId === tabId) {
        newSourceActiveTabId = pickAdjacentTab(newSourceTabs, removedIndex);
      }

      const newGroupId = String(state.nextGroupId);
      const newGroup: TerminalGroup = {
        id: newGroupId,
        tabs: [tab],
        activeTabId: tab.id,
      };

      // Split relative to target (may differ from source when dragging across panes).
      let newState: TerminalGroupState = {
        ...state,
        groups: {
          ...state.groups,
          [sourceGroupId]: {
            ...sourceGroup,
            tabs: newSourceTabs,
            activeTabId: newSourceActiveTabId,
          },
          [newGroupId]: newGroup,
        },
        pages: replacePage(state.pages, {
          ...page,
          gridLayout: insertSplit(page.gridLayout, splitAt, newGroupId, direction),
          activeGroupId: newGroupId,
        }),
        nextGroupId: state.nextGroupId + 1,
        tabToGroupMap: { ...state.tabToGroupMap, [tabId]: newGroupId },
      };

      // Splitting a pane's only tab must leave the source pane available for
      // another session. Only a move to a different pane should collapse it.
      if (splitAt !== sourceGroupId) {
        newState = maybeRemoveEmptyGroup(newState, sourceGroupId);
      }
      return newState;
    }

    case 'UPDATE_TAB_STATUS': {
      const { tabId, status } = action;
      const groupId = state.tabToGroupMap[tabId];
      if (!groupId) return state;

      const group = state.groups[groupId];
      if (!group) return state;

      const tabIndex = group.tabs.findIndex((t) => t.id === tabId);
      if (tabIndex === -1) return state;

      const newTabs = [...group.tabs];
      newTabs[tabIndex] = { ...newTabs[tabIndex], connectionStatus: status };

      return {
        ...state,
        groups: {
          ...state.groups,
          [groupId]: { ...group, tabs: newTabs },
        },
      };
    }

    case 'RECONNECT_TAB': {
      const { tabId } = action;
      const groupId = state.tabToGroupMap[tabId];
      if (!groupId) return state;

      const group = state.groups[groupId];
      if (!group) return state;

      const tabIndex = group.tabs.findIndex((t) => t.id === tabId);
      if (tabIndex === -1) return state;

      const newTabs = [...group.tabs];
      newTabs[tabIndex] = {
        ...newTabs[tabIndex],
        reconnectCount: (newTabs[tabIndex].reconnectCount ?? 0) + 1,
        connectionStatus: 'connecting',
      };

      return {
        ...state,
        groups: {
          ...state.groups,
          [groupId]: { ...group, tabs: newTabs },
        },
      };
    }

    case 'UPDATE_GRID_SIZES': {
      const page = getActivePage(state);
      const gridLayout = updateSizes(page.gridLayout, action.path, action.sizes);
      if (gridLayout === page.gridLayout) return state;
      return { ...state, pages: replacePage(state.pages, { ...page, gridLayout }) };
    }

    case 'RESET_LAYOUT':
      return createDefaultState();

    case 'RESTORE_LAYOUT':
      return action.state;

    default:
      return state;
  }
}
