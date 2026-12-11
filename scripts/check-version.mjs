import { readFileSync } from 'node:fs';

function read(path) {
  return readFileSync(new URL(`../${path}`, import.meta.url), 'utf8');
}

const cargo = Bun.TOML.parse(read('rust-core/Cargo.toml')).package;
const lock = Bun.TOML.parse(read('rust-core/Cargo.lock')).package;
const lockedVersion = lock.find((entry) => entry.name === cargo.name && entry.source === undefined)?.version;
const requested = process.argv[2];
const expected = requested === '--print' ? cargo.version : requested ?? cargo.version;
const versionPattern = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/;

for (const [path, version] of [
  ['rust-core/Cargo.toml', cargo.version],
  ['rust-core/Cargo.lock', lockedVersion],
]) {
  if (!versionPattern.test(expected) || version !== expected) {
    console.error(`${path}: expected version ${expected}, found ${version ?? 'none'}`);
    process.exitCode = 1;
  }
}
if (requested === '--print' && !process.exitCode) console.log(cargo.version);
