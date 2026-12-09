import { invoke, isTauri } from '@tauri-apps/api/core';

export const DEFAULT_MONOSPACE_FONT = [
  'Menlo',
  '"Hiragino Kaku Gothic ProN"',
  '"Hiragino Sans"',
  '"PingFang SC"',
  '"PingFang TC"',
  '"Apple SD Gothic Neo"',
  '"Yu Gothic UI"',
  '"Apple Color Emoji"',
  'monospace',
].join(', ');

const legacyFontChoices = new Map([
  ['Menlo, monospace', 'Menlo'],
  ['Monaco, monospace', 'Monaco'],
  ["'Courier New', monospace", 'Courier New'],
]);

function validFontName(value: unknown): value is string {
  return typeof value === 'string' && value.trim() !== '' && !/[\p{Cc}\p{Cs}]/u.test(value);
}

export function migrateMonospaceFont(settings: { fontFamily: string; localFontFamily?: string }) {
  const name = settings.localFontFamily ?? legacyFontChoices.get(settings.fontFamily);
  return {
    fontFamily: DEFAULT_MONOSPACE_FONT,
    localFontFamily: validFontName(name) ? name : undefined,
  };
}

export function resolveMonospaceFont(name?: string): string {
  if (!validFontName(name)) return DEFAULT_MONOSPACE_FONT;
  return `"${name.replace(/["\\]/g, '\\$&')}", ${DEFAULT_MONOSPACE_FONT}`;
}

export async function listInstalledMonospaceFonts(): Promise<string[] | null> {
  if (!isTauri()) return null;

  try {
    const families = await invoke<string[]>('list_installed_monospace_fonts');
    const byName = new Map<string, string>();
    for (const name of families) {
      if (validFontName(name)) byName.set(name.toLowerCase(), name);
    }
    return [...byName.values()].sort((a, b) => a.localeCompare(b));
  } catch {
    return null;
  }
}
