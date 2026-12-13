# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [2.0.0-rc.1] - 2026-12-13

### Changed

- The macOS app now uses SwiftUI, AppKit and SwiftTerm. Download the DMG for Apple Silicon or Intel on macOS 15 or later.
- A new Swift connection library imports saved connections, folders, port-forward bookmarks and trusted SSH host keys from the previous release and reuses their Keychain credentials. Existing Swift libraries take precedence, and a host key already confirmed in skd is kept. Recreate the preferences you used in the previous release.
- **Check for Updates** compares the installed version against the latest GitHub release and shows its release notes, with a link to the release page.

## [1.3.0] - 2026-12-09

### Added

- **Installed Monospace Fonts**: Editor and terminal appearance settings now list the monospace fonts installed on this Mac instead of a fixed Menlo/Monaco/Courier preset list. The editor and terminal keep independent font choices, earlier fixed-font selections are migrated automatically, and a saved font that is no longer installed falls back to the system multilingual font.
- **Local Terminal Tabs from Dropped Folders**: Dropping a folder onto the workspace (or opening it with skd) now opens a local terminal tab rooted at that folder.

### Fixed

- **Floating Surface Materials**: Menus, command menus and sheets now use an opaque surface until the native macOS material is available, instead of always applying backdrop blur.
- **Stale Terminal Session Restoration**: Removed restoration of stale terminal sessions, so reopened workspaces no longer resurrect outdated session state.


## [1.2.1] - 2026-11-21

### Fixed

- Terminal copy and paste now use the native macOS clipboard. Remote applications can copy text through OSC 52, and pasting from the terminal context menu avoids the WebKit confirmation prompt.
- Switching out of macOS Pinyin composition with Caps Lock preserves the typed letters without adding spaces between syllables.
- Splitting a pane that contains a single terminal tab leaves the original pane open for another session.
- Improved double-click text selection and corrected the insertion marker when dragging workspace tabs.
- When an SSH server presents a different host key, the trust dialog shows both fingerprints and lets you reconnect after explicitly trusting the new key.


## [1.2.0] - 2026-10-29

### Added

- **Workspace Tab Drag-and-Drop Reordering**: Added pointer-based drag-and-drop reordering for workspace tabs, allowing users to intuitively organize active terminal sessions across the tab bar.
- **FTP and SFTP Connection Progress & Cancellation**: Implemented granular connection lifecycle tracking with real-time stage updates (`Connecting`, `Authenticating`, `Listing`, `Ready`), along with backend `CancellationToken` support that enables users to immediately cancel in-flight or unresponsive remote connections.
- **Connection Manager Drag-and-Drop Organization**: Added smooth drag-and-drop reordering for saved connection rows and folders in the connection manager sidebar, complete with drop placement indicators, container edge auto-scrolling, and `Escape` key cancellation.

### Changed

- **Lightweight System Monitor & Bundle Optimization**: Replaced the heavy `recharts` library with custom SVG trend charts (`MonitorTrend`), significantly reducing application bundle size and resource overhead while delivering smoother real-time metric rendering across all system monitor panels.
- **Synchronous Terminal Resize Measurement**: Re-architected `PtyTerminal` and `GridRenderer` layout measurements to synchronously compute dimensions across tab switches and window resizing, eliminating layout flickers and buffer reflow latency.
- **Decoupled File Connection Management**: Extracted file transfer connection lifecycle and diagnostic state management from `App.tsx` into a dedicated `useFileConnections` hook, improving codebase modularity and testability.


## [1.1.0] - 2026-10-08

### Added

- **Dedicated Appearance Settings Tab**: Consolidated workspace palettes, terminal color schemes, custom terminal background images, and editor themes into a dedicated "Appearance" preferences panel, cleanly separating visual customization from terminal behavioral and font metrics settings.
- **Live Terminal Appearance Preview**: Added an interactive preview panel within appearance settings displaying real-time feedback for theme colors, container transparency, opacity levels, and background image/blur adjustments before saving.

### Changed

