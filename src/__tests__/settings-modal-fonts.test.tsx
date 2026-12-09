import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { invoke, isTauri } from '@tauri-apps/api/core';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { SettingsModal } from '@/components/settings-modal';
import { loadEditorConfig } from '@/lib/editor-config';
import { loadAppearanceSettings } from '@/lib/terminal-config';

vi.mock('@tauri-apps/api/core', async (importOriginal) => ({
  ...await importOriginal<typeof import('@tauri-apps/api/core')>(),
  invoke: vi.fn(),
  isTauri: vi.fn(),
}));

function switchTab(name: string) {
  const tab = screen.getByRole('tab', { name });
  fireEvent.mouseDown(tab);
  fireEvent.click(tab);
}

function fontSelect() {
  return screen.getByRole('combobox', { name: 'Font Family' });
}

function openFonts() {
  fireEvent.keyDown(fontSelect(), { key: 'ArrowDown' });
}

describe('SettingsModal fonts', () => {
  beforeEach(() => {
    localStorage.clear();
    vi.mocked(isTauri).mockReturnValue(true);
    vi.mocked(invoke).mockResolvedValue(['Zebra Mono', 'Courier New', 'Courier New']);
    vi.stubGlobal('matchMedia', vi.fn().mockReturnValue({
      matches: true,
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
    }));
    vi.stubGlobal('ResizeObserver', class ResizeObserver {
      observe() {}
      unobserve() {}
      disconnect() {}
    });
    HTMLElement.prototype.scrollTo = vi.fn();
    HTMLElement.prototype.scrollIntoView = vi.fn();
  });

  afterEach(() => {
    vi.unstubAllGlobals();
    vi.resetAllMocks();
  });

  it('lists one preset and saves independent local font choices', async () => {
    render(<SettingsModal open onOpenChange={vi.fn()} />);
    expect(invoke).toHaveBeenCalledOnce();
    expect(invoke).toHaveBeenCalledWith('list_installed_monospace_fonts');

    switchTab('Terminal');
    openFonts();
    const courier = await screen.findByRole('option', { name: 'Courier New' });
    expect(screen.getAllByRole('option').map((option) => option.textContent)).toEqual([
      'System (Multilingual)', 'Courier New', 'Zebra Mono',
    ]);
    fireEvent.click(courier);
    expect(screen.getByRole('img', { name: 'Terminal preview' }).style.fontFamily).toMatch(/^"Courier New",/);

    switchTab('Editor');
    openFonts();
    fireEvent.click(await screen.findByRole('option', { name: 'Zebra Mono' }));
    fireEvent.click(screen.getByRole('button', { name: 'Save Settings' }));
    expect(loadAppearanceSettings().localFontFamily).toBe('Courier New');
    expect(loadEditorConfig().localFontFamily).toBe('Zebra Mono');
  });

  it('marks a missing saved font and restores the system default on reset', async () => {
    localStorage.setItem('terminalAppearance', JSON.stringify({ localFontFamily: 'Missing Mono' }));
    localStorage.setItem('skd-editor-config', JSON.stringify({ localFontFamily: 'Zebra Mono' }));
    vi.stubGlobal('confirm', vi.fn().mockReturnValue(true));

    render(<SettingsModal open onOpenChange={vi.fn()} />);
    switchTab('Terminal');
    await waitFor(() => expect(fontSelect().textContent).toBe('Missing Mono (Unavailable)'));

    fireEvent.click(screen.getByRole('button', { name: 'Reset to Defaults' }));
    expect(fontSelect().textContent).toBe('System (Multilingual)');
    fireEvent.click(screen.getByRole('button', { name: 'Save Settings' }));
    expect(loadAppearanceSettings().localFontFamily).toBeUndefined();
    expect(loadEditorConfig().localFontFamily).toBeUndefined();
  });

  it('retains saved choices after cancelling a draft', async () => {
    localStorage.setItem('terminalAppearance', JSON.stringify({ localFontFamily: 'Zebra Mono' }));
    const onOpenChange = vi.fn();
    render(<SettingsModal open onOpenChange={onOpenChange} />);
    switchTab('Terminal');
    openFonts();
    fireEvent.click(await screen.findByRole('option', { name: 'Courier New' }));
    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(onOpenChange).toHaveBeenCalledWith(false);
    expect(loadAppearanceSettings().localFontFamily).toBe('Zebra Mono');
  });

  it('keeps the system option available when font enumeration fails', async () => {
    vi.mocked(invoke).mockRejectedValueOnce(new Error('AppKit unavailable'));
    render(<SettingsModal open onOpenChange={vi.fn()} />);
    switchTab('Editor');
    openFonts();
    expect(await screen.findByRole('option', { name: 'System (Multilingual)' })).toBeTruthy();
    expect(screen.getAllByRole('option')).toHaveLength(1);
  });
});
