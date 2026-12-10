import AppKit
import SwiftTerm
import SwiftUI

/// `NSF5FunctionKey` (0xF708) from `NSEvent.h`; AppKit menu key equivalents use
/// these private-use scalars for function keys.
package let f5KeyEquivalent = String(UnicodeScalar(UInt16(0xF708))!)

@MainActor
package enum SKDNativeApplication {
    package static func run() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.run()
        withExtendedLifetime(delegate) {}
    }
}

@MainActor
package final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    package let workspace: Workspace
    private var window: WorkspaceWindow?
    private let openFolders = OpenFolders()
    private var isConfirmingTermination = false
    /// Whether `applicationDidFinishLaunching` ran; folders macOS asks the app
    /// to open before that wait in the queue for it.
    private var launched = false

    package init(workspace: Workspace? = nil) {
        self.workspace = workspace ?? Workspace()
        super.init()
    }

    package func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = buildMenu()
        let window = WorkspaceWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.workspace = workspace
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 960, height: 600)
        window.title = "skd Native"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isMovableByWindowBackground = true

        window.installContent(WorkspaceChrome(workspace: workspace))
        workspace.appearance.attach(to: window)
        self.window = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.positionTrafficLights()
        // The prototype keeps its own connection file, so the first launch copies
        // the installed app's saved connections (read-only) to reuse their ids and
        // the Keychain entries that belong to them.
        if workspace.connections.connections.isEmpty {
            workspace.connections.importFromInstalledApp()
        }
        // `useOpenFolders` in `src/lib/use-open-folders.ts` drains the queue on
        // its first read: one local terminal per folder, and a plain one only
        // when nothing else is open.
        let folders = openFolders.takePending()
        for path in folders { workspace.openLocalTerminal(initialDirectory: path) }
        if folders.isEmpty && !workspace.hasAnyTabs { workspace.openLocalTerminal() }
        workspace.focus(groupId: workspace.activeGroup.id)
        NSApp.activate(ignoringOtherApps: true)
        launched = true
    }

    /// `RunEvent::Opened` in `src-tauri/src/lib.rs`: a folder dropped on the
    /// Dock icon or opened from Finder starts a local terminal there.
    package func application(_ application: NSApplication, open urls: [URL]) {
        guard openFolders.enqueue(urls), launched else { return }
        revealWindow()
        for path in openFolders.takePending() {
            workspace.openLocalTerminal(initialDirectory: path)
        }
    }

    /// `notify_main_window` in `src-tauri/src/open_folders.rs`.
    private func revealWindow() {
        NSApp.activate(ignoringOtherApps: true)
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    package func windowDidResize(_ notification: Notification) { window?.positionTrafficLights() }
    package func windowDidBecomeKey(_ notification: Notification) {
        workspace.appearance.isKey = true
        window?.positionTrafficLights()
    }
    package func windowDidResignKey(_ notification: Notification) {
        workspace.appearance.isKey = false
        workspace.cancelTabDrag()
    }
    package func windowDidExitFullScreen(_ notification: Notification) { window?.positionTrafficLights() }

    package func windowShouldClose(_ sender: NSWindow) -> Bool {
        if !workspace.closeActiveTab() { NSApp.terminate(nil) }
        return false
    }

    package func windowWillClose(_ notification: Notification) { workspace.closeAll() }
    package func applicationWillTerminate(_ notification: Notification) {
        workspace.editorWindows.closeAll()
        workspace.closeAll()
    }
    package func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    package func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isConfirmingTermination, !workspace.editorWindows.isSaving else { return .terminateCancel }
        isConfirmingTermination = true
        defer { isConfirmingTermination = false }

        if workspace.editorWindows.hasUnsavedChanges {
            let alert = NSAlert()
            alert.messageText = "Quit with unsaved remote files?"
            alert.informativeText = "Quit will discard edits that have not been saved to the server."
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            alert.addButton(withTitle: "Discard Changes and Quit")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        return workspace.confirmClosingBusySessions(.quit) ? .terminateNow : .terminateCancel
    }

    // MARK: - Menu bar

    /// Mirrors `build_app_menu` in `src-tauri/src/lib.rs`: same submenus, order,
    /// titles and accelerators. Custom items carry the Tauri menu id so the
    /// dispatch below reads like the `menu-action` handler in `src/App.tsx`.
    package func buildMenu() -> NSMenu {
        let main = NSMenu()

        let appMenu = NSMenu(title: "skd Native")
        appMenu.addItem(withTitle: "About skd Native",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let servicesItem = appMenu.addItem(withTitle: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        servicesItem.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide skd Native", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others",
                                         action: #selector(NSApplication.hideOtherApplications(_:)),
                                         keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All",
                        action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit skd Native",
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(submenuItem(appMenu))

        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(action("new_connection", "New Connection...", "n"))
        fileMenu.addItem(action("new_local_terminal", "New Local Terminal", "l", [.command, .shift]))
        fileMenu.addItem(.separator())
        fileMenu.addItem(action("save_connection", "Save Connection", "s"))
        fileMenu.addItem(action("close_connection", "Close", "w"))
        main.addItem(submenuItem(fileMenu))

        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        editMenu.addItem(action("find", "Find...", "f"))
        editMenu.addItem(action("clear_screen", "Clear Screen", "l"))
        main.addItem(submenuItem(editMenu))

        let toolsMenu = NSMenu(title: "Tools")
        toolsMenu.addItem(action("settings", "Options...", ""))
        toolsMenu.addItem(.separator())
        toolsMenu.addItem(action("check_updates", "Check for Updates", ""))
        main.addItem(submenuItem(toolsMenu))

        let connectionMenu = NSMenu(title: "Connection")
        connectionMenu.addItem(action("new_tab", "New Tab", "t"))
        connectionMenu.addItem(action("clone_tab", "Duplicate Tab", "d"))
        connectionMenu.addItem(.separator())
        connectionMenu.addItem(action("next_tab", "Next Tab", ""))
        connectionMenu.addItem(action("prev_tab", "Previous Tab", ""))
        connectionMenu.addItem(.separator())
        connectionMenu.addItem(action("reconnect", "Reconnect", f5KeyEquivalent, []))
        connectionMenu.addItem(action("disconnect", "Disconnect", ""))
        connectionMenu.addItem(.separator())
        connectionMenu.addItem(action("port_forwarding", "Port Forwarding…", ""))
        main.addItem(submenuItem(connectionMenu))

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        let fullScreen = windowMenu.addItem(withTitle: "Enter Full Screen",
                                            action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        NSApp.windowsMenu = windowMenu
        main.addItem(submenuItem(windowMenu))

        return main
    }

    private func submenuItem(_ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem()
        item.submenu = menu
        return item
    }

    private func action(_ id: String, _ title: String, _ key: String,
                        _ modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(performMenuAction(_:)), keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        item.target = self
        item.identifier = NSUserInterfaceItemIdentifier(id)
        return item
    }

    @objc private func performMenuAction(_ sender: NSMenuItem) {
        switch sender.identifier?.rawValue {
        case "new_connection", "new_tab": workspace.newConnection()
        case "new_local_terminal": workspace.openLocalTerminal()
        case "save_connection":
            if let editor = NSApp.keyWindow as? RemoteEditorWindow { editor.save() }
            else { workspace.saveActiveConnection() }
        case "close_connection":
            if let editor = NSApp.keyWindow as? RemoteEditorWindow { editor.performClose(nil) }
            else if !workspace.closeActiveTab() { NSApp.terminate(nil) }
        case "clone_tab": workspace.duplicateActiveTab()
        case "next_tab": workspace.activateAdjacentTab(forward: true, wrapping: false)
        case "prev_tab": workspace.activateAdjacentTab(forward: false, wrapping: false)
        case "find":
            if let editor = NSApp.keyWindow as? RemoteEditorWindow {
                editor.model.findVisible = true
            } else if let files = workspace.activeFilePage {
                files.panel(files.activeSide).browser.searchVisible = true
            } else {
                workspace.activePane?.searchVisible = true
            }
        case "clear_screen": workspace.activePane?.clearScreen()
        case "settings": workspace.settingsOpen = true
        case "port_forwarding": workspace.openPortForwarding()
        case "reconnect":
            if let tab = workspace.activeTab { workspace.reconnectTab(id: tab.id) }
        case "disconnect":
            workspace.activePane?.disconnect()
            workspace.activeFilePage?.disconnect()
        default: break
        }
    }

    package func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let pane = workspace.activePane
        switch item.identifier?.rawValue {
        case "new_connection", "new_tab", "new_local_terminal", "close_connection", "settings":
            return true
        case "save_connection":
            let editor = NSApp.keyWindow as? RemoteEditorWindow
            item.title = editor == nil ? "Save Connection" : "Save File"
            if let editor { return editor.model.canSave }
            return workspace.activeTab.map { !$0.isLocal && $0.request != nil } ?? false
        case "clone_tab":
            return workspace.activeTab.map { $0.isLocal || $0.request != nil } ?? false
        case "next_tab", "prev_tab":
            return workspace.activeGroup.tabs.count > 1
        case "find":
            if let editor = NSApp.keyWindow as? RemoteEditorWindow { return editor.model.hasText }
            if let files = workspace.activeFilePage { return files.panel(files.activeSide).browser.isAttached }
            return pane?.connected == true
        case "clear_screen":
            return pane?.connected == true
        case "port_forwarding":
            return workspace.activePortForwards != nil
        case "reconnect":
            if let files = workspace.activeFilePage { return files.status != .connecting }
            return pane.map { !$0.host.isEmpty && !$0.busy } ?? false
        case "disconnect":
            if let files = workspace.activeFilePage { return files.status != .disconnected }
            return pane.map { $0.connected || $0.busy || $0.fingerprint != nil } ?? false
        default:
            return false
        }
    }
}

@MainActor
package final class WorkspaceWindow: NSWindow {
    package weak var workspace: Workspace?

    func positionTrafficLights() {
        guard !styleMask.contains(.fullScreen),
              let close = standardWindowButton(.closeButton),
              let minimize = standardWindowButton(.miniaturizeButton),
              let zoom = standardWindowButton(.zoomButton),
              let strip = close.superview, let titlebar = strip.superview
        else { return }
        let spacing = minimize.frame.minX - close.frame.minX
        let height = 22 + close.frame.height
        var titlebarFrame = titlebar.frame
        titlebarFrame.size.height = height
        titlebarFrame.origin.y = frame.height - height
        titlebar.frame = titlebarFrame
        for (index, button) in [close, minimize, zoom].enumerated() {
            button.setFrameOrigin(NSPoint(x: 18 + spacing * CGFloat(index), y: button.frame.minY))
        }
    }

    package func installContent<Content: View>(_ content: Content) {
        let root = NSView()
        let effect = NSVisualEffectView()
        effect.identifier = NSUserInterfaceItemIdentifier("skd-sidebar-material")
        effect.material = .sidebar
        effect.blendingMode = .behindWindow
        effect.state = .followsWindowActiveState
        let hosting = NSHostingView(rootView: content)
        // Tauri's visual effect view sits underneath the content, not around it.
        for layer in [effect, hosting] as [NSView] {
            layer.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(layer)
            NSLayoutConstraint.activate([
                layer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                layer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                layer.topAnchor.constraint(equalTo: root.topAnchor),
                layer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            ])
        }
        contentView = root
    }

    package override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let previousTerminal = firstResponder as? TerminalView
        guard super.makeFirstResponder(responder) else { return false }
        if let previousTerminal, previousTerminal !== firstResponder, previousTerminal.hasMarkedText() {
            previousTerminal.inputContext?.discardMarkedText()
            previousTerminal.unmarkText()
        }
        workspace?.activate(responder: firstResponder)
        return true
    }

    package override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53, workspace?.cancelTabDrag() == true { return }
        if event.type == .keyDown, handleShortcut(event) { return }
        if event.type == .leftMouseDown, let contentView {
            let location = contentView.convert(event.locationInWindow, from: nil)
            workspace?.activate(responder: contentView.hitTest(location))
        }
        super.sendEvent(event)
    }

    /// Web shortcuts from `src/lib/keyboard-shortcuts.ts`. Tauri's matcher treats
    /// Ctrl and Cmd alike, and editable targets other than the terminal keep
    /// every key.
    private func handleShortcut(_ event: NSEvent) -> Bool {
        let responder = firstResponder
        if responder is NSText, !(responder is TerminalView) { return false }
        let modifiers = event.modifierFlags.intersection([.control, .shift, .command, .option])
        if event.keyCode == 96, modifiers.isEmpty, let files = workspace?.activeFilePage {
            Task { await files.transfer(from: files.activeSide) }
            return true
        }
        guard modifiers.contains(.control) || modifiers.contains(.command),
              !modifiers.contains(.option) else { return false }
        let shift = modifiers.contains(.shift)
        let key = event.charactersIgnoringModifiers?.lowercased()

        if shift, key == "s", let files = workspace?.activeFilePage, files.status == .connected {
            files.synchronizeDirectories()
            return true
        }
        if event.keyCode == 42 {
            workspace?.split(right: !shift)
            return true
        }
        if !shift, let key, key.count == 1, let digit = key.first?.wholeNumberValue, (1...9).contains(digit) {
            workspace?.focus(index: digit - 1)
            return true
        }
        if !shift, !(responder is TerminalView) {
            switch key {
            case "b":
                workspace?.sidebarVisible.toggle()
                return true
            case "z":
                workspace?.zenMode.toggle()
                return true
            case "j":
                if workspace?.activeFilePage == nil { workspace?.bottomPanelVisible.toggle() }
                return true
            case ",":
                // The welcome screen advertises ⌘, but the Tauri menu leaves the
                // item without an accelerator.
                workspace?.settingsOpen = true
                return true
            default:
                break
            }
        }
        return handleConfiguredShortcut(event)
    }

    /// The three rebindable shortcuts. Unlike the fixed ones above these carry no
    /// Ctrl/Cmd requirement, because a saved binding may name a bare key.
    private func handleConfiguredShortcut(_ event: NSEvent) -> Bool {
        guard let workspace else { return false }
        let settings = workspace.settings
        if let parsed = ParsedKeyboardShortcut(settings.closeTabShortcut),
           parsed.matches(event), !parsed.isMenuCloseAccelerator {
            if !workspace.closeActiveTab() { NSApp.terminate(nil) }
            return true
        }
        if let parsed = ParsedKeyboardShortcut(settings.nextTabShortcut), parsed.matches(event) {
            workspace.activateAdjacentTab(forward: true, wrapping: true)
            return true
        }
        if let parsed = ParsedKeyboardShortcut(settings.previousTabShortcut), parsed.matches(event) {
            workspace.activateAdjacentTab(forward: false, wrapping: true)
            return true
        }
        return false
    }
}