- **Unified Command & Context Menus**: Standardized context menus and dropdown menus with a unified `.command-menu-surface` design, utilizing macOS Sequoia-inspired denser vibrancy tokens (`--material-command-menu`), consistent primary selection styling across mouse and keyboard navigation, and refined destructive item and shortcut styling.
- **Floating Surface Motion & Transitions**: Added subtle opacity enter and exit transitions for floating surfaces (`surface-enter` 150ms / 100ms for dialogs and modal scrims; 100ms / 75ms for menus, submenus, popovers, selects, and tooltips), fully respecting macOS `prefers-reduced-motion` settings.
- **Dialog Presence & Lifecycle Management**: Introduced `useDialogPresence` to keep transient dialogs (such as Connection Dialog and Port Forward Dialog) mounted through Radix exit animations and focus restoration cycles, cleanly unmounting and resetting form state upon subsequent reopenings.
- **Modular Stylesheet Architecture**: Decomposed the monolithic `globals.css` into modular domain-specific stylesheets (`tokens.css`, `base.css`, `palettes.css`, `controls.css`, `dialogs.css`, `file-browser.css`, `inspector.css`, `terminal.css`, `workspace.css`, `motion.css`, `accessibility.css`), simplifying CSS maintenance and component styling tokens.
- **SFTP Transfer Pipelines**: Reused the single-connection READ/WRITE pipelines from R-Shell PR #187 in the shared transfer queue. Requests respect server limits and bounded memory budgets, with short reads repaired without discarding pending requests.
- **SSH Dependencies**: Updated russh to 0.63.3 and russh-sftp to 2.4.0, retaining the existing crypto features and host-key verification. The minimum Rust version is now 1.89.

### Fixed

- **Terminal IME Composition**: Fixed an issue where WebKit emitted an unidentified keydown event (`keyCode: 0`, `key: 'Unidentified'`) during active IME composition (such as CapsLock input method switching in macOS Pinyin IME), preventing duplicate or premature text commits in terminal sessions.
- **SSH Bulk Transfer Integrity**: Included upstream fixes for incompressible data truncation and SSH rekey handling. Transfer completion still requires successful CLOSE and advertised fsync, with bounded cancellation cleanup and partial-file preservation.

## [1.0.0] - 2026-10-04

> **Major Milestone**: Version 1.0.0 marks a complete departure from the upstream fork's web-style interface. The frontend has been rebuilt from scratch specifically for macOS, adhering to Apple Human Interface Guidelines and macOS Sequoia visual design.

### Added

- **Native macOS Sequoia Visual Design**: Rebuilt the frontend from the ground up for macOS, featuring AppKit `NSVisualEffectView` sidebar vibrancy, native traffic-light inset spacing (`hiddenTitle`), and Sequoia material and geometry tokens (`--material-*`, glass filters, hairlines, and 28px/24px control sizes).
- **Native Window Appearance Bridge & System Palette**: Added a Rust-to-AppKit appearance bridge that queries macOS accent colors (`NSColor.controlAccentColor`) and observes `NSSystemColorsDidChangeNotification`. Introduced a dynamic "System" palette (now default) following system light/dark mode and the user's macOS accent color.
- **Titlebar Tab Strip Integration**: Implemented a responsive workspace tab bar that portals single-group terminal tabs directly into the 44px macOS titlebar for a compact Safari/Finder-like layout. When split into multiple groups, tabs gracefully move to 30px per-pane strips while the titlebar displays active session details.
- **Configurable Connection Timeout & Keepalive**: Added UI settings and backend `russh` client configuration for SSH connection timeout, keepalive interval, and maximum keepalive counts.
- **File Browser Column Customization**: Added support for toggling Size and Modified columns in the integrated file browser via an action menu, with column preferences saved across sessions.
- **Real-Time Terminal Theme Accent Sync**: Automatically updates active terminal theme accent colors and re-renders xterm.js sessions when the macOS system accent color changes.
- **Official App Branding**: Refreshed the welcome screen and window chrome with the official skd logo and updated application typography.

### Changed

- **Complete Frontend Architecture Rewrite**: Fully replaced the inherited upstream web-based layout with a native macOS-centric workspace hierarchy, full-height sidebar, and modular panel system.
- **Unified 44px Window Toolbar**: Redesigned the window header into a single macOS toolbar (`WindowToolbar`), integrating session information, panel toggles, new-tab triggers, and window actions.
- **Settings Modal Restructuring**: Redesigned the settings dialog with vertical category navigation, structured macOS form sections, independent content scrolling, and viewport-safe bounds.
- **UI Primitives Tokenization**: Standardized all UI components (dialogs, alert dialogs, dropdowns, context menus, popovers, select menus, tooltips, toasts) around CSS variable tokens for border radii, controls, and glassmorphism styling.
- **File Browser Layout & Navigation**: Overhauled the integrated file browser layout with compact rows, alternating backgrounds, and refined panel controls.
- **Panel & Inspector Geometry**: Refined workspace panel sizing, inspector resizing logic, and borderless pane separation.

