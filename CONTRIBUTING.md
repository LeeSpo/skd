# Contributing to skd

skd is a terminal workspace for macOS. The desktop app uses SwiftUI and AppKit, and connects to the Rust backend through UniFFI.

## Development setup

Use macOS 15 or later on Apple Silicon or Intel, Swift 6.2 from Xcode 26.2 or the corresponding Command Line Tools, a current stable Rust toolchain, and Bun.

From the repository root, launch a development build:

```sh
./native-macos/build.sh --run
```

## Validation

```sh
./native-macos/build.sh --test
cargo test --locked --manifest-path rust-core/Cargo.toml --features native-bindgen
cargo clippy --locked --manifest-path rust-core/Cargo.toml --all-targets --features native-bindgen -- -D warnings
cargo fmt --manifest-path rust-core/Cargo.toml --check
```

The Swift checks use AppKit and temporary SSH, SFTP, and FTP services over localhost. See [native macOS development](native-macos/README.md) for the disposable fixture and interactive checks.

## Versioning and releases

`rust-core/Cargo.toml` contains the release version. The release build derives app metadata and the DMG filename from it.

```sh
bun scripts/bump-version.mjs patch
bun scripts/check-version.mjs
./native-macos/build.sh --release
```

The bump script accepts `patch`, `minor`, or `major`. It updates the Cargo manifest, lockfile and changelog, then creates a commit unless you pass `--no-commit`. Replace the changelog placeholders with the actual changes before pushing.

Push a matching `vX.Y.Z` tag to trigger the release workflow. GitHub Actions builds and verifies the Apple Silicon and Intel DMGs and publishes both with `SHA256SUMS`.

## Pull requests

1. Fork the repository and create a feature branch off `main`.
2. Add or update tests where they cover a change in behavior.
3. Run the applicable Swift and Rust checks.
4. Format commit messages using Conventional Commits, such as `feat:`, `fix:`, and `refactor:`.
5. Push to your fork and submit a pull request to `main`. Describe the change, motivation, user-facing impact and verification.

## Reporting issues

- Include a concise title, reproduction steps, and expected and observed behavior.
- Include your macOS version, CPU architecture and relevant logs.
- Remove private keys, passwords, passphrases, API secrets and sensitive host information from issues and pull requests.

## License and attribution

Contributions are submitted under the [MIT License](LICENSE). Upstream R-Shell copyright and attribution are retained in [NOTICE](NOTICE).
