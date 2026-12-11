#!/usr/bin/env bun

/**
 * skd release version bump
 */

import fs from 'fs';
import path from 'path';
import { execSync } from 'child_process';
import readline from 'readline';

const colors = {
  red: '\x1b[31m',
  green: '\x1b[32m',
  yellow: '\x1b[33m',
  blue: '\x1b[34m',
  reset: '\x1b[0m'
};

const log = {
  info: (msg) => console.log(`${colors.blue}${msg}${colors.reset}`),
  success: (msg) => console.log(`${colors.green}${msg}${colors.reset}`),
  warn: (msg) => console.log(`${colors.yellow}${msg}${colors.reset}`),
  error: (msg) => console.log(`${colors.red}${msg}${colors.reset}`)
};

// Parse arguments
const args = process.argv.slice(2);
if (args.includes('--help') || args.includes('-h')) {
  console.log('Usage: bun scripts/bump-version.mjs [patch|minor|major] [--no-commit] [--skip-changelog]');
  console.log('Synchronizes the Rust package version and lockfile.');
  console.log('Prompts before applying the bump. Defaults to patch.');
  console.log('--no-commit       Update files without creating a commit.');
  console.log('--skip-changelog  Leave CHANGELOG.md unchanged.');
  process.exit(0);
}
const bumpType = args.find((argument) => !argument.startsWith('--')) ?? 'patch';
const noCommit = args.includes('--no-commit');
const skipChangelog = args.includes('--skip-changelog');

// Validate bump type
if (!['major', 'minor', 'patch'].includes(bumpType)) {
  log.error(`Error: Invalid bump type '${bumpType}'. Use: major, minor, or patch`);
  process.exit(1);
}

// File paths
const rootDir = process.cwd();
const cargoTomlPath = path.join(rootDir, 'rust-core', 'Cargo.toml');
const cargoLockPath = path.join(rootDir, 'rust-core', 'Cargo.lock');
const changelogPath = path.join(rootDir, 'CHANGELOG.md');

// Read current version
const cargoToml = fs.readFileSync(cargoTomlPath, 'utf8');
const cargoLock = fs.readFileSync(cargoLockPath, 'utf8');
const { name, version: currentVersion } = Bun.TOML.parse(cargoToml).package;
const lockEntries = cargoLock.split(/(?=^\[\[package\]\]$)/m);
const rootEntry = lockEntries.findIndex((entry) => {
  if (!entry.startsWith('[[package]]')) return false;
  const [pkg] = Bun.TOML.parse(entry).package;
  return pkg.name === name && pkg.source === undefined;
});
if (rootEntry === -1 || Bun.TOML.parse(lockEntries[rootEntry]).package[0].version !== currentVersion) {
  log.error('Cargo.toml and Cargo.lock versions differ.');
  process.exit(1);
}

log.info(`Current version: ${currentVersion}`);

// Calculate new version
const [major, minor, patch] = currentVersion.split(/[-+]/, 1)[0].split('.').map(Number);
let newVersion;

switch (bumpType) {
  case 'major':
    newVersion = `${major + 1}.0.0`;
    break;
  case 'minor':
    newVersion = `${major}.${minor + 1}.0`;
    break;
  case 'patch':
    newVersion = `${major}.${minor}.${patch + 1}`;
    break;
}

log.success(`New version: ${newVersion}`);

// Prompt for confirmation
const rl = readline.createInterface({
  input: process.stdin,
  output: process.stdout
});

rl.question(`Bump version from ${currentVersion} to ${newVersion}? (y/n) `, (answer) => {
  if (answer.toLowerCase() !== 'y') {
    log.warn('Version bump cancelled');
    rl.close();
    process.exit(0);
  }

  rl.close();
  performBump();
});

function performBump() {
  try {
    const versionLine = /^version = ".*"$/m;
    const replacement = `version = "${newVersion}"`;
    lockEntries[rootEntry] = lockEntries[rootEntry].replace(versionLine, replacement);
    fs.writeFileSync(cargoTomlPath, cargoToml.replace(versionLine, replacement));
    fs.writeFileSync(cargoLockPath, lockEntries.join(''));

    // Update CHANGELOG.md
    if (!skipChangelog) {
      log.info('Updating CHANGELOG.md...');
      const today = new Date().toISOString().split('T')[0];
      let changelog = fs.readFileSync(changelogPath, 'utf8');

      const newSection = `
## [${newVersion}] - ${today}

### Added

- _Add new features here_

### Changed

- _Add changes here_

### Fixed

- _Add bug fixes here_
`;

      // Insert immediately after the Unreleased heading.
      changelog = changelog.replace(
        /(## \[Unreleased\]\n)/,
        `$1${newSection}\n`
      );

      fs.writeFileSync(changelogPath, changelog);
      log.warn('⚠️  Please update CHANGELOG.md with actual changes before committing');
    }

    // Create git commit
    if (!noCommit) {
      log.info('Creating git commit...');
      
      execSync('git add rust-core/Cargo.toml rust-core/Cargo.lock');
      
      if (!skipChangelog) {
        execSync('git add CHANGELOG.md');
      }

      execSync(`git commit -m "chore: bump version to ${newVersion}"`);

      log.success(`✓ Version bumped to ${newVersion} and committed`);
      log.warn('Don\'t forget to:');
      console.log('  1. Update CHANGELOG.md with actual changes');
      console.log('  2. Run: git commit --amend (if needed)');
      console.log(`  3. Create a git tag: git tag v${newVersion}`);
      console.log('  4. Push changes: git push && git push --tags');
    } else {
      log.success(`✓ Version bumped to ${newVersion}`);
      log.warn('Files modified (not committed):');
      console.log('  - rust-core/Cargo.toml');
      console.log('  - rust-core/Cargo.lock');
      if (!skipChangelog) {
        console.log('  - CHANGELOG.md');
      }
    }
  } catch (error) {
    log.error(`Error during version bump: ${error.message}`);
    process.exit(1);
  }
}
