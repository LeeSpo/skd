import { describe, it, expect } from 'vitest';
import {
  terminalGroupReducer,
  createDefaultState,
  getActivePage,
  findLeafPath,
  insertSplit,
  removeLeaf,
  simplifyTree,
  updateSizes,
} from '../lib/terminal-group-reducer';
import type {
  TerminalGroupState,
  TerminalTab,
  GridNode,
} from '../lib/terminal-group-types';

// ── Helpers ──

function collectLeafIds(node: GridNode): string[] {
  if (node.type === 'leaf') return [node.groupId];
  return node.children.flatMap(collectLeafIds);
}

function makeTab(id: string, name?: string): TerminalTab {
  return {
    id,
    name: name ?? id,
    connectionStatus: 'connected',
    reconnectCount: 0,
  };
}

function stateWithTabs(groupId: string, tabs: TerminalTab[], activeTabId?: string): TerminalGroupState {
  const tabToGroupMap: Record<string, string> = {};
  for (const tab of tabs) {
    tabToGroupMap[tab.id] = groupId;
  }
  const gridLayout: GridNode = { type: 'leaf', groupId };
  return {
    groups: {
      [groupId]: {
        id: groupId,
        tabs,
        activeTabId: activeTabId ?? tabs[0]?.id ?? null,
      },
    },
    nextGroupId: 2,
    tabToGroupMap,
    pages: [{ id: '1', gridLayout, activeGroupId: groupId }],
    activePageId: '1',
    nextPageId: 2,
  };
}

// ── Grid tree helpers ──

describe('findLeafPath', () => {
  it('returns [] for a matching leaf', () => {
    expect(findLeafPath({ type: 'leaf', groupId: '1' }, '1')).toEqual([]);
  });

  it('returns null for non-matching leaf', () => {
    expect(findLeafPath({ type: 'leaf', groupId: '1' }, '2')).toBeNull();
  });

  it('finds nested leaf', () => {
    const tree: GridNode = {
      type: 'branch',
      direction: 'horizontal',
      children: [
        { type: 'leaf', groupId: '1' },
        { type: 'leaf', groupId: '2' },
      ],
      sizes: [50, 50],
    };
    expect(findLeafPath(tree, '2')).toEqual([1]);
  });
});

describe('insertSplit', () => {
  it('replaces leaf with branch (right)', () => {
    const tree: GridNode = { type: 'leaf', groupId: '1' };
    const result = insertSplit(tree, '1', '2', 'right');
    expect(result).toEqual({
      type: 'branch',
      direction: 'horizontal',
      children: [
        { type: 'leaf', groupId: '1' },
        { type: 'leaf', groupId: '2' },
      ],
      sizes: [50, 50],
    });
  });

  it('places new group before for left direction', () => {
    const result = insertSplit({ type: 'leaf', groupId: '1' }, '1', '2', 'left');
    expect(result.type).toBe('branch');
    if (result.type === 'branch') {
      expect(result.children[0]).toEqual({ type: 'leaf', groupId: '2' });
      expect(result.children[1]).toEqual({ type: 'leaf', groupId: '1' });
    }
  });

  it('uses vertical direction for up/down', () => {
    const result = insertSplit({ type: 'leaf', groupId: '1' }, '1', '2', 'down');
    if (result.type === 'branch') {
      expect(result.direction).toBe('vertical');
    }
  });
});

describe('removeLeaf', () => {
  it('returns null when removing the only leaf', () => {
    expect(removeLeaf({ type: 'leaf', groupId: '1' }, '1')).toBeNull();
  });

  it('removes leaf from branch', () => {
    const tree: GridNode = {
      type: 'branch',
      direction: 'horizontal',
      children: [
        { type: 'leaf', groupId: '1' },
        { type: 'leaf', groupId: '2' },
      ],
      sizes: [50, 50],
    };
    const result = removeLeaf(tree, '1');
    expect(result).not.toBeNull();
    if (result && result.type === 'branch') {
      expect(result.children).toHaveLength(1);
    }
  });
});

describe('simplifyTree', () => {
  it('collapses single-child branch', () => {
    const tree: GridNode = {
      type: 'branch',
      direction: 'horizontal',
      children: [{ type: 'leaf', groupId: '1' }],
      sizes: [100],
    };
    expect(simplifyTree(tree)).toEqual({ type: 'leaf', groupId: '1' });
  });

  it('leaves multi-child branch unchanged', () => {
    const tree: GridNode = {
      type: 'branch',
      direction: 'horizontal',
      children: [
        { type: 'leaf', groupId: '1' },
        { type: 'leaf', groupId: '2' },
      ],
      sizes: [50, 50],
    };
    const result = simplifyTree(tree);
    expect(result.type).toBe('branch');
  });
});

