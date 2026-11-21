/** 分屏方向 */
export type SplitDirection = 'up' | 'down' | 'left' | 'right';

/** 网格布局节点 */
export type GridNode =
  | { type: 'leaf'; groupId: string }
  | { type: 'branch'; direction: 'horizontal' | 'vertical'; children: GridNode[]; sizes: number[] };

/** 终端标签页 */
export interface TerminalTab {
  id: string;
  name: string;
  /** Tab type: 'terminal' for SSH PTY, 'file-browser' for SFTP/FTP, 'editor' for remote file editing */
  tabType?: 'terminal' | 'file-browser' | 'editor';
  protocol?: string;
  host?: string;
  username?: string;
  originalConnectionId?: string;
  connectionStatus: 'connected' | 'connecting' | 'disconnected' | 'pending';
  reconnectCount: number;
  /** Working directory at PTY startup for a local shell. */
  initialDirectory?: string;
  /** For editor tabs: the remote file path being edited */
  editorFilePath?: string;
  /** For editor tabs: the SSH connectionId used to read/write the file */
  editorConnectionId?: string;
}

/** 终端组 */
export interface TerminalGroup {
  id: string;
  tabs: TerminalTab[];
  activeTabId: string | null;
}

/**
 * One titlebar segment. A page owns its grid: a split page is a branch,
 * and any other page is a single leaf covering the whole terminal area.
 */
export interface WorkspacePage {
  id: string;
  gridLayout: GridNode;
  activeGroupId: string;
}

/** 完整布局状态 */
export interface TerminalGroupState {
  groups: Record<string, TerminalGroup>;
  /** Live grid of the active page. Mirrored onto `pages` after every edit. */
  activeGroupId: string;
  gridLayout: GridNode;
  nextGroupId: number;
  tabToGroupMap: Record<string, string>;
  pages: WorkspacePage[];
  activePageId: string;
  nextPageId: number;
}

/** Reducer Action 类型 */
export type TerminalGroupAction =
  | { type: 'SPLIT_GROUP'; groupId: string; direction: SplitDirection; newTab?: TerminalTab }
  | { type: 'REMOVE_GROUP'; groupId: string }
  | { type: 'ACTIVATE_GROUP'; groupId: string }
  | { type: 'ACTIVATE_PAGE'; pageId: string }
  | { type: 'REORDER_PAGE'; pageId: string; targetPageId: string; placement: 'before' | 'after' }
  | { type: 'ADD_TAB'; groupId: string; tab: TerminalTab }
  | { type: 'REMOVE_TAB'; groupId: string; tabId: string }
  | { type: 'ACTIVATE_TAB'; groupId: string; tabId: string }
  | { type: 'MOVE_TAB'; sourceGroupId: string; targetGroupId: string; tabId: string; targetIndex?: number }
  | { type: 'REORDER_TAB'; groupId: string; fromIndex: number; toIndex: number }
  | { type: 'CLOSE_OTHER_TABS'; groupId: string; tabId: string }
  | { type: 'CLOSE_TABS_TO_RIGHT'; groupId: string; tabId: string }
  | { type: 'CLOSE_TABS_TO_LEFT'; groupId: string; tabId: string }
  | {
      type: 'MOVE_TAB_TO_NEW_GROUP';
      /** Source group that currently owns the tab */
      groupId: string;
      tabId: string;
      direction: SplitDirection;
      /** Group leaf to split relative to; defaults to groupId (context-menu / same-pane drag) */
      targetGroupId?: string;
    }
  | { type: 'UPDATE_TAB_STATUS'; tabId: string; status: 'connected' | 'connecting' | 'disconnected' | 'pending' }
  | { type: 'RECONNECT_TAB'; tabId: string }
  | { type: 'UPDATE_GRID_SIZES'; path: number[]; sizes: number[] }
  | { type: 'RESET_LAYOUT' }
  | { type: 'RESTORE_LAYOUT'; state: TerminalGroupState };
