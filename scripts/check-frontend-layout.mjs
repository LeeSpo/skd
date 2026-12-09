import { readdirSync } from 'node:fs';
import { resolve, relative } from 'node:path';
import { fileURLToPath } from 'node:url';

const source = fileURLToPath(new URL('../src/', import.meta.url));
const entryPoints = new Set(['App.tsx', 'FileViewerWindow.tsx']);
const filename = /^[a-z0-9]+(?:-[a-z0-9]+)*(?:\.d|(?:\.property)?\.test)?\.tsx?$/;
const errors = [];

for (const entry of readdirSync(source, { recursive: true, withFileTypes: true })) {
  if (!entry.isFile() || !/\.tsx?$/.test(entry.name)) continue;
  const path = relative(source, resolve(entry.parentPath, entry.name));
  if (!filename.test(entry.name) && !entryPoints.has(path)) {
    errors.push(`${path}: use a kebab-case TypeScript filename`);
  }
  if (/\.test\.tsx?$/.test(entry.name) && !path.split('/').includes('__tests__')) {
    errors.push(`${path}: place frontend tests under __tests__`);
  }
}

if (errors.length) {
  console.error(errors.sort().join('\n'));
  process.exitCode = 1;
}
