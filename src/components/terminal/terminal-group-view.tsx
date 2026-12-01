import { lazy, Suspense, useCallback, useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore } from 'react';
import { createPortal } from 'react-dom';
import { useTranslation } from 'react-i18next';
import { useTerminalGroups } from '../../lib/terminal-group-context';
import type { TerminalTab } from '../../lib/terminal-group-types';
import { useTerminalCallbacks } from '../../lib/terminal-callbacks-context';
import { useTerminalThemeKey } from '../../lib/use-terminal-theme-key';
import {
  getActiveDrag,
  getContentDropHover,
  registerContentDropTarget,
  subscribeTabDrag,
  unregisterContentDropTarget,
} from '../../lib/tab-drag-state';
import { DropZoneOverlay } from './drop-zone-overlay';
import { GroupTabBar } from './group-tab-bar';
import { WorkspaceTabBar } from './workspace-tab-bar';
import { PanelSurfaceFallback } from '../ui/panel-chrome';
import { WelcomeScreen } from '../welcome-screen';
import { useConnectionAttempts } from '../../lib/connection-attempt-context';
import { useTitlebarSlot } from '../../lib/titlebar-slot-context';

import { ConnectionFailureView, ConnectionProgressSegments } from '../connection-progress';
import { getConnectStages } from '@/lib/connection-diagnostics';

interface TerminalGroupViewProps {
  groupId: string;
  /** Stable grids render tab bodies in a separate tab-keyed layer. */
  renderTabContents?: boolean;
}

const PtyTerminal = lazy(() => import('../pty-terminal').then((module) => ({
  default: module.PtyTerminal,
})));
const FileBrowserView = lazy(() => import('../file-browser-view').then((module) => ({
  default: module.FileBrowserView,
})));
const FileEditorView = lazy(() => import('../file-editor-view').then((module) => ({
  default: module.FileEditorView,
})));

function useActiveDrag() {
  return useSyncExternalStore(subscribeTabDrag, getActiveDrag, getActiveDrag);
}

function useContentDropHover() {
  return useSyncExternalStore(subscribeTabDrag, getContentDropHover, getContentDropHover);
}

export interface TerminalTabSurfaceProps {
  tab: TerminalTab;
  isActive: boolean;
  themeKey: number;
}

