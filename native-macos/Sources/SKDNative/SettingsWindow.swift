import AppKit
import SwiftUI

/// One draft per opening. Window close and the Cancel button share the same rollback.
@MainActor
package final class SettingsSession {
    package let draft: AppSettings
    let appearance: ChromeAppearance
    private let settings: AppSettings
    private let originalTheme: ChromeTheme
    private let originalPalette: ChromePalette
    private var finished = false
    weak var window: NSWindow?

    init(settings: AppSettings, appearance: ChromeAppearance) {
        self.settings = settings
        self.appearance = appearance
        draft = AppSettings(copying: settings)
        originalTheme = appearance.theme
        originalPalette = appearance.palette
    }

    package func preview() {
        guard !finished else { return }
        appearance.theme = draft.theme
        appearance.palette = draft.palette
        appearance.previewTerminalOpacity = draft.terminalOpacity
        appearance.previewTerminalThemeId = draft.terminalThemeId
    }

    func finish(saving: Bool) {
        guard !finished else { return }
        finished = true
        if saving {
            settings.copyValues(from: draft)
            settings.save()
        }
        appearance.theme = saving ? draft.theme : originalTheme
        appearance.palette = saving ? draft.palette : originalPalette
        appearance.previewTerminalOpacity = nil
        appearance.previewTerminalThemeId = nil
    }
}

@MainActor
package final class SettingsWindowController: NSObject, NSWindowDelegate {
    package private(set) var window: NSWindow?
    package private(set) var session: SettingsSession?
    private var toastPanels: ToastPanelController?
    private var sheetPresenter: WorkspaceSheetPresenter?
    private weak var updates: UpdateMonitor?
    private var lastTab = SettingsDialog.Tab.appearance

    func show(in workspace: Workspace) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let session = SettingsSession(settings: workspace.settings, appearance: workspace.appearance)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 896, height: 680),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        self.window = window
        self.session = session
        session.window = window
        window.isReleasedWhenClosed = false
        window.title = "Settings"
        window.delegate = self
        window.collectionBehavior = [.fullScreenAuxiliary]
        window.contentMinSize = NSSize(width: 760, height: 520)
        workspace.appearance.settingsWindow = window
        window.appearance = workspace.appearance.theme.appearance
        updates = workspace.updates
        toastPanels = ToastPanelController(window: window, workspace: workspace, inSettings: true)
        sheetPresenter = WorkspaceSheetPresenter(window: window, workspace: workspace, inSettings: true)
        let content = SettingsDialog(session: session, tab: lastTab,
            onTabChange: { [weak self] in self?.lastTab = $0 },
            onCheckForUpdates: { [weak workspace] in workspace?.updates.checkForUpdates(inSettings: true) },
            onClose: { [weak self] saving in self?.close(saving: saving) })
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        window.contentView = host
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    package func close(saving: Bool) {
        guard let window, window.attachedSheet == nil else { return }
        window.makeFirstResponder(nil)
        session?.finish(saving: saving)
        window.close()
    }

    package func windowWillClose(_ notification: Notification) {
        session?.finish(saving: false)
        session?.appearance.settingsWindow = nil
        toastPanels?.close()
        toastPanels = nil
        sheetPresenter = nil
        updates?.settingsClosed()
        session = nil
        window = nil
    }
}
