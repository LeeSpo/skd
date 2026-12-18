import AppKit
import SwiftTerm
import SwiftUI

/// `NSF5FunctionKey` (0xF708) from `NSEvent.h`; AppKit menu key equivalents use
/// these private-use scalars for function keys.
package let f5KeyEquivalent = String(UnicodeScalar(UInt16(0xF708))!)

/// Set by the regression checks (`SKDNativeChecks`) so they can build real
/// windows, toast panels and sheets without putting anything on screen.
/// Ordering a window front composites it as soon as a check's `await` spins
/// the run loop, and a child toast panel or a sheet drags its invisible
/// parent window on screen with it. The app never sets this.
@MainActor
package enum WindowPresentation {
    package static var suppressesOrdering = false
}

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
    private let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "skd"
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
        window.title = appName
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true

        window.installContent(WorkspaceChrome(workspace: workspace))
        workspace.appearance.attach(to: window)
        self.window = window
        window.center()
        if !WindowPresentation.suppressesOrdering { window.makeKeyAndOrderFront(nil) }
        window.positionTrafficLights()
        workspace.connections.importFromInstalledApp()
        KnownHostsMigration.importFromInstalledApp(into: workspace.connections.directory)
        // Open one terminal per queued folder. With no folders or tabs, open a local shell.
        let folders = openFolders.takePending()
        for path in folders { workspace.openLocalTerminal(initialDirectory: path) }
        if folders.isEmpty && !workspace.hasAnyTabs { workspace.openLocalTerminal() }
        workspace.focus(groupId: workspace.activeGroup.id)
        NSApp.activate(ignoringOtherApps: true)
        launched = true
    }

    /// Starts a local terminal for each folder opened through Finder or the Dock.
    package func application(_ application: NSApplication, open urls: [URL]) {
        guard openFolders.enqueue(urls), launched else { return }
        revealWindow()
        for path in openFolders.takePending() {
            workspace.openLocalTerminal(initialDirectory: path)
        }
    }

    private func revealWindow() {
        NSApp.activate(ignoringOtherApps: true)
        window?.deminiaturize(nil)
        if !WindowPresentation.suppressesOrdering { window?.makeKeyAndOrderFront(nil) }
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
        workspace.settingsWindow.window?.close()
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

    package func buildMenu() -> NSMenu {
        let main = NSMenu()

        let appMenu = NSMenu(title: appName)
        appMenu.addItem(withTitle: "About \(appName)",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(action("settings", "Settings…", ","))
        appMenu.addItem(.separator())
        let servicesItem = appMenu.addItem(withTitle: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        servicesItem.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide \(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others",
                                         action: #selector(NSApplication.hideOtherApplications(_:)),
                                         keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All",
                        action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(appName)",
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
        toolsMenu.addItem(action("options", "Options...", ""))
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
        guard validateMenuItem(sender) else { return }
        let settings = workspace.settingsWindow
        switch sender.identifier?.rawValue {
        case "new_connection", "new_tab": workspace.newConnection()
        case "new_local_terminal": workspace.openLocalTerminal()
        case "save_connection":
            if let editor = NSApp.keyWindow as? RemoteEditorWindow { editor.save() }
            else { workspace.saveActiveConnection() }
        case "close_connection":
            if let window = settings.window, window === NSApp.keyWindow { settings.close() }
            else if let editor = NSApp.keyWindow as? RemoteEditorWindow { editor.performClose(nil) }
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
                workspace.activePane?.showSearch()
            }
        case "clear_screen": workspace.activePane?.clearScreen()
        case "settings", "options": workspace.openSettings()
        case "check_updates":
            workspace.updates.checkForUpdates(inSettings: settings.window?.isKeyWindow == true)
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
        let key = NSApp.keyWindow
        let id = item.identifier?.rawValue
        let inSettings = key != nil && key === workspace.settingsWindow.window
        if id == "save_connection" {
            item.title = key is RemoteEditorWindow ? "Save File" : "Save Connection"
        }
        if key?.sheetParent != nil || key?.attachedSheet != nil { return false }
        if id == "check_updates" { return !workspace.updates.isChecking && workspace.updates.available == nil }
        if id == "settings" || id == "options" { return true }
        if inSettings { return id == "close_connection" }
        if let key, !(key is WorkspaceWindow || key is RemoteEditorWindow) { return false }
        switch id {
        case "new_connection", "new_tab", "new_local_terminal", "close_connection":
            return true
        case "save_connection":
            let editor = NSApp.keyWindow as? RemoteEditorWindow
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
    private var toastPanels: ToastPanelController?
    private var sheetPresenter: WorkspaceSheetPresenter?
    package weak var workspace: Workspace? {
        didSet {
            toastPanels = workspace.map { ToastPanelController(window: self, workspace: $0) }
            sheetPresenter = workspace.map { WorkspaceSheetPresenter(window: self, workspace: $0) }
        }
    }

    func positionTrafficLights() {
        guard !styleMask.contains(.fullScreen),
              let close = standardWindowButton(.closeButton),
              let minimize = standardWindowButton(.miniaturizeButton),
              let zoom = standardWindowButton(.zoomButton),
              let strip = close.superview, let titlebar = strip.superview
        else { return }
        let spacing = minimize.frame.minX - close.frame.minX
        let height = WorkspaceMetrics.toolbarHeight / 2 + 10
        var titlebarFrame = titlebar.frame
        titlebarFrame.size.height = height
        titlebarFrame.origin.y = frame.height - height
        titlebar.frame = titlebarFrame
        let center = strip.convert(NSPoint(x: 0, y: frame.height - WorkspaceMetrics.toolbarHeight / 2), from: nil)
        for (index, button) in [close, minimize, zoom].enumerated() {
            button.setFrameOrigin(NSPoint(x: 21 + spacing * CGFloat(index), y: center.y - button.frame.height / 2))
        }
    }

    package func installContent<Content: View>(_ content: Content) {
        isOpaque = false
        backgroundColor = .clear
        let root = NSView()
        let effect = NSVisualEffectView()
        effect.identifier = NSUserInterfaceItemIdentifier("skd-window-material")
        effect.material = .sidebar
        effect.blendingMode = .behindWindow
        // Keep a continuous backdrop even when a second terminal gets focus.
        effect.state = .active
        let hosting = NSHostingView(rootView: content)
        // Place the visual effect beneath the window content.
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
        if attachedSheet == nil, event.type == .keyDown, handleShortcut(event) { return }
        if event.type == .leftMouseDown, let contentView {
            let location = contentView.convert(event.locationInWindow, from: nil)
            workspace?.activate(responder: contentView.hitTest(location))
        }
        super.sendEvent(event)
    }

    /// Workspace shortcuts treat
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
                workspace?.requestBottomPanelToggle()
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
