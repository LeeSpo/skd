import { useEffect, useEffectEvent } from 'react';
import { invoke, isTauri } from '@tauri-apps/api/core';
import { listen, type UnlistenFn } from '@tauri-apps/api/event';

export function useOpenFolders(onFolders: (paths: string[], initial: boolean) => void) {
  const deliverFolders = useEffectEvent(onFolders);

  useEffect(() => {
    if (!isTauri()) {
      deliverFolders([], true);
      return;
    }

    let disposed = false;
    let unlisten: UnlistenFn | undefined;
    let requests = Promise.resolve();

    const drain = (initial: boolean) => {
      requests = requests.then(async () => {
        if (disposed) return;
        const paths = await invoke<string[]>('take_open_folders').catch((error: unknown) => {
          console.error('Failed to read folders opened by macOS:', error);
          return [];
        });
        if (!disposed) deliverFolders(paths, initial);
      });
    };

    // Subscribe before the first read so opening a folder during startup is
    // covered by either the initial drain or a subsequent notification.
    void listen('folders-opened', () => {
      if (unlisten) drain(false);
    }).then((stop) => {
      if (disposed) {
        stop();
        return;
      }
      unlisten = stop;
      drain(true);
    }, (error: unknown) => {
      if (disposed) return;
      console.error('Failed to listen for folders opened by macOS:', error);
      drain(true);
    });

    return () => {
      disposed = true;
      unlisten?.();
    };
  }, []);
}