### Removed

- **Legacy Web Menu Bar & Status Bar**: Completely eliminated the legacy top menu bar (`menu-bar.tsx`) and bottom status bar (`status-bar.tsx`) in favor of native macOS window chrome and toolbar integration.
- **Proxy Configuration**: Removed unused proxy configuration settings and UI from the SSH connection dialog.
- **Obsolete Fork Code & Test Suites**: Pruned legacy UI components, unused layout logic, and obsolete contract test suites carried over from the original fork.


## [0.3.1] - 2026-10-02

### Added

- **Application-Wide Transfer Queue**: Added a Rust-managed FIFO queue for all file transfers, ensuring serialized execution, cancellation support, and consistent state across native drag-and-drop and webview transfers.
- **Streaming SFTP File Transfers**: Implemented chunk-based streaming for SFTP uploads and downloads, eliminating high memory consumption from buffering entire files and providing real-time progress callbacks.
- **Directory Transfer & Sync Byte Progress**: Added real-time transferred/total byte progress metrics and progress bars to directory transfer and sync dialogs.
- **Terminal Option-Drag Selection**: Added support for Option-drag text selection and copying in terminals even when applications enable mouse reporting mode (DECSET 1003 / SGR).

### Changed

- **Centralized File Transfer Architecture**: Unified transfer handling across the file browser, directory sync, file editor, and native drag-and-drop flows through a shared transfer queue service.

### Security

- **PTY WebSocket Bridge Authentication**: Secured the local WebSocket PTY bridge with an in-memory authentication token and strict Origin header validation to prevent unauthorized local web applications from connecting to terminal sessions.


## [0.3.0] - 2026-09-17

### Added

- **Cupertino Theme**: Added a native macOS-inspired Cupertino theme palette with clean system colors, dark/light variations, and design contract tests.
- **File Browser Search & Collapsible Tree**: Added scoped file search filtering, a collapsible directory tree structure, and an upload action menu to the integrated file browser.
- **Collapsible Connection Details**: Made host connection details collapsible in the sidebar to maximize active file tree space.

### Changed

- **macOS HIG UI Refinements**: Comprehensive visual and ergonomic refresh adhering to Apple Human Interface Guidelines across controls, settings dialog, welcome screen, buttons, inputs, tooltips, and transfer queue.
- **PTY Async I/O Streaming**: Replaced PTY output polling with native async waits in the backend WebSocket server and local shell manager, lowering CPU usage and output latency.
- **Unified Connection Dialog**: Merged authentication and credentials settings into the primary connection tab for a streamlined, single-view configuration flow.
- **New Tab Action Hierarchy**: Reordered the new-tab dropdown to prioritize immediate access to the local shell terminal.
- **Status Bar Layout**: Reorganized status bar components and metrics for a cleaner and more balanced layout.

### Fixed

- **Connection Browser Selection**: Prevented unintended text selection when interacting with and clicking items in the connection list.


## [0.2.5] - 2026-08-22

### Added

- **Move to Trash**: Added native macOS Trash support for local file deletions via the `trash` crate with confirmation dialogs and UI integration.
- **Session Close Confirmation**: Added confirmation prompts when closing terminal tabs, split panes, or the application window while active processes or commands are running.
- **Terminal URL Links**: Added support for detecting and opening URLs directly in the default system browser via click or terminal context menu.
- **Modularized File Context Menu**: Reorganized the file browser context menu into interleaved sections with improved selection handling on right-click.

### Changed

- **Package Manager Migration**: Migrated project package management, CI workflows, and developer scripts from pnpm to Bun.

### Fixed

- **Zsh History Persistence**: Prevented shell integration from overriding the user's `$HISTFILE`, ensuring interactive command history properly persists to the host history file.
- **Public Key & Credential Handling**: Fixed public key store resolution, keychain credential retrieval, and authentication state handling during SSH connection flows.


## [0.2.4] - 2026-08-12

### Added

- **New Tab Menu**: Added searchable recent and saved connection lists, plus quick actions for creating a new connection or local terminal.
- **Local File Moving**: Added native local file and folder drag-and-drop with destination conflict detection and optional overwrite support.
- **Interactive Toasts**: Added clickable, dismissible notifications and a setting to enable or disable notifications.
- **Terminal Selection Cleanup**: Excluded trailing empty buffer rows when selecting terminal content.

### Changed

- **Panel and Tab Chrome**: Standardized panel and tab-bar heights and refreshed the new-tab trigger and active-state styling.
- **File and Connection Browsers**: Improved filename and connection-name truncation so tree items remain within their available width.