/** A tab body whose identity is the tab id, independent of its terminal group. */
export function TerminalTabSurface({ tab, isActive, themeKey }: TerminalTabSurfaceProps) {
  const { t } = useTranslation();
  const { dispatch } = useTerminalGroups();
  const { onReconnectTab, onEditConnection, onOpenInEditorForTab } = useTerminalCallbacks();
  const { attempts } = useConnectionAttempts();

  const handleReconnect = useCallback(() => {
    if (onReconnectTab) {
      void onReconnectTab(tab.id);
    } else {
      dispatch({ type: 'RECONNECT_TAB', tabId: tab.id });
    }
  }, [dispatch, onReconnectTab, tab.id]);

  const handleConnectionStatusChange = useCallback(
    (connectionId: string, status: 'connected' | 'connecting' | 'disconnected' | 'pending') => {
      dispatch({ type: 'UPDATE_TAB_STATUS', tabId: connectionId, status });
    },
    [dispatch],
  );

  const isFileBrowser = tab.tabType === 'file-browser';
  const attempt = tab.protocol === 'SSH' || isFileBrowser ? attempts[tab.id] : undefined;
  const showProgress = (attempt && (attempt.status === 'connecting' || attempt.status === 'awaitingHostKey'))
    || (isFileBrowser && tab.connectionStatus === 'connecting')
    || tab.connectionStatus === 'pending';

  return (
    <div data-terminal-tab-surface={tab.id} className="relative h-full w-full overflow-hidden">
      {attempt?.status === 'failed' ? (
        <ConnectionFailureView
          attempt={attempt}
          allowEdit={isFileBrowser}
          onRetry={handleReconnect}
          onEdit={() => onEditConnection?.(tab.id)}
        />
      ) : (
        <>
          {tab.connectionStatus !== 'pending' && !(isFileBrowser && showProgress) && (
            <Suspense fallback={<PanelSurfaceFallback />}>
              {tab.tabType === 'file-browser' ? (
                <FileBrowserView
                  connectionId={tab.id}
                  connectionName={tab.name}
                  host={tab.host}
                  protocol={tab.protocol}
                  isConnected={tab.connectionStatus === 'connected'}
                  onReconnect={handleReconnect}
                  onOpenInEditor={
                    tab.protocol === 'SFTP' && onOpenInEditorForTab
                      ? (filePath, fileName, options) =>
                          onOpenInEditorForTab(tab.id, filePath, fileName, options)
                      : undefined
                  }
                />
              ) : tab.tabType === 'editor' && tab.editorFilePath && tab.editorConnectionId ? (
                <FileEditorView
                  connectionId={tab.editorConnectionId}
                  filePath={tab.editorFilePath}
                  fileName={tab.name}
                  isConnected={tab.connectionStatus === 'connected'}
                />
              ) : (
                <PtyTerminal
                  key={`${tab.id}-${tab.reconnectCount}`}
                  connectionId={tab.id}
                  connectionName={tab.name}
                  host={tab.host}
                  username={tab.username}
                  initialDirectory={tab.initialDirectory}
                  themeKey={themeKey}
                  isActive={isActive}
                  onConnectionStatusChange={handleConnectionStatusChange}
                />
              )}
            </Suspense>
          )}
          {showProgress && (
            <div className="absolute inset-0 flex items-center justify-center bg-background p-6">
              <div className="w-full max-w-xl space-y-3 rounded-lg border bg-background p-5 shadow-sm">
                <div className="text-sm font-medium">
                  {t('connectionDiagnostics.connectingTo', { name: tab.name })}
                </div>
                {attempt || isFileBrowser ? (
                  <ConnectionProgressSegments attempt={attempt} stages={getConnectStages(tab.protocol)} />
                ) : (
                  <div className="animate-pulse text-sm text-muted-foreground">
                    {t('terminalGroup.waitingForConnection')}
                  </div>
                )}
              </div>
            </div>
          )}
        </>
      )}
    </div>
  );
}

