// @vitest-environment node
import { readFileSync } from 'node:fs';
import postcss from 'postcss';
import { expect, it } from 'vitest';

function stylesheet(file: string) {
  return postcss.parse(readFileSync(new URL(`../styles/${file}`, import.meta.url), 'utf8'));
}

it('loads shared style defaults first and accessibility overrides last', () => {
  const imports: string[] = [];
  let hasLayer = false;
  stylesheet('globals.css').walkAtRules('import', (rule) => { imports.push(rule.params); });
  expect(imports.slice(0, 2)).toEqual(["'./tokens.css'", "'./palettes.css'"]);
  expect(imports.at(-1)).toBe("'./accessibility.css'");
  for (const path of imports) {
    stylesheet(path.slice(1, -1)).walkAtRules('layer', () => { hasLayer = true; });
  }
  expect(hasLayer).toBe(false);
});

it.each(['.glass-menu', '.command-menu-surface', '.macos-sheet'])(
  '%s uses an opaque background until native material is available', (surface) => {
    const backgrounds: Record<string, string> = {};
    stylesheet('controls.css').walkRules((rule) => {
      if (!rule.selector.includes(surface)) return;
      rule.walkDecls('background', (declaration) => { backgrounds[rule.selector] = declaration.value; });
    });
    expect(backgrounds[surface]).toBe('var(--popover)');
    const materialSelector = surface === '.macos-sheet'
      ? ':where(:root[data-native-material="true"])'
      : ':root[data-native-material="true"]';
    expect(backgrounds[`${materialSelector} ${surface}`]).toMatch(/^var\(--material-/);
  },
);

it('limits native backdrop filters to floating overlays and keeps sheets blur-free', () => {
  const filteredSurfaces = new Set<string>();
  stylesheet('controls.css').walkRules((rule) => {
    rule.walkDecls(/^(?:-webkit-)?backdrop-filter$/, ({ value }) => {
      if (value !== 'none') filteredSurfaces.add(rule.selector);
    });
  });
  expect(filteredSurfaces).toEqual(new Set([
    ':root[data-native-material="true"] .glass-menu',
    ':root[data-native-material="true"] .command-menu-surface',
  ]));
});