describe('updateSizes', () => {
  it('updates sizes at root branch', () => {
    const tree: GridNode = {
      type: 'branch',
      direction: 'horizontal',
      children: [
        { type: 'leaf', groupId: '1' },
        { type: 'leaf', groupId: '2' },
      ],
      sizes: [50, 50],
    };
    const result = updateSizes(tree, [], [30, 70]);
    if (result.type === 'branch') {
      expect(result.sizes).toEqual([30, 70]);
    }
  });
});

// ── Reducer: createDefaultState ──

describe('createDefaultState', () => {
  it('creates a single empty group', () => {
    const state = createDefaultState();
    expect(Object.keys(state.groups)).toHaveLength(1);
    expect(state.groups['1'].tabs).toHaveLength(0);
    expect(getActivePage(state).gridLayout).toEqual({ type: 'leaf', groupId: '1' });
    expect(getActivePage(state).activeGroupId).toBe('1');
  });
});

// ── Reducer: SPLIT_GROUP ──

describe('SPLIT_GROUP', () => {
  it('adds a new group and updates grid', () => {
    const state = createDefaultState();
    const next = terminalGroupReducer(state, {
      type: 'SPLIT_GROUP',
      groupId: '1',
      direction: 'right',
    });
    expect(Object.keys(next.groups)).toHaveLength(2);
    expect(next.groups['2']).toBeDefined();
    expect(getActivePage(next).activeGroupId).toBe('2');
    expect(getActivePage(next).gridLayout.type).toBe('branch');
  });

  it('ignores split on non-existent group', () => {
    const state = createDefaultState();
    const next = terminalGroupReducer(state, {
      type: 'SPLIT_GROUP',
      groupId: 'nope',
      direction: 'right',
    });
    expect(next).toBe(state);
  });

  it('places new group with tab', () => {
    const state = createDefaultState();
    const tab = makeTab('t1');
    const next = terminalGroupReducer(state, {
      type: 'SPLIT_GROUP',
      groupId: '1',
      direction: 'down',
      newTab: tab,
    });
    expect(next.groups['2'].tabs).toHaveLength(1);
    expect(next.groups['2'].activeTabId).toBe('t1');
  });
});

// ── Reducer: REMOVE_GROUP ──

describe('REMOVE_GROUP', () => {
  it('preserves last group (clears tabs)', () => {
    const state = stateWithTabs('1', [makeTab('t1')]);
    const next = terminalGroupReducer(state, { type: 'REMOVE_GROUP', groupId: '1' });
    expect(Object.keys(next.groups)).toHaveLength(1);
    expect(next.groups['1'].tabs).toHaveLength(0);
  });

  it('removes non-last group', () => {
    let state = createDefaultState();
    state = terminalGroupReducer(state, { type: 'SPLIT_GROUP', groupId: '1', direction: 'right' });
    expect(Object.keys(state.groups)).toHaveLength(2);
    const next = terminalGroupReducer(state, { type: 'REMOVE_GROUP', groupId: '1' });
    expect(Object.keys(next.groups)).toHaveLength(1);
    expect(next.groups['2']).toBeDefined();
  });
});

// ── Reducer: ADD_TAB ──

