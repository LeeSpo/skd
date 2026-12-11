#!/usr/bin/env bun
// Regenerates the native prototype's shared resources from the Tauri sources so
// they cannot drift:
//   Appearance.json   <- src/styles/palettes.css, src/styles/tokens.css,
//                        src/lib/utils.ts, src/lib/terminal-config.ts
//   ChromeIcons/*.svg <- lucide-react, the icon package the Tauri UI uses
//   AppIcon.png       <- src-tauri/icons/128x128@2x.png
import { copyFileSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import * as lucide from "lucide-react";
import { terminalThemes } from "../../src/lib/terminal-config.ts";
import { PALETTE_TERMINAL_THEMES } from "../../src/lib/utils.ts";

const repo = join(dirname(fileURLToPath(import.meta.url)), "..", "..");
const destination = join(repo, "native-macos", "Sources", "SKDNative");

const TOKENS = [
  "background",
  "foreground",
  "card",
  "popover",
  "muted",
  "muted-foreground",
  "primary",
  "primary-foreground",
  "border",
  "input",
  "input-background",
  "sidebar",
  "panel-header-bg",
  "panel-toolbar-bg",
  "panel-border",
  "workspace-bg",
  "surface-hover",
  "surface-selected",
  "terminal-bg",
  "destructive",
  "success",
  "warning",
];

// Every icon the native chrome draws. Add a name here before using it in Swift.
const ICONS = [
  "ArrowDown",
  "ArrowLeft",
  "ArrowRight",
  "ArrowUp",
  "ArrowUpRight",
  "Check",
  "ChevronDown",
  "ChevronRight",
  "Clipboard",
  "Clock",
  "Code2",
  "Copy",
  "Eraser",
  "ExternalLink",
  "FileText",
  "Folder",
  "FolderEdit",
  "FolderOpen",
  "FolderPlus",
  "Info",
  "Keyboard",
  "ListPlus",
  "Loader2",
  "LocateFixed",
  "Maximize2",
  "Minimize2",
  "Monitor",
  "MoreHorizontal",
  "MoveRight",
  "Network",
  "Palette",
  "PanelBottomClose",
  "PanelBottomOpen",
  "PanelLeftClose",
  "PanelLeftOpen",
  "PanelRightClose",
  "PanelRightOpen",
  "Pencil",
  "Plus",
  "RefreshCw",
  "RotateCcw",
  "Search",
  "Send",
  "Server",
  "Settings",
  "Settings2",
  "Shield",
  "Terminal",
  "Trash2",
  "TriangleAlert",
  "Upload",
  "X",
  "XCircle",
  "Zap",
];

function variables(body) {
  return Object.fromEntries(
    [...body.matchAll(/--([\w-]+):\s*([^;]+);/g)].map(([, name, value]) => [name, value.trim()]),
  );
}

function paletteRules(css) {
  const rules = { light: {}, dark: {}, darkDefault: null };
  for (const [, selectorText, body] of css.matchAll(/([^{}]+)\{([^{}]+)\}/g)) {
    const declarations = variables(body);
    for (const part of selectorText.replace(/\/\*[\s\S]*?\*\//g, "").split(",")) {
      const selector = part.trim();
      const light = selector.match(/^\[data-color-palette="([\w-]+)"\]$/);
      const dark = selector.match(/^\.dark\[data-color-palette="([\w-]+)"\]$/);
      if (light) rules.light[light[1]] = declarations;
      else if (dark) rules.dark[dark[1]] = declarations;
      else if (selector === ".dark") rules.darkDefault = declarations;
    }
  }
  return rules;
}

function rootVariables(css) {
  const block = css.match(/(^|\})\s*:root\s*\{([^{}]+)\}/);
  if (!block) throw new Error("tokens.css has no :root block");
  return variables(block[2]);
}

function surfaceTokens(values) {
  const resolve = (value) => {
    const reference = value.match(/^var\(--([\w-]+)\)$/);
    return reference && values[reference[1]] !== undefined ? resolve(values[reference[1]]) : value;
  };
  return Object.fromEntries(
    TOKENS.map((token) => {
      if (values[token] === undefined) throw new Error(`Missing palette token: ${token}`);
      return [token, resolve(values[token])];
    }),
  );
}

function appearance() {
  const rules = paletteRules(readFileSync(join(repo, "src/styles/palettes.css"), "utf8"));
  const base = rootVariables(readFileSync(join(repo, "src/styles/tokens.css"), "utf8"));
  const palettes = {};
  for (const [name, terminalTheme] of Object.entries(PALETTE_TERMINAL_THEMES)) {
    const light = { ...base, ...rules.light[name] };
    const dark = { ...light, ...(rules.dark[name] ?? rules.darkDefault) };
    palettes[name] = { light: surfaceTokens(light), dark: surfaceTokens(dark), terminal: terminalTheme };
  }
  return { palettes, terminalThemes };
}

function iconSvg(name) {
  const component = lucide[name];
  if (!component) throw new Error(`Unknown lucide-react icon: ${name}`);
  const { iconNode, className } = component.render({}, null).props;
  const children = iconNode
    .map(([tag, attributes]) => {
      const rendered = Object.entries(attributes)
        .filter(([key]) => key !== "key")
        .map(([key, value]) => ` ${key}="${value}"`)
        .join("");
      return `<${tag}${rendered}></${tag}>`;
    })
    .join("");
  return (
    `<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" ` +
    `stroke="black" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" ` +
    `class="lucide ${className}" aria-hidden="true">${children}</svg>\n`
  );
}

function writeIcons() {
  const directory = join(destination, "ChromeIcons");
  mkdirSync(directory, { recursive: true });
  const expected = new Set(ICONS.map((name) => `${name}.svg`));
  for (const file of readdirSync(directory)) {
    if (file.endsWith(".svg") && !expected.has(file)) rmSync(join(directory, file));
  }
  for (const name of ICONS) writeFileSync(join(directory, `${name}.svg`), iconSvg(name));
  copyFileSync(join(repo, "node_modules/lucide-react/LICENSE"), join(directory, "LICENSE"));
  return ICONS.length;
}

writeFileSync(join(destination, "Appearance.json"), `${JSON.stringify(appearance(), null, 2)}\n`);
copyFileSync(join(repo, "src-tauri/icons/128x128@2x.png"), join(destination, "AppIcon.png"));
console.log(`Wrote Appearance.json, AppIcon.png and ${writeIcons()} icons.`);
