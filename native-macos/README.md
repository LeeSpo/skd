# skd Native prototype

The prototype uses SwiftUI and AppKit for the window and SwiftTerm 1.99.6 for the terminal. It links the existing Rust SSH and PTY implementation through UniFFI. Its bundle ID and SSH trust database are independent of the Tauri app. The prototype takes SSH passwords interactively and remembers verified host keys.

## Build and run

Use macOS 15 or later, the Swift 6.2 command-line tools, and the repository's Rust toolchain. The first build resolves Cargo and SwiftPM dependencies.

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

Press `Cmd+\` or `Ctrl+\` to split the active terminal to the right. Add Shift to split downward. The new pane gets focus and opens an independent session: a local shell starts in the current directory when the shell reports it, and an SSH pane reuses the original connection settings and follows the usual host-key and authentication prompts. Splitting keeps the original terminal and its running commands. Click a pane or press `Ctrl+1` through `Ctrl+9` to focus it. `Cmd+W` closes the active tab; closing a pane’s last tab collapses that pane.

## Verification

Run the Swift tests on a Mac where the test runner can bind and connect to localhost:

```sh
./native-macos/build.sh --test
```

The tests exercise first-use and changed host keys, incorrect passwords, SSH PTY input and output, resize, EOF, reconnect, pane identity after splits, and SwiftTerm marked-text callbacks. The marked-text test supplies strings through AppKit's text input interface. The following checks need the system input source and a foreground window:

1. Select macOS Pinyin. Run `stty -echo; LC_ALL=C od -An -tx1; stty echo` in the terminal. Compose and select 你好 once, press Return, then Ctrl+D. Expect `e4 bd a0 e5 a5 bd 0a` exactly once. Repeat with Space, number-key selection, cancellation, and Caps Lock switching.
2. Compose in the middle and at the end of an existing line. Observe the candidate popup and the text to the right of the caret. Switch focus during composition and confirm any committed bytes stay in their original pane.
3. Connect a second pane, drag the divider, and run `stty size` in each. Close one pane and send a command in the other.
4. Compare this window with the current Tauri app at the same size on the same display. Check light and dark appearances, active and inactive material, and the macOS Reduce Transparency setting. The prototype uses AppKit's sidebar material with behind-window blending.

### Apple Silicon acceptance on macOS 15.7.8

The prototype opens in Cupertino Dark to match the installed reference. **Options** switches between Light, Dark, and Auto, with Cupertino and System palettes. The light visual comparison used a separate Tauri build of the same checkout with the bundle identifier `com.spo.skd.visual-reference`.

- The app connected to two concurrent SSH PTYs through the fixture. The initial PTY reported 44 × 123; after a right split, both reported 44 × 61. Focus shortcuts routed separate commands to their respective shells. A nested downward split and a draggable divider were verified in the native window. Closing the second pane restored the remaining terminal to 44 × 123, and switching from Dark to Light kept that SSH session usable.
- With system Pinyin, both Space and numeric candidate selection committed 你好 as `e4 bd a0 e5 a5 bd 0a` in the active PTY. Escape during composition left only the following newline. The focus-change check covers clearing marked text in the previous pane.
- Compared dark mode with the installed Tauri app and Cupertino Light with the reference Tauri app at 1280 × 800. The native workspace uses the same AppKit sidebar material, behind-window blending and window-active state. The sidebar tint, toolbar height, tab height, terminal background and inset window controls follow the Tauri configuration.
- The Dock icon is byte-identical to the installed Tauri icon. The shared chrome icons use the Lucide 0.577.0 SVG paths shipped with the Tauri frontend. The native connection form, available toolbar actions and SwiftTerm glyph rendering still differ.
- The acceptance runner checks light/dark AppKit appearance, titlebar material parameters, icon loading, and opaque colors for Reduce Transparency and Increase Contrast. Physical Caps Lock switching, candidate-popup positioning, and visual checks with the system accessibility switches enabled remain open.