describe('ADD_TAB', () => {
  it('adds tab and activates it', () => {
    const state = createDefaultState();
    const tab = makeTab('t1');
    const next = terminalGroupReducer(state, { type: 'ADD_TAB', groupId: '1', tab });
    expect(next.groups['1'].tabs).toHaveLength(1);
    expect(next.groups['1'].activeTabId).toBe('t1');
    expect(next.pages).toHaveLength(1);
  });

  it('fills the empty half of a split instead of opening another page', () => {
    let state = terminalGroupReducer(createDefaultState(), {
      type: 'ADD_TAB',
      groupId: '1',
      tab: makeTab('host'),
    });
    state = terminalGroupReducer(state, { type: 'SPLIT_GROUP', groupId: '1', direction: 'right' });
    const splitPageId = state.activePageId;
    state = terminalGroupReducer(state, {
      type: 'ADD_TAB',
      groupId: getActivePage(state).activeGroupId,
      tab: makeTab('peer'),
    });
    expect(state.pages).toHaveLength(1);
    expect(state.activePageId).toBe(splitPageId);
    expect(getActivePage(state).gridLayout.type).toBe('branch');
    expect(state.groups['2'].tabs.map((tab) => tab.id)).toEqual(['peer']);
  });

  it('opens a full-screen page when the focused pane already has a session', () => {
    let state = terminalGroupReducer(createDefaultState(), {
      type: 'ADD_TAB',
      groupId: '1',
      tab: makeTab('host'),
    });
    state = terminalGroupReducer(state, { type: 'SPLIT_GROUP', groupId: '1', direction: 'right' });
    state = terminalGroupReducer(state, {
      type: 'ADD_TAB',
      groupId: getActivePage(state).activeGroupId,
      tab: makeTab('peer'),
    });
    const splitPageId = state.activePageId;
    const splitGrid = getActivePage(state).gridLayout;
    state = terminalGroupReducer(state, {
      type: 'ADD_TAB',
      groupId: getActivePage(state).activeGroupId,
      tab: makeTab('local'),
    });

    expect(state.pages).toHaveLength(2);
    expect(state.activePageId).not.toBe(splitPageId);
    expect(getActivePage(state).gridLayout).toEqual({ type: 'leaf', groupId: getActivePage(state).activeGroupId });
    expect(state.groups[getActivePage(state).activeGroupId].tabs.map((tab) => tab.id)).toEqual(['local']);
    const splitPage = state.pages.find((page) => page.id === splitPageId);
    expect(splitPage?.gridLayout).toEqual(splitGrid);

    const onSplit = terminalGroupReducer(state, { type: 'ACTIVATE_PAGE', pageId: splitPageId });
    expect(getActivePage(onSplit).gridLayout).toEqual(splitGrid);
    expect(collectLeafIds(getActivePage(onSplit).gridLayout)).toEqual(['1', '2']);

    const onLocal = terminalGroupReducer(onSplit, { type: 'ACTIVATE_PAGE', pageId: state.activePageId });
    expect(getActivePage(onLocal).gridLayout.type).toBe('leaf');
    expect(collectLeafIds(getActivePage(onLocal).gridLayout)).toEqual([getActivePage(state).activeGroupId]);
  });

  it('does not change another page when the current page is split', () => {
    let state = terminalGroupReducer(createDefaultState(), {
      type: 'ADD_TAB',
      groupId: '1',
      tab: makeTab('host'),
    });
    state = terminalGroupReducer(state, {
      type: 'ADD_TAB',
      groupId: '1',
      tab: makeTab('local'),
    });
    const localPageId = state.activePageId;
    const localGrid = getActivePage(state).gridLayout;
    const firstPageId = state.pages.find((page) => page.id !== localPageId)?.id;
    expect(firstPageId).toBeTruthy();
    state = terminalGroupReducer(state, { type: 'ACTIVATE_PAGE', pageId: firstPageId! });
    state = terminalGroupReducer(state, { type: 'SPLIT_GROUP', groupId: getActivePage(state).activeGroupId, direction: 'right' });

    const localPage = state.pages.find((page) => page.id === localPageId);
    expect(localPage?.gridLayout).toEqual(localGrid);
    expect(getActivePage(state).gridLayout.type).toBe('branch');
    expect(state.activePageId).toBe(firstPageId);
  });
});

// ── Reducer: REORDER_PAGE ──

describe('REORDER_PAGE', () => {
  function threePages() {
    let state = createDefaultState();
    for (const id of ['a', 'b', 'c']) {
      state = terminalGroupReducer(state, { type: 'ADD_TAB', groupId: getActivePage(state).activeGroupId, tab: makeTab(id) });
    }
    return state;
  }

  it.each([
    ['1', '3', 'after', ['2', '3', '1']],
    ['1', '3', 'before', ['2', '1', '3']],
    ['3', '1', 'before', ['3', '1', '2']],
    ['3', '1', 'after', ['1', '3', '2']],
  ] as const)('moves page %s %s (%s) without changing the active session', (pageId, targetPageId, placement, expected) => {
    const state = threePages();
    const next = terminalGroupReducer(state, { type: 'REORDER_PAGE', pageId, targetPageId, placement });
    expect(next.pages.map((page) => page.id)).toEqual(expected);
    expect(state.pages.map((page) => page.id)).toEqual(['1', '2', '3']);
    expect(next.activePageId).toBe(state.activePageId);
    expect(getActivePage(next).activeGroupId).toBe(getActivePage(state).activeGroupId);
    expect(getActivePage(next).gridLayout).toBe(getActivePage(state).gridLayout);
    expect(next.groups).toBe(state.groups);
    expect(next.tabToGroupMap).toBe(state.tabToGroupMap);
    expect(next.nextPageId).toBe(state.nextPageId);
    expect(next.nextGroupId).toBe(state.nextGroupId);
    for (const page of next.pages) {
      expect(page).toBe(state.pages.find((entry) => entry.id === page.id));
    }
  });

  it.each([
    ['missing', '1', 'before'],
    ['1', 'missing', 'after'],
    ['2', '2', 'before'],
    ['1', '2', 'before'],
    ['2', '1', 'after'],
  ] as const)('ignores missing, self and already adjacent drops: %s, %s, %s', (pageId, targetPageId, placement) => {
    const state = threePages();
    expect(terminalGroupReducer(state, { type: 'REORDER_PAGE', pageId, targetPageId, placement })).toBe(state);
  });

  it.each([true, false])('moves a nested split as a unit (active: %s)', (active) => {
    let state = threePages();
    state = terminalGroupReducer(state, { type: 'SPLIT_GROUP', groupId: '3', direction: 'right', newTab: makeTab('d') });
    state = terminalGroupReducer(state, { type: 'SPLIT_GROUP', groupId: '4', direction: 'down', newTab: makeTab('e') });
    state = terminalGroupReducer(state, { type: 'UPDATE_GRID_SIZES', path: [], sizes: [35, 65] });
    state = terminalGroupReducer(state, { type: 'UPDATE_GRID_SIZES', path: [1], sizes: [60, 40] });
    const splitPage = state.pages.find((page) => page.id === '3')!;
    if (!active) state = terminalGroupReducer(state, { type: 'ACTIVATE_PAGE', pageId: '1' });

    const next = terminalGroupReducer(state, { type: 'REORDER_PAGE', pageId: '3', targetPageId: '1', placement: 'before' });
    expect(next.pages.map((page) => page.id)).toEqual(['3', '1', '2']);
    expect(next.pages[0]).toBe(splitPage);
    expect(next.activePageId).toBe(state.activePageId);
    expect(getActivePage(next).activeGroupId).toBe(getActivePage(state).activeGroupId);
    expect(getActivePage(next).gridLayout).toBe(getActivePage(state).gridLayout);
    expect(next.groups).toBe(state.groups);
    expect(next.tabToGroupMap).toBe(state.tabToGroupMap);

    const restored = terminalGroupReducer(next, { type: 'ACTIVATE_PAGE', pageId: '3' });
    expect(getActivePage(restored).gridLayout).toBe(splitPage.gridLayout);
    expect(getActivePage(restored).activeGroupId).toBe(splitPage.activeGroupId);
    expect(collectLeafIds(getActivePage(restored).gridLayout)).toEqual(['3', '4', '5']);
    expect(Object.values(restored.groups).flatMap((group) => group.tabs)).toEqual(Object.values(state.groups).flatMap((group) => group.tabs));
  });
});

