import { readFileSync } from 'node:fs';

function read(path) {
  return readFileSync(new URL(`../${path}`, import.meta.url), 'utf8');
}

const frontend = JSON.parse(read('package.json'));
const tauri = JSON.parse(read('src-tauri/tauri.conf.json'));
const cargo = Bun.TOML.parse(read('src-tauri/Cargo.toml')).package;
const lock = Bun.TOML.parse(read('src-tauri/Cargo.lock')).package;
const lockedVersion = lock.find((entry) => entry.name === cargo.name && entry.source === undefined)?.version;
const expected = process.argv[2] ?? frontend.version;

for (const [path, version] of [
  ['package.json', frontend.version],
  ['src-tauri/tauri.conf.json', tauri.version],
  ['src-tauri/Cargo.toml', cargo.version],
  ['src-tauri/Cargo.lock', lockedVersion],
]) {
  if (!expected || version !== expected) {
    console.error(`${path}: expected version ${expected}, found ${version ?? 'none'}`);
    process.exitCode = 1;
  }
}
