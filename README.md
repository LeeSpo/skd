<p align="center">
  <img src="icon.png" width="96" alt="skd icon" />
</p>

<h1 align="center">skd</h1>

<p align="center">
  A lightweight native macOS workspace for SSH terminals, local shells, remote files, monitoring, and logs.
</p>

<p align="center">
  <a href="https://github.com/LeeSpo/skd/actions/workflows/ci.yml"><img src="https://github.com/LeeSpo/skd/actions/workflows/ci.yml/badge.svg" alt="CI status" /></a>
  <a href="https://github.com/LeeSpo/skd/releases/latest"><img src="https://img.shields.io/github/v/release/LeeSpo/skd?display_name=tag&sort=semver" alt="Latest release" /></a>
  <img src="https://img.shields.io/badge/platform-macOS%2015%2B-black?logo=apple" alt="macOS 15 or later" />
  <a href="LICENSE"><img src="https://img.shields.io/github/license/LeeSpo/skd" alt="MIT License" /></a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/workspace-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="docs/images/workspace-light.png" />
  <img alt="skd workspace" src="docs/images/workspace-dark.png" />
</picture>

## Overview

**skd** is a native macOS app built with SwiftUI, AppKit, and a Rust backend (via UniFFI). It brings interactive SSH sessions, local shells, SFTP/FTP file management, folder synchronization, port forwarding, and remote system monitoring together in one fast, quiet desktop workspace.

## Features

- **Terminal workspace** — Run local shells (`$SHELL`) and SSH PTY sessions in tab groups. Split panes right or down, drag tabs to pair sessions side by side, search output (`⌘F`), drop files or folders from Finder with shell escaping, and switch between Metal (GPU) and Core Graphics (CPU) rendering.
- **Connections & security** — Save `SSH`, `SFTP`, and `FTP`/`FTPS` profiles in folders. Supports password, public key, and keyboard-interactive authentication. Secrets stay in the macOS Keychain, and SSH host keys are verified explicitly against an isolated `known_hosts` store.
- **Files, transfers & sync** — Browse local or remote directories in the terminal-following **Files** drawer or a dual-pane file view. Stream uploads/downloads with progress and ETA, drag remote files straight to Finder, compare and synchronize folders (`⇧⌘S`), and edit remote text files in a native editor with syntax highlighting.
- **Compose, monitor & logs** — Draft multi-line commands offline in the **Compose** drawer before sending (`⌃⏎` / `⌘⏎`), inspect host CPU, memory, disk, GPU, network, and SSH latency in **System Monitor**, or tail and filter remote logs in **Log Monitor**.
- **Port forwarding** — Manage local SSH port forwards with saved bookmarks, auto-start on connect, and target health checks.
- **Customizable appearance** — Auto/Light/Dark mode, 5 workspace palettes, 12 terminal themes, adjustable background opacity/blur and wallpaper, Zen mode (`⌃Z`), and rebindable tab shortcuts.

## Keyboard Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘,` | Open Settings |
| `⌘N` / `⇧⌘L` | New Connection / New Local Terminal |
| `⌃B` or `⌘B` | Toggle connection sidebar * |
| `⌃J` or `⌘J` | Toggle bottom panel (Files / Compose) * |
| `⌃Z` or `⌘Z` | Toggle Zen mode * |
| `⌘\` / `⌘⇧\` (or `Ctrl+\` / `Ctrl+Shift+\`) | Split pane right / down |
| `⌃1`–`⌃9` or `⌘1`–`⌘9` | Focus pane 1–9 |
| `⌘W` | Close active tab or pane |
| `⌃Tab` / `⌃⇧Tab` | Next / previous tab |
| `⌘F`, `F3` / `⇧F3` | Find in terminal / repeat forward or backward |
| `F5` | Reconnect active terminal |
| `⇧⌘S` | Synchronize folders (dual-pane file view) |
| `⌃⏎` or `⌘⏎` | Send Compose draft to terminal |
| `⌥ Drag` | Select text, bypassing mouse reporting |

<sub>\* Sidebar, bottom-panel, and Zen toggles only trigger when focus is outside the terminal and text inputs so they never interfere with your shell.</sub>

## Installation

Download the DMG for your Mac from the [latest GitHub Release](https://github.com/LeeSpo/skd/releases/latest):

| Architecture | Asset |
| --- | --- |
| Apple Silicon (M-series) | `skd_<version>_aarch64.dmg` |
| Intel | `skd_<version>_x64.dmg` |

1. Open the DMG and drag `skd.app` into `/Applications`.
2. Launch **skd** from `/Applications`.

> [!NOTE]
> Release builds are ad-hoc signed and not notarized by Apple. If macOS blocks the first launch, open **System Settings → Privacy & Security → Open Anyway**, or run `xattr -cr /Applications/skd.app` for an official release downloaded from this repository.

## Development

### Requirements

- macOS 15 or later (Apple Silicon or Intel)
- Swift 6.2 (Xcode 26.2 or matching Command Line Tools)
- Rust (stable, `>= 1.89`)
- Bun

### Build & Run

```bash
git clone https://github.com/LeeSpo/skd.git
cd skd
./native-macos/build.sh --run
```

### Test & Lint

```bash
./native-macos/build.sh --test
cargo test --locked --manifest-path rust-core/Cargo.toml --features native-bindgen
cargo clippy --locked --manifest-path rust-core/Cargo.toml --all-targets --features native-bindgen -- -D warnings
cargo fmt --manifest-path rust-core/Cargo.toml --check
```

For disposable SSH test fixtures, manual verification steps, and release DMG builds, see [native-macos/README.md](native-macos/README.md) and [CONTRIBUTING.md](CONTRIBUTING.md).

### Project Structure

```text
native-macos/   SwiftUI/AppKit macOS app, CodeEdit bridge, tests, and build script
rust-core/      Rust backend (SSH/SFTP, FTP, PTY shells, transfers, monitoring)
scripts/        Version management and DMG verification scripts
```

## Built With

- SwiftUI & AppKit
- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) — terminal emulation
- [CodeEditSourceEditor](https://github.com/CodeEditApp/CodeEditSourceEditor) — remote text editor
- [Rust](https://www.rust-lang.org/), [Tokio](https://tokio.rs/), and UniFFI — backend core and Swift bindings
- [`russh`](https://github.com/Eugeny/russh) & `russh-sftp` — SSH and SFTP
- `suppaftp` & `portable-pty` — FTP/FTPS and local PTY shells

## Contributing

Bug reports, feature requests, and pull requests are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md) before submitting a PR, and make sure to strip any credentials or sensitive host details from issue reports.

## Acknowledgements

skd began as a fork of [R-Shell](https://github.com/GOODBOY008/r-shell) by GOODBOY008. The upstream MIT license and attribution are preserved in [NOTICE](NOTICE).

## License

Released under the [MIT License](LICENSE).
