import { afterEach, describe, expect, it } from 'vitest';
import {
  DEFAULT_EDITOR_CONFIG,
  isBracketMatchingEnabled,
  loadEditorConfig,
} from '../editor-config';
import { DEFAULT_MONOSPACE_FONT, resolveMonospaceFont } from '../monospace-fonts';

describe('editor config', () => {
  afterEach(() => localStorage.removeItem('skd-editor-config'));

  it('defaults to the shared multilingual stack', () => {
    expect(DEFAULT_EDITOR_CONFIG.fontFamily).toBe(DEFAULT_MONOSPACE_FONT);
  });

  it('follows only the bracket-matching switch', () => {
    expect(isBracketMatchingEnabled({ bracketMatching: false })).toBe(false);
    expect(isBracketMatchingEnabled({ bracketMatching: true })).toBe(true);
  });

  it('replaces an uninstalled saved font', () => {
    localStorage.setItem('skd-editor-config', JSON.stringify({
      ...DEFAULT_EDITOR_CONFIG,
      fontFamily: "'JetBrains Mono', monospace",
      bracketMatching: false,
    }));

    expect(loadEditorConfig()).toMatchObject({
      fontFamily: DEFAULT_MONOSPACE_FONT,
      bracketMatching: false,
    });
    expect(loadEditorConfig().localFontFamily).toBeUndefined();
  });

  it('migrates the old Menlo default and preserves explicit legacy choices', () => {
    localStorage.setItem('skd-editor-config', JSON.stringify({ fontFamily: 'Menlo, Monaco, monospace' }));
    expect(loadEditorConfig().localFontFamily).toBeUndefined();

    localStorage.setItem('skd-editor-config', JSON.stringify({ fontFamily: "'Courier New', monospace" }));
    expect(loadEditorConfig().localFontFamily).toBe('Courier New');
  });

  it('quotes a local family as one CSS value and keeps the fallback stack', () => {
    expect(resolveMonospaceFont('A "Mono"\\, B')).toBe(`"A \\"Mono\\"\\\\, B", ${DEFAULT_MONOSPACE_FONT}`);
    expect(resolveMonospaceFont('Broken\nName')).toBe(DEFAULT_MONOSPACE_FONT);
  });
});
