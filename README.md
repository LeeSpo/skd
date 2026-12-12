<p align="center">
  <img src="icon.png" width="96" alt="skd icon" />
</p>

<h1 align="center">skd</h1>

<p align="center">
  A lightweight macOS workspace for SSH terminals, local shells, and remote file work.
</p>

<p align="center">
  <a href="https://github.com/LeeSpo/skd/actions/workflows/ci.yml"><img src="https://github.com/LeeSpo/skd/actions/workflows/ci.yml/badge.svg" alt="CI status" /></a>
  <a href="https://github.com/LeeSpo/skd/releases/latest"><img src="https://img.shields.io/github/v/release/LeeSpo/skd?display_name=tag&sort=semver" alt="Latest release" /></a>
  <img src="https://img.shields.io/badge/platform-macOS-black?logo=apple" alt="macOS only" />
  <a href="LICENSE"><img src="https://img.shields.io/github/license/LeeSpo/skd" alt="MIT License" /></a>
</p>

> [!WARNING]
> The Swift app requires macOS 15 or later, runs in English, and can connect to SSH hosts running any operating system.

## Overview

skd brings interactive SSH sessions, local shells, SFTP file management, and saved connection profiles into a single desktop workspace. It is intended for people who regularly move between terminal work and remote files and prefer a lightweight native macOS application over a browser-based console.

## Highlights

- **Terminal workspace** — Run local shells and interactive SSH PTY sessions in tab groups. Split panes, move tabs between groups, search terminal output, and drag files or folders into a terminal with POSIX-safe path escaping. Drop folders onto the skd app icon to open a local terminal in each folder.
- **SSH connections** — Connect with passwords, private keys, or keyboard-interactive authentication, with configurable keepalive and connection timeouts. Connections go directly to the target host.
- **Host-key verification** — Unknown SSH host keys are presented for an explicit trust decision and are saved in skd's own `known_hosts` store.
- **File work** — Browse local and remote directories side by side, transfer files or directories through a streaming transfer queue, rename and delete entries, and track progress. Drag local files and folders or regular remote files to Finder to copy them. Use the two panes to download remote folders. The file panel automatically follows supported shell working-directory updates (OSC 7).
- **Connection organization** — Keep non-secret connection profiles in a folder-based sidebar. Passwords, private-key content, and passphrases are stored through the macOS Keychain.
- **Port forwarding** — Create OpenSSH-style local forwards, save bookmarks, test remote targets, and see listener/target health.
- **Useful extras** — Edit supported remote text files, choose terminal and application themes, and add optional remote system-monitor panels.
- **Compatibility** — Standalone SFTP is supported. FTP and FTPS remain available for compatibility, but they are not the primary focus of the project.

### Key shortcuts

| Shortcut | Action |
| --- | --- |
| `⌃B` (`Ctrl+B`) | Toggle connection manager sidebar when focus is outside terminal input and text fields |
| `⌃J` (`Ctrl+J`) | Toggle integrated file browser panel when focus is outside terminal input and text fields |
| `⌃M` (`Ctrl+M`) | Toggle remote system monitor panel when focus is outside terminal input and text fields |
| `⌃Z` (`Ctrl+Z`) | Toggle Zen mode (hide all sidebars and panels) when focus is outside terminal input and text fields |
| `⌘\` / `⌘⇧\` (also `Ctrl+\` / `Ctrl+Shift+\`) | Split terminal pane right / down |
| `⌘W` | Close active terminal tab or split pane |
| `⌥ Drag` | Option-drag text selection (bypasses mouse reporting in `htop`, `tmux`, etc.) |

Split shortcuts work with focus in the terminal or elsewhere in the workspace, except ordinary text fields.

## Download and install

Download the appropriate DMG from the [latest GitHub Release](https://github.com/LeeSpo/skd/releases/latest):

| Your Mac                 | Release asset                 |
| ------------------------ | ----------------------------- |
| Apple Silicon (M-series) | `skd_<version>_aarch64.dmg` |
| Intel                    | `skd_<version>_x64.dmg`     |

1. Open the DMG and move `skd.app` to `/Applications`.
2. Open the app from `/Applications`.
3. Each release includes `SHA256SUMS`; verify the checksum when you need to validate a download.

> [!NOTE]
> Release builds are ad-hoc signed and are **not currently notarized by Apple**. macOS may block the first launch. After attempting to open the app, use **System Settings → Privacy & Security → Open Anyway** for a DMG obtained from this repository's official Release page.
>
> If macOS warns that the app is damaged or cannot verify the developer, you can clear the quarantine attribute via Terminal:
> ```bash
> xattr -cr /Applications/skd.app
> ```
> Do not bypass a security warning for an unverified download.

### Upgrading from the Tauri release

On an initial launch with a new Swift connection library, skd imports connection profiles, folders and port-forward bookmarks from the old app and uses their existing Keychain credentials. Existing Swift libraries take precedence, including empty ones. Trusted SSH host keys are imported too, and a key you already confirmed or replaced in skd is never overwritten. Recreate the preferences you used in the old app.

## Security and data handling

- Connection profiles and layout preferences stay on the local machine. Secret fields are kept separately in the macOS Keychain rather than exported with connection profiles.
- skd maintains its own application-specific `known_hosts` store; it does not use `~/.ssh/known_hosts`. Verify a new host fingerprint through an independent channel before trusting it.
- Deleting a local file or folder from skd moves it to the Trash after confirmation, so you can restore it from Finder.
- skd is not a replacement for a managed credential vault, endpoint security controls, or an audited enterprise SSH solution. Review the code and release checksums before using it with sensitive infrastructure.
- Never include passwords, private keys, passphrases, hostnames, or other secrets in GitHub issues or pull requests.

## Development

### Requirements

- macOS 15 or later (Apple Silicon or Intel)
- Swift 6.2 through Xcode 26.2 or the corresponding Command Line Tools
- Bun
- Current stable Rust (at least 1.89, as required by the locked dependencies)

```bash
git clone https://github.com/LeeSpo/skd.git
cd skd
./native-macos/build.sh --run
```

See [native macOS development](native-macos/README.md) for the SSH fixture and manual checks.

### Validate and build

```bash
./native-macos/build.sh --test
cargo test --locked --manifest-path rust-core/Cargo.toml --features native-bindgen
cargo clippy --locked --manifest-path rust-core/Cargo.toml --all-targets --features native-bindgen -- -D warnings
cargo fmt --manifest-path rust-core/Cargo.toml --check
./native-macos/build.sh --release
```

The release command writes a DMG for the host architecture under `native-macos/.build/distribution`. GitHub Actions builds and verifies both architectures and publishes their checksums when a `v*` tag is pushed. See the [changelog](CHANGELOG.md) for release history.

## Built with

- SwiftUI and AppKit for the macOS workspace
- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) for terminal emulation
- [Rust](https://www.rust-lang.org/), [Tokio](https://tokio.rs/), and UniFFI for the backend bridge
- [`russh`](https://github.com/Eugeny/russh) and `russh-sftp` for SSH and SFTP
- [CodeEditSourceEditor](https://github.com/CodeEditApp/CodeEditSourceEditor) for the remote text editor

## Contributing

Bug reports, feature requests, and pull requests are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md) for setup, validation, coding conventions, and reporting guidance. Before filing an issue, remove all credentials and sensitive host details.

## Acknowledgements

skd began as a fork of [R-Shell](https://github.com/GOODBOY008/r-shell) by GOODBOY008. The upstream project is MIT licensed; its copyright and attribution are retained in [NOTICE](NOTICE).

## License

skd is released under the [MIT License](LICENSE).