// ── Reducer: REMOVE_TAB ──

describe('REMOVE_TAB', () => {
  it('activates right neighbor after removing active tab', () => {
    const state = stateWithTabs('1', [makeTab('a'), makeTab('b'), makeTab('c')], 'b');
    const next = terminalGroupReducer(state, { type: 'REMOVE_TAB', groupId: '1', tabId: 'b' });
    expect(next.groups['1'].activeTabId).toBe('c');
  });

  it('activates left neighbor when no right neighbor', () => {
    const state = stateWithTabs('1', [makeTab('a'), makeTab('b')], 'b');
    const next = terminalGroupReducer(state, { type: 'REMOVE_TAB', groupId: '1', tabId: 'b' });
    expect(next.groups['1'].activeTabId).toBe('a');
  });

  it('drops a page when its last session closes and focuses the neighbor', () => {
    let state = terminalGroupReducer(createDefaultState(), {
      type: 'ADD_TAB',
      groupId: '1',
      tab: makeTab('host'),
    });
    state = terminalGroupReducer(state, { type: 'ADD_TAB', groupId: '1', tab: makeTab('local') });
    const localGroupId = getActivePage(state).activeGroupId;
    const hostPageId = state.pages.find((page) => page.id !== state.activePageId)!.id;
    state = terminalGroupReducer(state, { type: 'REMOVE_TAB', groupId: localGroupId, tabId: 'local' });
    expect(state.pages.map((page) => page.id)).toEqual([hostPageId]);
    expect(state.activePageId).toBe(hostPageId);
    expect(getActivePage(state).gridLayout).toEqual({ type: 'leaf', groupId: '1' });
    expect(state.groups[localGroupId]).toBeUndefined();
  });

  it('keeps the page when one side of its split closes', () => {
    let state = terminalGroupReducer(createDefaultState(), {
      type: 'ADD_TAB',
      groupId: '1',
      tab: makeTab('host'),
    });
    state = terminalGroupReducer(state, { type: 'SPLIT_GROUP', groupId: '1', direction: 'right' });
    state = terminalGroupReducer(state, {
      type: 'ADD_TAB',
      groupId: getActivePage(state).activeGroupId,
      tab: makeTab('peer'),
    });
    state = terminalGroupReducer(state, { type: 'REMOVE_TAB', groupId: '2', tabId: 'peer' });
    expect(state.pages).toHaveLength(1);
    expect(getActivePage(state).gridLayout).toEqual({ type: 'leaf', groupId: '1' });
    expect(state.groups['1'].tabs.map((tab) => tab.id)).toEqual(['host']);
  });

  it('updates focus within a background split without changing the active page', () => {
    let state = terminalGroupReducer(createDefaultState(), { type: 'ADD_TAB', groupId: '1', tab: makeTab('host') });
    state = terminalGroupReducer(state, { type: 'SPLIT_GROUP', groupId: '1', direction: 'right', newTab: makeTab('peer') });
    const splitPageId = state.activePageId;
    state = terminalGroupReducer(state, { type: 'ADD_TAB', groupId: '2', tab: makeTab('other') });
    const activePage = getActivePage(state);

    const next = terminalGroupReducer(state, { type: 'REMOVE_TAB', groupId: '2', tabId: 'peer' });
    expect(getActivePage(next)).toBe(activePage);
    const reopened = terminalGroupReducer(next, { type: 'ACTIVATE_PAGE', pageId: splitPageId });
    expect(getActivePage(reopened)).toEqual({
      id: splitPageId,
      gridLayout: { type: 'leaf', groupId: '1' },
      activeGroupId: '1',
    });
  });

  it('auto-removes empty non-last group', () => {
    let state = createDefaultState();
    state = terminalGroupReducer(state, { type: 'ADD_TAB', groupId: '1', tab: makeTab('t1') });
    state = terminalGroupReducer(state, { type: 'SPLIT_GROUP', groupId: '1', direction: 'right' });
    // Group 1 has t1, group 2 is empty. Add a tab to group 2 then remove it.
    state = terminalGroupReducer(state, { type: 'ADD_TAB', groupId: '2', tab: makeTab('t2') });
    state = terminalGroupReducer(state, { type: 'REMOVE_TAB', groupId: '2', tabId: 't2' });
    expect(Object.keys(state.groups)).toHaveLength(1);
    expect(state.groups['1']).toBeDefined();
  });
});

