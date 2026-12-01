import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, expect, it } from 'vitest';
import { TerminalGroupProvider, useTerminalGroups } from '@/lib/terminal-group-context';

function WorkspaceState() {
  const { activeGroup } = useTerminalGroups();
  return <output>{activeGroup?.tabs.length} tabs</output>;
}

afterEach(() => {
  cleanup();
  localStorage.clear();
});

it('starts with an empty workspace and removes old session data while preserving saved connections', () => {
  const connections = JSON.stringify([{ id: 'saved', name: 'Saved connection' }]);
  localStorage.setItem('skd-connections', connections);
  localStorage.setItem('skd-active-connections', '["saved"]');
  localStorage.setItem('skd-terminal-groups', '{"version":2,"data":{}}');

  render(<TerminalGroupProvider><WorkspaceState /></TerminalGroupProvider>);

  expect(screen.getByText('0 tabs')).not.toBeNull();
  expect(localStorage.getItem('skd-active-connections')).toBeNull();
  expect(localStorage.getItem('skd-terminal-groups')).toBeNull();
  expect(localStorage.getItem('skd-connections')).toBe(connections);
});
