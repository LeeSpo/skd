import AppKit
import SwiftUI

/// Live settings bridge for the Settings window. Changes apply immediately and
/// persist automatically, matching native macOS Settings behavior.
@MainActor
package final class SettingsSession {
    package let settings: AppSettings
    let appearance: ChromeAppearance
    let version: String
    weak var window: NSWindow?
    private var pendingSave: Task<Void, Never>?

    init(settings: AppSettings, appearance: ChromeAppearance, version: String) {
        self.settings = settings
        self.appearance = appearance
        self.version = version
    }

    package func applyAppearance() {
        appearance.theme = settings.theme
        appearance.palette = settings.palette
    }

    package func saveNow() {
        pendingSave?.cancel()
        pendingSave = nil
        applyAppearance()
        settings.save()
    }

    package func scheduleSave() {
        applyAppearance()
        pendingSave?.cancel()
        pendingSave = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.pendingSave = nil
            self.settings.save()
        }
    }

    package func flushSave() {
        guard pendingSave != nil else { return }
        pendingSave?.cancel()
        pendingSave = nil
        settings.save()
    }

    package func resetToDefaults() {
        settings.resetPreferences()
        saveNow()
    }
}

@MainActor
final class SettingsWindow: NSWindow {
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

    func installContent<Content: View>(_ content: Content) {
        isOpaque = false
        backgroundColor = .clear
        let root = NSView()
        let effect = NSVisualEffectView()
        effect.identifier = NSUserInterfaceItemIdentifier("skd-settings-material")
        effect.material = .sidebar
        effect.blendingMode = .behindWindow
        effect.state = .active
        let hosting = NSHostingView(rootView: content)
        hosting.sizingOptions = []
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
}

@MainActor
package final class SettingsWindowController: NSObject, NSWindowDelegate {
    package private(set) var window: NSWindow?
    package private(set) var session: SettingsSession?
    private var settingsWindow: SettingsWindow?
    private var toastPanels: ToastPanelController?
    private var sheetPresenter: WorkspaceSheetPresenter?
    private weak var updates: UpdateMonitor?
    private var lastTab = SettingsDialog.Tab.general

    func show(in workspace: Workspace) {
        if let window {
            if !WindowPresentation.suppressesOrdering { window.makeKeyAndOrderFront(nil) }
            return
        }
        let session = SettingsSession(settings: workspace.settings,
                                      appearance: workspace.appearance,
                                      version: workspace.version)
        let window = SettingsWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        self.window = window
        self.settingsWindow = window
        self.session = session
        session.window = window
        window.isReleasedWhenClosed = false
        window.title = "Settings"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.delegate = self
        window.collectionBehavior = [.fullScreenAuxiliary]
        window.contentMinSize = NSSize(width: 660, height: 480)
        workspace.appearance.settingsWindow = window
        window.appearance = workspace.appearance.theme.appearance
        updates = workspace.updates
        toastPanels = ToastPanelController(window: window, workspace: workspace, inSettings: true)
        sheetPresenter = WorkspaceSheetPresenter(window: window, workspace: workspace, inSettings: true)
        let content = SettingsDialog(session: session, tab: lastTab,
            onTabChange: { [weak self] in self?.lastTab = $0 },
            onCheckForUpdates: { [weak workspace] in workspace?.updates.checkForUpdates(inSettings: true) },
            onClose: { [weak self] in self?.close() })
        window.installContent(content)
        window.center()
        if !WindowPresentation.suppressesOrdering { window.makeKeyAndOrderFront(nil) }
        window.positionTrafficLights()
        Task { @MainActor [weak window] in window?.positionTrafficLights() }
    }

    package func close() {
        guard let window, window.attachedSheet == nil else { return }
        window.makeFirstResponder(nil)
        session?.flushSave()
        window.close()
    }

    package func windowDidResize(_ notification: Notification) { settingsWindow?.positionTrafficLights() }
    package func windowDidBecomeKey(_ notification: Notification) { settingsWindow?.positionTrafficLights() }
    package func windowDidExitFullScreen(_ notification: Notification) { settingsWindow?.positionTrafficLights() }

    package func windowWillClose(_ notification: Notification) {
        session?.flushSave()
        session?.appearance.settingsWindow = nil
        toastPanels?.close()
        toastPanels = nil
        sheetPresenter = nil
        updates?.settingsClosed()
        session = nil
        settingsWindow = nil
        window = nil
    }
}
