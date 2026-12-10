import AppKit
import SwiftTerm
import SwiftUI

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
private final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let workspace = Workspace()
    private var window: WorkspaceWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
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
        workspace.focus(index: 0)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowDidResize(_ notification: Notification) { window?.positionTrafficLights() }
    func windowDidBecomeKey(_ notification: Notification) {
        workspace.appearance.isKey = true
        window?.positionTrafficLights()
    }
    func windowDidResignKey(_ notification: Notification) { workspace.appearance.isKey = false }
    func windowDidExitFullScreen(_ notification: Notification) { window?.positionTrafficLights() }

    func windowWillClose(_ notification: Notification) { workspace.closeAll() }
    func applicationWillTerminate(_ notification: Notification) { workspace.closeAll() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func installMenu() {
        let main = NSMenu()
        let app = NSMenuItem()
        app.submenu = NSMenu(title: "skd Native")
        app.submenu?.addItem(withTitle: "Quit skd Native", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(app)
        let edit = NSMenuItem()
        edit.submenu = NSMenu(title: "Edit")
        for (title, action, key) in [
            ("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")
        ] {
            edit.submenu?.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        main.addItem(edit)

        let terminal = NSMenuItem()
        let menu = NSMenu(title: "Terminal")
        terminal.submenu = menu
        insert(menu, "Split Right", #selector(splitRight), "\\", [.control])
        insert(menu, "Split Down", #selector(splitDown), "|", [.control, .shift])
        insert(menu, "Close Pane", #selector(closePane), "w", [.command])
        menu.addItem(.separator())
        for index in 1...9 {
            insert(menu, "Focus Pane \(index)", #selector(focusPane(_:)), String(index), [.control]).tag = index
        }
        main.addItem(terminal)
        NSApp.mainMenu = main
    }

    @discardableResult
    private func insert(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String,
                        _ modifiers: NSEvent.ModifierFlags) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        return item
    }

    @objc private func splitRight() { workspace.split(right: true) }
    @objc private func splitDown() { workspace.split(right: false) }
    @objc private func closePane() { workspace.closeActive() }
    @objc private func focusPane(_ item: NSMenuItem) { workspace.focus(index: item.tag - 1) }
}

@MainActor
package final class WorkspaceWindow: NSWindow {
    weak var workspace: Workspace?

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
        let modifiers = event.modifierFlags.intersection([.control, .shift, .command, .option])
        if event.type == .keyDown, event.keyCode == 42,
           modifiers == [.control] || modifiers == [.control, .shift] {
            workspace?.split(right: !modifiers.contains(.shift))
            return
        }
        if event.type == .leftMouseDown, let contentView {
            let location = contentView.convert(event.locationInWindow, from: nil)
            workspace?.activate(responder: contentView.hitTest(location))
        }
        super.sendEvent(event)
    }
}
