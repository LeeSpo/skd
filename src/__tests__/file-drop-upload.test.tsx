import { act, cleanup, render, waitFor } from '@testing-library/react';
import { invoke } from '@tauri-apps/api/core';
import { toast } from 'sonner';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FileBrowserView } from '@/components/file-browser-view';
import { IntegratedFileBrowser } from '@/components/integrated-file-browser';
import { __resetTransferQueueForTests } from '@/lib/transfer-queue-service';

type DropHandler = (event: { payload: { type: 'drop'; paths: string[]; position: { x: number; y: number } } }) => void;
let onDrop: DropHandler | undefined;

vi.mock('@tauri-apps/api/core', () => ({
  invoke: vi.fn(),
  Channel: class { onmessage = vi.fn(); },
}));
vi.mock('@tauri-apps/api/event', () => ({ listen: vi.fn(async () => () => {}) }));
vi.mock('@tauri-apps/api/webview', () => ({
  getCurrentWebview: () => ({
    onDragDropEvent: async (handler: DropHandler) => {
      onDrop = handler;
      return () => { if (onDrop === handler) onDrop = undefined; };
    },
  }),
}));
vi.mock('sonner', () => ({ toast: { warning: vi.fn(), info: vi.fn(), error: vi.fn() } }));

const mockedInvoke = vi.mocked(invoke);

beforeEach(() => {
  vi.clearAllMocks();
  mockedInvoke.mockImplementation(async (command, args) => {
    const path = (args as { path?: string } | undefined)?.path;
    switch (command) {
      case 'get_home_directory': return '/Users/test';
      case 'list_files': return '';
      case 'list_local_files':
      case 'list_remote_files': return [];
      case 'stat_local_path': {
        const exists = path !== '/local/missing';
        return { exists, is_directory: exists, is_symlink: false, size: 0 };
      }
      case 'list_local_files_recursive': return path === '/local/empty' ? [] : [
        { relative_path: 'child', name: 'child', file_type: 'Directory', size: 0 },
        { relative_path: 'note.txt', name: 'note.txt', file_type: 'File', size: 12 },
      ];
      case 'create_directory':
        if (path?.endsWith('/child')) throw new Error('permission denied');
        return true;
      case 'create_remote_directory':
        return path?.endsWith('/child') ? { success: false, error: 'permission denied' } : { success: true };
      case 'get_transfer_queue': return { revision: 0, items: [] };
      case 'enqueue_file_transfers': return (args as { items: { id: string }[] }).items.map(({ id }) => id);
      case 'upload_remote_file': return { success: true, bytes_transferred: 12 };
      default: throw new Error(`Unexpected invoke: ${command}`);
    }
  });
});

afterEach(() => {
  cleanup();
  __resetTransferQueueForTests();
  localStorage.clear();
});

async function drop(paths: string[]) {
  await act(async () => {
    if (!onDrop) throw new Error('The file view did not subscribe to drop events');
    onDrop({ payload: { type: 'drop', paths, position: { x: 0, y: 0 } } });
  });
}

describe.each([
  { protocol: 'SSH', root: '/home', mkdir: 'create_directory', list: 'list_files' },
  { protocol: 'SFTP', root: '', mkdir: 'create_remote_directory', list: 'list_remote_files' },
  { protocol: 'FTP', root: '', mkdir: 'create_remote_directory', list: 'list_remote_files' },
])('$protocol Finder drops', ({ protocol, root, mkdir, list }) => {
  function renderBrowser(connectionId: string) {
    return protocol === 'SSH'
      ? render(<IntegratedFileBrowser mode="remote" connectionId={connectionId} host="test" isConnected onClose={() => {}} />)
      : render(<FileBrowserView connectionId={connectionId} connectionName="test" protocol={protocol} isConnected />);
  }

  it('warns about missing paths and failed directories while still uploading files', async () => {
    const connectionId = `${protocol}-mixed`;
    renderBrowser(connectionId);
    await drop(['/local/folder', '/local/missing']);

    const folder = `${root}/folder`;
    const remotePath = `${folder}/note.txt`;
    expect(mockedInvoke.mock.calls.filter(([command]) => command === mkdir)).toEqual([
      [mkdir, { connectionId, path: folder }],
      [mkdir, { connectionId, path: `${folder}/child` }],
    ]);
    expect(toast.warning).toHaveBeenCalledWith('1 directory creation failed', {
      description: `${folder}/child: permission denied`,
    });
    expect(toast.warning).toHaveBeenCalledWith('1 dropped path could not be uploaded', {
      description: '/local/missing',
    });

    if (protocol === 'FTP') {
      await waitFor(() => expect(invoke).toHaveBeenCalledWith('upload_remote_file', expect.objectContaining({
        connectionId, localPath: '/local/folder/note.txt', remotePath,
      })));
      expect(mockedInvoke.mock.calls.some(([command]) => command === 'enqueue_file_transfers')).toBe(false);
    } else {
      await waitFor(() => expect(invoke).toHaveBeenCalledWith('enqueue_file_transfers', expect.objectContaining({
        items: [expect.objectContaining({ connectionId, sourcePath: '/local/folder/note.txt', destinationPath: remotePath })],
      })));
    }
  });

  it('refreshes after creating an empty directory without enqueueing a transfer', async () => {
    const connectionId = `${protocol}-empty`;
    const listingCount = () => mockedInvoke.mock.calls.filter(([command]) => command === list).length;
    renderBrowser(connectionId);
    await waitFor(() => expect(listingCount()).toBeGreaterThan(0));
    const initialListings = listingCount();

    await drop(['/local/empty']);

    expect(invoke).toHaveBeenCalledWith(mkdir, { connectionId, path: `${root}/empty` });
    await waitFor(() => expect(listingCount()).toBeGreaterThan(initialListings));
    expect(mockedInvoke.mock.calls.some(([command]) => ['enqueue_file_transfers', 'upload_remote_file'].includes(command))).toBe(false);
  });
});
