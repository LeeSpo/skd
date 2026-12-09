# Contributing to skd

Thank you for your interest in contributing to **skd**! skd is a macOS-only lightweight terminal workspace built with React 19 + TypeScript (frontend) and Tauri 2 + Rust (backend), focusing on SSH, local shells, SFTP file management, and host profiles.

---

## Development Setup

### Prerequisites

- **macOS** (Apple Silicon `aarch64` or Intel `x86_64`)
- **Node.js** 22 or newer
- **Bun**
- **Rust** stable toolchain (2021 edition)
- **Tauri 2** platform dependencies for macOS

### Setup & Launch

1. Clone your fork:
   ```bash
   git clone https://github.com/<your-username>/skd.git
   cd skd
   ```

2. Install dependencies:
   ```bash
   bun install
   ```

3. Launch the desktop application in development mode (with Hot Module Replacement):
   ```bash
   bun run tauri dev
   ```

> [!NOTE]
> Running `bun run dev` launches the Vite dev server for the browser frontend only on port `1420`. It lacks Tauri IPC commands, native macOS menu bar integration, and macOS Keychain bridge. Use `bun run tauri dev` for full application development.

---

## Validation & Code Quality

Before submitting a pull request, ensure all linting, type-checking, formatting, and unit tests pass locally.

### Frontend Validation

```bash
# Check code style and rules
bun run lint

# Auto-fix fixable ESLint issues
bun run lint:fix

# Run TypeScript type check without emitting code
bunx tsc --noEmit

# Run unit tests (Vitest)
bun run test

# Build production frontend bundle
bun run build
```

### Rust Backend Validation

```bash
cd src-tauri

# Run Rust unit tests
cargo test

# Check code formatting
cargo fmt --check

# Check Clippy lints
cargo clippy -- -D warnings
```

> [!NOTE]
> There is currently no automated end-to-end (E2E) test suite requiring remote SSH/SFTP servers. Unit tests cover frontend serialization, terminal tab reducer logic, and Rust SSH/connection management.

---

## Version Bumping & Release Process

Version numbers are synchronized across `package.json`, `src-tauri/Cargo.toml`, `src-tauri/Cargo.lock`, and `src-tauri/tauri.conf.json`.

### Version Bumping

Use the automated script to bump versions:

```bash
# Bump patch version: 0.2.0 -> 0.2.1
bun run version:patch

# Bump minor version: 0.2.0 -> 0.3.0
bun run version:minor

# Bump major version: 0.2.0 -> 1.0.0
bun run version:major
```

This script automatically:
1. Updates `package.json`, `Cargo.toml`, `Cargo.lock`, and `tauri.conf.json`.
2. Adds a new section stub to `CHANGELOG.md`.
3. Creates a git commit: `chore: bump version to X.Y.Z`.

Before pushing, edit `CHANGELOG.md` to document the actual changes, then amend the commit (`git commit --amend`).

### Triggering Releases (CI/CD)

1. Create and push a version tag:
   ```bash
   git tag v0.2.0
   git push origin main --tags
   ```

2. GitHub Actions (`release.yml`) will:
   - Validate that tag version matches `package.json`, `Cargo.toml`, and `tauri.conf.json`.
   - Build macOS `.dmg` bundles for both Apple Silicon (`aarch64`) and Intel (`x64`).
   - Generate SHA256 checksums (`SHA256SUMS`).
   - Publish a new GitHub Release with attached `.dmg` assets.

---

## Pull Request Process

1. Fork the repository and create a feature branch off `main`:
   ```bash
   git checkout -b feat/my-new-feature
   ```
2. Write or update unit tests to cover your changes.
3. Run all local validation checks (linting, type checks, Vitest, Rust cargo tests/clippy/fmt).
4. Format your commit messages using Conventional Commits (e.g. `feat:`, `fix:`, `refactor:`, `docs:`, `test:`, `chore:`).
5. Push to your fork and submit a Pull Request to `main`.
6. Provide a clear summary of your changes, motivation, user-visible impact, and verification steps in the PR description.

---

## Reporting Issues

When reporting bugs or requesting features, please open an issue on GitHub and include:

- A concise title and description.
- Reproduction steps.
- Expected vs. actual behavior.
- Your macOS version and CPU architecture (Apple Silicon vs Intel).
- Relevant console logs or Rust terminal outputs.

> [!CAUTION]
> **Security Warning**: NEVER attach private SSH keys, passwords, passphrases, API secrets, or sensitive host information in issue reports or pull requests.

---

## License & Attribution

Contributions are submitted under the project's [MIT License](LICENSE). Upstream R-Shell copyright and attribution details are retained in [NOTICE](NOTICE).