// ── Reducer: ACTIVATE_TAB ──

describe('ACTIVATE_TAB', () => {
  it('sets activeTabId', () => {
    const state = stateWithTabs('1', [makeTab('a'), makeTab('b')], 'a');
    const next = terminalGroupReducer(state, { type: 'ACTIVATE_TAB', groupId: '1', tabId: 'b' });
    expect(next.groups['1'].activeTabId).toBe('b');
  });
});

// ── Reducer: ACTIVATE_GROUP ──

describe('ACTIVATE_GROUP', () => {
  it('sets activeGroupId', () => {
    let state = createDefaultState();
    state = terminalGroupReducer(state, { type: 'SPLIT_GROUP', groupId: '1', direction: 'right' });
    const next = terminalGroupReducer(state, { type: 'ACTIVATE_GROUP', groupId: '1' });
    expect(getActivePage(next).activeGroupId).toBe('1');
  });

  it('switches to the pane’s page and remembers its focus across page switches', () => {
    let state = terminalGroupReducer(createDefaultState(), { type: 'ADD_TAB', groupId: '1', tab: makeTab('host') });
    state = terminalGroupReducer(state, { type: 'SPLIT_GROUP', groupId: '1', direction: 'right', newTab: makeTab('peer') });
    const splitPageId = state.activePageId;
    state = terminalGroupReducer(state, { type: 'ADD_TAB', groupId: '2', tab: makeTab('other') });
    const otherPageId = state.activePageId;

    const focused = terminalGroupReducer(state, { type: 'ACTIVATE_GROUP', groupId: '1' });
    expect(getActivePage(focused)).toMatchObject({ id: splitPageId, activeGroupId: '1' });
    const switched = terminalGroupReducer(focused, { type: 'ACTIVATE_PAGE', pageId: otherPageId });
    const returned = terminalGroupReducer(switched, { type: 'ACTIVATE_PAGE', pageId: splitPageId });
    expect(getActivePage(returned)).toBe(getActivePage(focused));
  });
});

// ── Reducer: MOVE_TAB ──

describe('MOVE_TAB', () => {
  it('moves tab between groups', () => {
    let state = stateWithTabs('1', [makeTab('t1'), makeTab('t2')], 't1');
    state = {
      ...state,
      groups: {
        ...state.groups,
        '2': { id: '2', tabs: [makeTab('t3')], activeTabId: 't3' },
      },
      pages: [{
        ...getActivePage(state),
        gridLayout: insertSplit(getActivePage(state).gridLayout, '1', '2', 'right'),
      }],
      nextGroupId: 3,
    };
    const next = terminalGroupReducer(state, {
      type: 'MOVE_TAB',
      sourceGroupId: '1',
      targetGroupId: '2',
      tabId: 't1',
      targetIndex: 0,
    });
    expect(next.groups['1'].tabs.map((t) => t.id)).toEqual(['t2']);
    expect(next.groups['2'].tabs.map((t) => t.id)).toEqual(['t1', 't3']);
    expect(next.groups['2'].activeTabId).toBe('t1');
  });

  it('auto-removes source group when it becomes empty', () => {
    let state = stateWithTabs('1', [makeTab('t1')], 't1');
    state = {
      ...state,
      groups: {
        ...state.groups,
        '2': { id: '2', tabs: [makeTab('t2')], activeTabId: 't2' },
      },
      pages: [{
        ...getActivePage(state),
        gridLayout: insertSplit(getActivePage(state).gridLayout, '1', '2', 'right'),
      }],
      nextGroupId: 3,
    };
    const next = terminalGroupReducer(state, {
      type: 'MOVE_TAB',
      sourceGroupId: '1',
      targetGroupId: '2',
      tabId: 't1',
    });
    expect(Object.keys(next.groups)).toHaveLength(1);
    expect(next.groups['2'].tabs.map((t) => t.id)).toEqual(['t2', 't1']);
  });
});