### Fixed

- **File Drop Targeting**: Fixed coordinate mapping that could route drops to the wrong panel during cross-panel drag-and-drop.


## [0.2.3] - 2026-07-25

### Added

- **SSH Keyboard-Interactive Authentication**: Added backend support and UI prompt handling for SSH `keyboard-interactive` (2FA / OTP / multi-prompt) authentication flows.
- **Context-Sensitive Window Close & Quit**: Implemented context-aware main window close logic and explicit quit command handling.

### Changed

- **Russh Upgrade**: Upgraded `russh` from 0.44 to 0.62.3 to incorporate current denial-of-service protections while preserving password, private-key, keyboard-interactive, SFTP, port-forwarding, and legacy `ssh-rsa` compatibility.
- **Color Palette & UI System**: Standardized CSS variable color tokens across UI components and added theme validation contract tests.

### Fixed

- **File Browser Navigation**: Fixed an issue where shell CWD integration updates could overwrite manual folder navigation in the integrated file browser.

## [0.2.2] - 2026-07-21

### Added

- **Session-Scoped Shell Integration**: Automatically inject session-scoped Bash and Zsh integration scripts into local and SSH terminal sessions to report current working directory changes (OSC 7 / OSC 633 / OSC 1337) without requiring shell rc file modifications.
- **Terminal File Drag-and-Drop**: Enabled drag-and-drop of OS files and directories directly into active xterm.js terminals with automatic POSIX shell path escaping.
- **GitHub Release Checker**: Replaced native Tauri updater with a custom GitHub releases checker that notifies users of new updates and opens release details in the browser.

### Changed

- **Terminal Drop Zone & Drag Behavior**: Refactored grid renderer and terminal group drop zone overlays for smoother tab drag-and-drop interactions and theme synchronization across split panes.

## [0.2.1] - 2026-07-21

### Added

- **Terminal CWD Tracking**: Added support for shell working directory synchronization via OSC 7 / OSC 633 / OSC 1337 sequences, allowing the integrated file browser to automatically follow terminal navigation.
- **Connection Attempt & Diagnostic Tracking**: Added real-time connection progress tracking and diagnostic reporting modal for SSH connection attempts.

### Changed

- **UI Component Pruning**: Removed unused UI primitives, redundant components, and obsolete dependencies to clean up codebase footprint.

### Fixed

- **Terminal Layout Instance Persistence**: Fixed terminal instances being re-created or losing active state during grid splits and panel layout transitions.
- **Drop Zone Overlay Preview**: Adjusted tab drag drop zone overlay geometry to accurately match half-pane split boundaries.


## [0.2.0] - 2026-07-13

### Added

- **SSH Port Forwarding & Bookmark Management**: Added local SSH port forwarding, bookmark management, health checks, and active connection diagnostics.
- **Theme Palettes & Custom Styling**: Added configurable application color palettes with live preview and persisted settings.
- **Granular Keychain Access**: Added credential-specific storage and recovery for SSH passwords and private-key passphrases.
- **Global Tab Drag-and-Drop State**: Refactored tab drag-and-drop state for smoother tab movement and group splitting.

### Changed

- **Terminal Session Buffer Limit**: Increased the active session output limit from 2 MB to 32 MB.

### Fixed

- Improved WebSocket reconnect reliability, SFTP file-operation errors, and connection lifecycle diagnostics.

## [0.1.2] - 2026-07-07

### Added

- macOS Keychain integration for SSH passwords and private-key passphrases.
- SSH private-key authentication and interactive host-key verification.
- Asynchronous, cancellable SSH connection attempts with progress reporting.
- A local file browser alongside the remote SFTP browser.
- Modular CPU, memory, disk, network, and process monitoring panels.
- A terminal compose pane for drafting and sending commands.
- Automatic connection naming, window-size persistence, and release DMG workflows.

### Changed

- Removed obsolete session-restoration and security-note UI code.
- Replaced file-browser selection polling with callback-based tracking.
- Hid panel actions that do not apply to local shell sessions.

## [0.1.0] - 2026-06-28

### Changed

- Rebranded the application from R-Shell to **skd**.
- Reset the project version to `0.1.0`.
- Rewrote the README for the SSH/SFTP/local-shell product focus.
- Standardized local storage keys on the `skd-*` prefix without migrating old keys.
- Disabled the auto-updater until a project-specific release feed and signing keys are configured.
- Preserved upstream attribution in [LICENSE](LICENSE) and [NOTICE](NOTICE).
