# skd for macOS

The app uses SwiftUI and AppKit, SwiftTerm for terminal emulation, and the Rust backend through UniFFI.

## Build and run

Use macOS 15 or later, Swift 6.2, a current stable Rust toolchain, and Bun. The first build resolves Cargo and SwiftPM dependencies.

From the repository root, run:

```sh
./native-macos/build.sh --run
```

The signed local build is `native-macos/.build/skd Native.app`. To preserve the app's Local Network identity across rebuilds, use the same Apple-issued signing identity each time. Set `SKD_MACOS_SIGN_IDENTITY` to the identity name or hash from `security find-identity -v -p codesigning` when running the build script. Without that setting, the script uses ad hoc signing for local development.

For a disposable SSH server, run the fixture in a separate terminal:

```sh
./native-macos/.build/rust/debug/skd-native-test-ssh
```

Copy its loopback address and port into the separate Host and Port fields. Use the printed username and password. Compare the SHA-256 fingerprint before confirming the host. The fixture generates a new host key and password each run and starts a separate interactive zsh PTY for each SSH connection. Stop the fixture with Control+C.

Drag a background terminal tab to an edge of the visible terminal to show both sessions side by side or stacked. If the current tab is alone on its page, dragging it to its own edge pairs it with the previously viewed single-pane terminal page. Press Escape before dropping to cancel.

Press `Cmd+\` or `Ctrl+\` to split the active terminal to the right. Add Shift to split downward. The new pane gets focus and opens an independent session: a local shell starts in the current directory when the shell reports it, and an SSH pane reuses the original connection settings and follows the usual host-key and authentication prompts. Splitting keeps the original terminal and its running commands. Click a pane or press `Ctrl+1` through `Ctrl+9` to focus it. `Cmd+W` closes the active tab; closing a pane’s last tab collapses that pane.

## Settings and search

Press `Cmd+,` to open Settings in a separate window. Move it next to your terminal to preview colors and transparency. Changes apply immediately and are saved automatically; closing the window with the red close button, Escape, or `Cmd+W` keeps them. Use **Reset Preferences** at the bottom of the sidebar to restore the defaults (with a confirmation prompt). Close-tab and tab-cycling shortcuts can be rebound in the Shortcuts tab.

Press `Cmd+F` in a terminal to open its floating search bar. Return and F3 find the next match. Hold Shift to search backward. Escape closes the bar and clears the selection. F3 still repeats the last submitted search.

## Appearance

Choose **Settings → Terminal → Renderer** to switch between **Metal (GPU Accelerated)** and **Core Graphics (CPU)**. Saving changes the renderer for local and SSH terminals without restarting their sessions. Metal is the default. If it cannot start, the terminal uses Core Graphics and keeps your saved preference for the next launch.

New workspaces start with compact Files and Compose shortcuts below the terminal. The path follows the focused shell when it reports a directory. Choose either shortcut to expand the panel, or use the chevron to reopen the last tool. The app remembers panel visibility and height. Zen mode temporarily hides the connection sidebar and bottom controls without changing those preferences.

New installations use dark Graphite with 60% terminal background opacity over the macOS blur. Existing preferences are preserved. To try these defaults without resetting fonts or other settings, choose Settings → Appearance → Use Graphite Preset. Save to keep the preview or cancel to restore your previous colors.

Under Color Theme, Follow Workspace Palette selects the matching dark terminal theme or VS Code Light in light mode. Choose a named theme to set the terminal colors independently. Allow Transparency and Opacity control the terminal background only. Text and cursor colors stay opaque. Reduce Transparency and Increase Contrast use solid backgrounds.

## Verification

Run the Swift tests on a Mac where the test runner can bind and connect to localhost:

```sh
./native-macos/build.sh --test
```

The tests exercise first-use and changed host keys, incorrect passwords, SSH PTY input and output, resize, EOF, reconnect, pane identity after splits, and SwiftTerm marked-text callbacks. The marked-text test supplies strings through AppKit's text input interface. The following checks need the system input source and a foreground window:

1. Select macOS Pinyin. Run `stty -echo; LC_ALL=C od -An -tx1; stty echo` in the terminal. Compose and select 你好 once, press Return, then Ctrl+D. Expect `e4 bd a0 e5 a5 bd 0a` exactly once. Repeat with Space, number-key selection, cancellation, and Caps Lock switching.
2. Compose in the middle and at the end of an existing line. Observe the candidate popup and the text to the right of the caret. Switch focus during composition and confirm any committed bytes stay in their original pane.
3. Connect a second pane, drag the divider, and run `stty size` in each. Close one pane and send a command in the other.
4. Check light and dark appearances, active and inactive windows, and the macOS Reduce Transparency setting.

## Release builds

Run `./native-macos/build.sh --release` to write a signed DMG for this Mac's architecture under `native-macos/.build/distribution`. The bundled colors and terminal themes live in `Sources/SKDNative/Appearance.json`. The workspace icons and their license live in `Sources/SKDNative/ChromeIcons`.