// ── Reducer: REORDER_TAB ──

describe('REORDER_TAB', () => {
  it('reorders tabs within a group', () => {
    const state = stateWithTabs('1', [makeTab('a'), makeTab('b'), makeTab('c')]);
    const next = terminalGroupReducer(state, {
      type: 'REORDER_TAB',
      groupId: '1',
      fromIndex: 0,
      toIndex: 2,
    });
    expect(next.groups['1'].tabs.map((t) => t.id)).toEqual(['b', 'c', 'a']);
  });
});

// ── Reducer: CLOSE_OTHER_TABS ──

describe('CLOSE_OTHER_TABS', () => {
  it('keeps only the specified tab', () => {
    const state = stateWithTabs('1', [makeTab('a'), makeTab('b'), makeTab('c')]);
    const next = terminalGroupReducer(state, { type: 'CLOSE_OTHER_TABS', groupId: '1', tabId: 'b' });
    expect(next.groups['1'].tabs.map((t) => t.id)).toEqual(['b']);
    expect(next.groups['1'].activeTabId).toBe('b');
  });
});

// ── Reducer: CLOSE_TABS_TO_RIGHT ──

describe('CLOSE_TABS_TO_RIGHT', () => {
  it('keeps tabs up to and including the specified tab', () => {
    const state = stateWithTabs('1', [makeTab('a'), makeTab('b'), makeTab('c')]);
    const next = terminalGroupReducer(state, { type: 'CLOSE_TABS_TO_RIGHT', groupId: '1', tabId: 'b' });
    expect(next.groups['1'].tabs.map((t) => t.id)).toEqual(['a', 'b']);
  });
});

// ── Reducer: CLOSE_TABS_TO_LEFT ──

describe('CLOSE_TABS_TO_LEFT', () => {
  it('keeps tabs from the specified tab to the end', () => {
    const state = stateWithTabs('1', [makeTab('a'), makeTab('b'), makeTab('c')]);
    const next = terminalGroupReducer(state, { type: 'CLOSE_TABS_TO_LEFT', groupId: '1', tabId: 'b' });
    expect(next.groups['1'].tabs.map((t) => t.id)).toEqual(['b', 'c']);
  });
});

// ── Reducer: MOVE_TAB_TO_NEW_GROUP ──

describe('MOVE_TAB_TO_NEW_GROUP', () => {
  it('creates new group with the moved tab', () => {
    const state = stateWithTabs('1', [makeTab('a'), makeTab('b')]);
    const next = terminalGroupReducer(state, {
      type: 'MOVE_TAB_TO_NEW_GROUP',
      groupId: '1',
      tabId: 'a',
      direction: 'right',
    });
    expect(Object.keys(next.groups)).toHaveLength(2);
    expect(next.groups['2'].tabs.map((t) => t.id)).toEqual(['a']);
    expect(next.groups['1'].tabs.map((t) => t.id)).toEqual(['b']);
    expect(getActivePage(next).activeGroupId).toBe('2');
  });

  it.each(['left', 'right', 'up', 'down'] as const)('keeps the source pane when splitting its only tab %s', (direction) => {
    const state = stateWithTabs('1', [makeTab('a')]);
    const next = terminalGroupReducer(state, {
      type: 'MOVE_TAB_TO_NEW_GROUP',
      groupId: '1',
      tabId: 'a',
      direction,
    });

    expect(next.groups['1'].tabs).toEqual([]);
    expect(next.groups['1'].activeTabId).toBeNull();
    expect(next.groups['2'].tabs).toEqual(state.groups['1'].tabs);
    expect(collectLeafIds(getActivePage(next).gridLayout).sort()).toEqual(['1', '2']);
    expect(next.tabToGroupMap.a).toBe('2');

    const focused = terminalGroupReducer(next, { type: 'ACTIVATE_GROUP', groupId: '1' });
    const filled = terminalGroupReducer(focused, { type: 'ADD_TAB', groupId: '1', tab: makeTab('b') });
    expect(filled.pages).toHaveLength(1);
    expect(collectLeafIds(getActivePage(filled).gridLayout).sort()).toEqual(['1', '2']);
    expect(filled.groups['1'].activeTabId).toBe('b');
  });

  it('auto-removes source group when moving its only tab to a different pane', () => {
    let state = stateWithTabs('1', [makeTab('a')]);
    // Add a second group so source isn't the last
    state = terminalGroupReducer(state, { type: 'SPLIT_GROUP', groupId: '1', direction: 'right' });
    state = terminalGroupReducer(state, { type: 'ADD_TAB', groupId: '2', tab: makeTab('b') });
    // Split group 2 with the only tab from group 1.
    const next = terminalGroupReducer(state, {
      type: 'MOVE_TAB_TO_NEW_GROUP',
      groupId: '1',
      tabId: 'a',
      direction: 'down',
      targetGroupId: '2',
    });
    expect(next.groups['1']).toBeUndefined();
  });

  it('splits relative to targetGroupId when dragging across panes', () => {
    // Group 1: tab a,b | Group 2: tab c  (horizontal split)
    let state = stateWithTabs('1', [makeTab('a'), makeTab('b')]);
    state = terminalGroupReducer(state, { type: 'SPLIT_GROUP', groupId: '1', direction: 'right' });
    state = terminalGroupReducer(state, { type: 'ADD_TAB', groupId: '2', tab: makeTab('c') });

    // Drag tab a from group 1 onto group 2's right edge
    const next = terminalGroupReducer(state, {
      type: 'MOVE_TAB_TO_NEW_GROUP',
      groupId: '1',
      tabId: 'a',
      direction: 'right',
      targetGroupId: '2',
    });

    expect(next.groups['1'].tabs.map((t) => t.id)).toEqual(['b']);
    expect(next.groups['2'].tabs.map((t) => t.id)).toEqual(['c']);
    // New group holds the moved tab
    const newGroupId = getActivePage(next).activeGroupId;
    expect(next.groups[newGroupId].tabs.map((t) => t.id)).toEqual(['a']);
    expect(next.tabToGroupMap['a']).toBe(newGroupId);

    // Split was anchored at group 2: new leaf should be a sibling of group 2
    expect(findLeafPath(getActivePage(next).gridLayout, '2')).not.toBeNull();
    expect(findLeafPath(getActivePage(next).gridLayout, newGroupId)).not.toBeNull();
    // Group 2 and new group share a common parent path prefix
    const path2 = findLeafPath(getActivePage(next).gridLayout, '2')!;
    const pathNew = findLeafPath(getActivePage(next).gridLayout, newGroupId)!;
    expect(path2.slice(0, -1)).toEqual(pathNew.slice(0, -1));
    expect(pathNew[pathNew.length - 1]).toBeGreaterThan(path2[path2.length - 1] ?? -1);
  });

  it('returns same state when targetGroupId does not exist', () => {
    const state = stateWithTabs('1', [makeTab('a'), makeTab('b')]);
    const next = terminalGroupReducer(state, {
      type: 'MOVE_TAB_TO_NEW_GROUP',
      groupId: '1',
      tabId: 'a',
      direction: 'right',
      targetGroupId: 'missing',
    });
    expect(next).toBe(state);
  });
});