export function TerminalGroupView({ groupId, renderTabContents = true }: TerminalGroupViewProps) {
  const { state, dispatch, activePage } = useTerminalGroups();
  const {
    onDuplicateTab,
    onNewTab,
    onNewLocalTab,
    onOpenSavedConnection,
    onReconnectTab,
    onOpenSettings,
  } = useTerminalCallbacks();
  const group = state.groups[groupId];
  const isActive = activePage.activeGroupId === groupId;
  const themeKey = useTerminalThemeKey();
  const contentRef = useRef<HTMLDivElement>(null);
  const titlebarSlot = useTitlebarSlot();
  const [paneSlot, setPaneSlot] = useState<HTMLDivElement | null>(null);
  // React remounts a portal when its container element changes. Keep one host
  // node and move that node, so the tab bar's drag state survives a split.
  const [portalHost] = useState(() => {
    const host = document.createElement('div');
    host.dataset.tabPortalHost = 'true';
    host.style.display = 'contents';
    return host;
  });
  const activeDrag = useActiveDrag();
  const contentDropHover = useContentDropHover();

  useEffect(() => {
    const el = contentRef.current;
    if (el) {
      registerContentDropTarget(groupId, el);
      return () => {
        unregisterContentDropTarget(groupId);
      };
    }
  }, [groupId]);

  const handleMouseDown = useCallback(() => {
    if (!isActive) {
      dispatch({ type: 'ACTIVATE_GROUP', groupId });
    }
  }, [dispatch, groupId, isActive]);

  const handleReconnect = useCallback(
    (tabId: string) => {
      if (onReconnectTab) {
        void onReconnectTab(tabId);
      } else {
        dispatch({ type: 'RECONNECT_TAB', tabId });
      }
    },
    [dispatch, onReconnectTab],
  );

  const handleKeyDown = useCallback(
    (e: React.KeyboardEvent) => {
      // Don't intercept keys that originate from within the terminal.
      // xterm.js uses a hidden <textarea> for keyboard input; calling
      // preventDefault() here would block the character from reaching
      // the textarea, which breaks Space (and Enter) input – especially
      // when an IME is active (keyCode 229 path relies on the browser
      // inserting the character into the textarea).
      const target = e.target as HTMLElement;
      if (target.tagName === 'TEXTAREA' || target.closest('.xterm')) {
        return;
      }

      if (e.key === 'Enter' || e.key === ' ') {
        e.preventDefault();
        handleMouseDown();
      }
    },
    [handleMouseDown]
  );

  const isLastGroup = Object.keys(state.groups).length === 1;
  const anyTabs = Object.values(state.groups).some((entry) => entry.tabs.length > 0);
  // The active group moves one workspace bar into the titlebar. That bar lists
  // pages, so a split stays on its own segment and another page can be full-screen.
  // Pane hosts stay hidden whenever the slot exists, and this host node is moved
  // rather than swapped, so an in-progress drag is not remounted.
  const hoistWorkspace = Boolean(group && isActive && titlebarSlot && anyTabs);

  useLayoutEffect(() => {
    const parent = hoistWorkspace && titlebarSlot ? titlebarSlot : paneSlot;
    if (!parent || portalHost.parentElement === parent) return;
    parent.appendChild(portalHost);
  }, [hoistWorkspace, paneSlot, portalHost, titlebarSlot]);

  useEffect(() => () => portalHost.remove(), [portalHost]);

  if (!group) return null;

  const showWelcome = group.tabs.length === 0 && isLastGroup;
  const tabBar = hoistWorkspace ? (
    <WorkspaceTabBar />
  ) : (
    <GroupTabBar
      variant="pane"
      focused={isActive}
      showNewTab={isActive || isLastGroup}
      groupId={groupId}
      tabs={group.tabs}
      activeTabId={group.activeTabId}
      onReconnect={handleReconnect}
      onDuplicateTab={onDuplicateTab}
      onNewConnection={onNewTab}
      onNewLocalTerminal={onNewLocalTab}
      onOpenSavedConnection={onOpenSavedConnection}
    />
  );

  return (
    <section
      data-group-id={groupId}
      data-testid={`terminal-group-view-${groupId}`}
      className={`flex h-full w-full flex-col ${renderTabContents ? '' : 'pointer-events-none'}`}
      onMouseDownCapture={handleMouseDown}
      onKeyDown={handleKeyDown}
      aria-label={`Terminal group ${groupId}`}
    >
      <div className={renderTabContents ? '' : 'pointer-events-auto'}>
        <div ref={setPaneSlot} hidden={titlebarSlot != null} data-tab-bar-host="pane" />
        {createPortal(tabBar, portalHost)}
      </div>
      <div
        ref={contentRef}
        data-group-content={groupId}
        className={`relative min-h-0 flex-1 overflow-hidden ${group.tabs.length === 0 ? 'pointer-events-auto' : ''}`}
      >
        {showWelcome ? (
          <WelcomeScreen
            onNewConnection={onNewTab ?? (() => {})}
            onNewLocalTerminal={onNewLocalTab}
            onOpenSettings={onOpenSettings ?? (() => {})}
          />
        ) : renderTabContents ? (
          group.tabs.map((tab) => {
            return (
              <div
                key={tab.id}
                className="absolute inset-0"
                style={{ display: tab.id === group.activeTabId ? 'block' : 'none' }}
              >
                <TerminalTabSurface
                  tab={tab}
                  themeKey={themeKey}
                  isActive={isActive && tab.id === group.activeTabId}
                />
              </div>
            );
          })
        ) : null}
        <DropZoneOverlay
          groupId={groupId}
          visible={activeDrag != null}
          activeZone={
            contentDropHover?.groupId === groupId ? contentDropHover.zone : null
          }
        />
      </div>
    </section>
  );
}
