import { invoke } from '@tauri-apps/api/core';
import type { TFunction } from 'i18next';
import { toast } from 'sonner';
import {
  buildMixedDropUploadPlan,
  type LocalPathStat,
  type LocalRecursiveUploadEntry,
  type UploadQueueInput,
} from '@/lib/upload-paths';

interface DropUploadOptions {
  remotePath: string;
  createDirectory: (path: string) => Promise<void>;
  enqueue: (items: UploadQueueInput[]) => void;
  refresh: () => void;
  t: TFunction;
}

export async function enqueueDroppedUploads(
  paths: string[],
  { remotePath, createDirectory, enqueue, refresh, t }: DropUploadOptions,
): Promise<void> {
  try {
    const stats = await Promise.all(paths.map(async (path) => ({
      path,
      stat: await invoke<LocalPathStat>('stat_local_path', { path }),
    })));
    const dropped = await Promise.all(stats.map(async (entry) => {
      if (!entry.stat.is_directory) return entry;
      try {
        const entries = await invoke<LocalRecursiveUploadEntry[]>('list_local_files_recursive', {
          path: entry.path,
          excludePatterns: [],
        });
        return { ...entry, entries };
      } catch (error) {
        console.error(`list_local_files_recursive(${entry.path}) failed:`, error);
        return entry;
      }
    }));
    const plan = buildMixedDropUploadPlan(dropped, remotePath);

    let createdDirectoryCount = 0;
    const dirErrors: string[] = [];
    for (const directory of plan.directories) {
      try {
        await createDirectory(directory);
        createdDirectoryCount += 1;
      } catch (error) {
        dirErrors.push(`${directory}: ${error instanceof Error ? error.message : String(error)}`);
      }
    }

    if (dirErrors.length > 0) {
      toast.warning(t('fileBrowser.toast.dirCreationFailed', { count: dirErrors.length }), {
        description: dirErrors.slice(0, 3).join('\n'),
      });
    }

    if (plan.items.length > 0) {
      enqueue(plan.items);
      toast.info(
        t('fileBrowser.toast.queuedUploadToPath', { count: plan.items.length, path: remotePath }) +
          (createdDirectoryCount > 0
            ? '; ' + t('fileBrowser.toast.createdRemoteFolders', { count: createdDirectoryCount })
            : ''),
      );
    } else if (dirErrors.length === 0 && plan.skipped.length === 0) {
      refresh();
      if (createdDirectoryCount > 0) {
        toast.info(t('fileBrowser.toast.createdRemoteFolders', { count: createdDirectoryCount }));
      }
    }

    if (plan.skipped.length > 0) {
      toast.warning(t('fileBrowser.toast.droppedPathsSkipped', { count: plan.skipped.length }), {
        description: plan.skipped.slice(0, 3).map(({ path }) => path).join('\n'),
      });
    }
  } catch (error) {
    console.error('OS drop handler error:', error);
    toast.error(t('fileBrowser.toast.dropUploadFailed'), {
      description: error instanceof Error ? error.message : t('fileBrowser.toast.dropUploadFailedDesc'),
    });
  }
}