// ── Reducer: UPDATE_TAB_STATUS ──

describe('UPDATE_TAB_STATUS', () => {
  it('updates tab status across groups', () => {
    const state = stateWithTabs('1', [makeTab('t1')]);
    const next = terminalGroupReducer(state, {
      type: 'UPDATE_TAB_STATUS',
      tabId: 't1',
      status: 'disconnected',
    });
    expect(next.groups['1'].tabs[0].connectionStatus).toBe('disconnected');
  });

  it('returns same state if tab not found', () => {
    const state = createDefaultState();
    const next = terminalGroupReducer(state, {
      type: 'UPDATE_TAB_STATUS',
      tabId: 'nope',
      status: 'disconnected',
    });
    expect(next).toBe(state);
  });
});

// ── Reducer: UPDATE_GRID_SIZES ──

describe('UPDATE_GRID_SIZES', () => {
  it('updates sizes at specified path', () => {
    let state = createDefaultState();
    state = terminalGroupReducer(state, { type: 'SPLIT_GROUP', groupId: '1', direction: 'right' });
    const next = terminalGroupReducer(state, {
      type: 'UPDATE_GRID_SIZES',
      path: [],
      sizes: [30, 70],
    });
    expect(getActivePage(next).gridLayout).toMatchObject({ type: 'branch', sizes: [30, 70] });
  });
});

// ── Reducer: RESET_LAYOUT ──

describe('RESET_LAYOUT', () => {
  it('returns default state', () => {
    let state = createDefaultState();
    state = terminalGroupReducer(state, { type: 'ADD_TAB', groupId: '1', tab: makeTab('t1') });
    state = terminalGroupReducer(state, { type: 'SPLIT_GROUP', groupId: '1', direction: 'right' });
    const next = terminalGroupReducer(state, { type: 'RESET_LAYOUT' });
    expect(next).toEqual(createDefaultState());
  });
});

// ── Reducer: RESTORE_LAYOUT ──

describe('RESTORE_LAYOUT', () => {
  it('returns the provided state', () => {
    const state = createDefaultState();
    const custom: TerminalGroupState = {
      ...state,
      groups: { '99': { id: '99', tabs: [], activeTabId: null } },
      pages: [{ id: '1', gridLayout: { type: 'leaf', groupId: '99' }, activeGroupId: '99' }],
      activePageId: '1',
      nextPageId: 2,
    };
    const next = terminalGroupReducer(state, { type: 'RESTORE_LAYOUT', state: custom });
    expect(next).toBe(custom);
  });
});

// ── tabToGroupMap consistency ──

