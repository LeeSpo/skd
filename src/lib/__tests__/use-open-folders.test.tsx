import { act, renderHook, waitFor } from '@testing-library/react';
import { invoke, isTauri } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { useOpenFolders } from '../use-open-folders';

vi.mock('@tauri-apps/api/core', () => ({ invoke: vi.fn(), isTauri: vi.fn() }));
vi.mock('@tauri-apps/api/event', () => ({ listen: vi.fn() }));

const stop = vi.fn();
let notify: () => void;

beforeEach(() => {
  vi.resetAllMocks();
  vi.mocked(isTauri).mockReturnValue(true);
  vi.mocked(listen).mockImplementation(async (_event, listener) => {
    notify = () => listener({ event: 'folders-opened', id: 1, payload: undefined });
    return stop;
  });
});

describe('useOpenFolders', () => {
  it('delivers startup folders and then opens subsequent drops with the current callback', async () => {
    const startupFolders = ["/tmp/项目 'one'", '/tmp/two'];
    vi.mocked(invoke).mockResolvedValueOnce(startupFolders).mockResolvedValueOnce(['/tmp/later']);
    const onStartup = vi.fn();
    const onLater = vi.fn();
    const { rerender, unmount } = renderHook(({ onFolders }) => useOpenFolders(onFolders), {
      initialProps: { onFolders: onStartup },
    });

    await waitFor(() => expect(onStartup).toHaveBeenCalledWith(startupFolders, true));
    expect(listen).toHaveBeenCalledBefore(vi.mocked(invoke));

    rerender({ onFolders: onLater });
    await act(async () => notify());
    expect(onLater).toHaveBeenCalledWith(['/tmp/later'], false);
    expect(onStartup).toHaveBeenCalledTimes(1);
    expect(listen).toHaveBeenCalledTimes(1);
    unmount();
    expect(stop).toHaveBeenCalledOnce();
  });

  it('allows normal startup without a folder or native bridge', () => {
    vi.mocked(isTauri).mockReturnValue(false);
    const onFolders = vi.fn();
    renderHook(() => useOpenFolders(onFolders));
    expect(onFolders).toHaveBeenCalledWith([], true);
    expect(invoke).not.toHaveBeenCalled();
  });
});