/// `ParsedKeyboardShortcut` in `src/lib/keyboard-shortcuts.ts`.
struct ParsedKeyboardShortcut {
    let key: String
    let ctrl: Bool
    let shift: Bool
    let alt: Bool
    let meta: Bool

    private static let aliases: [String: String] = [
        "tab": "tab", "escape": "escape", "esc": "escape", "enter": "enter", "return": "enter",
        "space": " ", "spacebar": " ", "backspace": "backspace", "delete": "delete", "del": "delete",
        "pageup": "pageup", "pagedown": "pagedown", "home": "home", "end": "end",
        "arrowup": "arrowup", "up": "arrowup", "arrowdown": "arrowdown", "down": "arrowdown",
        "arrowleft": "arrowleft", "left": "arrowleft", "arrowright": "arrowright", "right": "arrowright",
    ]

    /// `parseKeyboardShortcut`; nil when no part names a key.
    init?(_ shortcut: String) {
        var key = ""
        var ctrl = false, shift = false, alt = false, meta = false
        for part in shortcut.split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) })
        where !part.isEmpty {
            switch part.lowercased() {
            case "⌃", "ctrl", "control", "cmdorctrl": ctrl = true
            case "⇧", "shift": shift = true
            case "⌥", "alt", "option": alt = true
            case "⌘", "meta", "cmd", "command", "super": meta = true
            default:
                key = part.count == 1 ? part.lowercased()
                    : Self.aliases[part.lowercased()] ?? part.lowercased()
            }
        }
        guard !key.isEmpty else { return nil }
        self.key = key
        self.ctrl = ctrl
        self.shift = shift
        self.alt = alt
        self.meta = meta
    }

    /// The Close menu item owns ⌘W, so the default binding stays with the menu
    /// rather than firing a second close here.
    var isMenuCloseAccelerator: Bool { key == "w" && meta && !ctrl && !shift && !alt }

    /// `useKeyboardShortcuts`' matcher: Ctrl and Cmd count alike unless the
    /// shortcut names Cmd and not Ctrl.
    func matches(_ event: NSEvent) -> Bool {
        guard keyMatches(event) else { return false }
        let flags = event.modifierFlags
        let ctrl = flags.contains(.control)
        let shift = flags.contains(.shift)
        let alt = flags.contains(.option)
        let meta = flags.contains(.command)
        guard shift == self.shift, alt == self.alt else { return false }
        if self.meta && !self.ctrl { return ctrl == self.ctrl && meta }
        return (ctrl || meta) == self.ctrl
    }

    private func keyMatches(_ event: NSEvent) -> Bool {
        if key.count == 1 { return event.charactersIgnoringModifiers?.lowercased() == key }
        switch key {
        case "tab": return event.keyCode == 48
        case "escape": return event.keyCode == 53
        case "enter": return event.keyCode == 36 || event.keyCode == 76
        case "backspace": return event.keyCode == 51
        case "delete": return event.keyCode == 117
        case "pageup": return event.specialKey == .pageUp
        case "pagedown": return event.specialKey == .pageDown
        case "home": return event.specialKey == .home
        case "end": return event.specialKey == .end
        case "arrowup": return event.specialKey == .upArrow
        case "arrowdown": return event.specialKey == .downArrow
        case "arrowleft": return event.specialKey == .leftArrow
        case "arrowright": return event.specialKey == .rightArrow
        default: return event.charactersIgnoringModifiers?.lowercased() == key
        }
    }
}