/** Helper: rebuild tabToGroupMap from groups to verify consistency */
function buildExpectedMap(state: TerminalGroupState): Record<string, string> {
  const map: Record<string, string> = {};
  for (const [gid, group] of Object.entries(state.groups)) {
    for (const tab of group.tabs) {
      map[tab.id] = gid;
    }
  }
  return map;
}

describe('tabToGroupMap consistency', () => {
  it('SPLIT_GROUP with newTab updates map', () => {
    const state = stateWithTabs('1', [makeTab('a')]);
    const next = terminalGroupReducer(state, {
      type: 'SPLIT_GROUP',
      groupId: '1',
      direction: 'right',
      newTab: makeTab('b'),
    });
    expect(next.tabToGroupMap).toEqual(buildExpectedMap(next));
    expect(next.tabToGroupMap['b']).toBe('2');
  });

  it('SPLIT_GROUP without newTab leaves map unchanged', () => {
    const state = stateWithTabs('1', [makeTab('a')]);
    const next = terminalGroupReducer(state, {
      type: 'SPLIT_GROUP',
      groupId: '1',
      direction: 'right',
    });
    expect(next.tabToGroupMap).toEqual(buildExpectedMap(next));
  });

  it('REMOVE_GROUP (last group) cleans map', () => {
    const state = stateWithTabs('1', [makeTab('a'), makeTab('b')]);
    const next = terminalGroupReducer(state, { type: 'REMOVE_GROUP', groupId: '1' });
    expect(next.tabToGroupMap).toEqual(buildExpectedMap(next));
    expect(next.tabToGroupMap).toEqual({});
  });

  it('CLOSE_OTHER_TABS cleans removed tabs from map', () => {
    const state = stateWithTabs('1', [makeTab('a'), makeTab('b'), makeTab('c')]);
    const next = terminalGroupReducer(state, { type: 'CLOSE_OTHER_TABS', groupId: '1', tabId: 'b' });
    expect(next.tabToGroupMap).toEqual(buildExpectedMap(next));
    expect(Object.keys(next.tabToGroupMap)).toEqual(['b']);
  });

  it('CLOSE_TABS_TO_RIGHT cleans removed tabs from map', () => {
    const state = stateWithTabs('1', [makeTab('a'), makeTab('b'), makeTab('c')]);
    const next = terminalGroupReducer(state, { type: 'CLOSE_TABS_TO_RIGHT', groupId: '1', tabId: 'b' });
    expect(next.tabToGroupMap).toEqual(buildExpectedMap(next));
    expect(Object.keys(next.tabToGroupMap).sort()).toEqual(['a', 'b']);
  });

  it('CLOSE_TABS_TO_LEFT cleans removed tabs from map', () => {
    const state = stateWithTabs('1', [makeTab('a'), makeTab('b'), makeTab('c')]);
    const next = terminalGroupReducer(state, { type: 'CLOSE_TABS_TO_LEFT', groupId: '1', tabId: 'b' });
    expect(next.tabToGroupMap).toEqual(buildExpectedMap(next));
    expect(Object.keys(next.tabToGroupMap).sort()).toEqual(['b', 'c']);
  });

  it('ADD_TAB updates map', () => {
    const state = stateWithTabs('1', [makeTab('a')]);
    const next = terminalGroupReducer(state, { type: 'ADD_TAB', groupId: '1', tab: makeTab('b') });
    expect(next.tabToGroupMap).toEqual(buildExpectedMap(next));
  });

  it('REMOVE_TAB cleans map', () => {
    const state = stateWithTabs('1', [makeTab('a'), makeTab('b')]);
    const next = terminalGroupReducer(state, { type: 'REMOVE_TAB', groupId: '1', tabId: 'a' });
    expect(next.tabToGroupMap).toEqual(buildExpectedMap(next));
    expect(next.tabToGroupMap).toEqual({ 'b': '1' });
  });

  it('MOVE_TAB updates map', () => {
    // Create two groups
    let state = stateWithTabs('1', [makeTab('a'), makeTab('b')]);
    state = terminalGroupReducer(state, { type: 'SPLIT_GROUP', groupId: '1', direction: 'right' });
    state = terminalGroupReducer(state, { type: 'MOVE_TAB', sourceGroupId: '1', targetGroupId: '2', tabId: 'b' });
    expect(state.tabToGroupMap).toEqual(buildExpectedMap(state));
    expect(state.tabToGroupMap['b']).toBe('2');
  });

  it('MOVE_TAB_TO_NEW_GROUP updates map', () => {
    const state = stateWithTabs('1', [makeTab('a'), makeTab('b')]);
    const next = terminalGroupReducer(state, { type: 'MOVE_TAB_TO_NEW_GROUP', groupId: '1', tabId: 'b', direction: 'right' });
    expect(next.tabToGroupMap).toEqual(buildExpectedMap(next));
    expect(next.tabToGroupMap['b']).not.toBe('1');
  });
});
