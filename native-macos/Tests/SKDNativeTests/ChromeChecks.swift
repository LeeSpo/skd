import AppKit
import Foundation
import SwiftTerm
import SwiftUI
import SKDNative

@MainActor
func chromeMatchesOriginalMaterialAndAssets() throws {
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                 styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.installContent(EmptyView())
    let layers = window.contentView?.subviews ?? []
    guard layers.count == 2, let visualEffect = layers.first as? NSVisualEffectView else {
        throw TestFailure(message: "The material must sit behind the content")
    }
    try expect(!window.isOpaque && window.backgroundColor == .clear, "The backdrop needs a clear window")
    try expect(visualEffect.material == .sidebar, "Expected the AppKit sidebar material")
    try expect(visualEffect.blendingMode == .behindWindow, "Expected behind-window blending")
    try expect(visualEffect.state == .active, "The backdrop should survive switching windows")

    let workspace = temporaryWorkspace()
    workspace.appearance.attach(to: window)
    try expect(window.appearance?.name == .darkAqua, "Dark theme did not reach AppKit")
    workspace.appearance.theme = .light
    try expect(window.appearance?.name == .aqua, "Light theme did not reach AppKit")
    workspace.appearance.theme = .automatic
    try expect(window.appearance == nil, "Automatic theme must inherit the system appearance")

    let dark = ChromeColors(palette: .cupertino, dark: true)
    let light = ChromeColors(palette: .cupertino, dark: false)
    let reduced = ChromeColors(palette: .cupertino, dark: true, reduceTransparency: true)
    let contrast = ChromeColors(palette: .cupertino, dark: false, increaseContrast: true)
    try expect(dark.sidebarOpacity < light.sidebarOpacity && light.sidebarOpacity < 0.3,
               "Sidebar tint should leave the native backdrop visible")
    try expect(dark.sidebar == rgb(0x1e1e21) && light.sidebar == rgb(0xeeeef0), "Sidebar tokens differ")
    try expect(dark.terminalBackground == rgb(0x161618) && light.terminalBackground == rgb(0xffffff),
               "Terminal backgrounds differ")
    try expect(!reduced.usesMaterial && reduced.sidebarOpacity == 1, "Reduce Transparency needs an opaque sidebar")
    try expect(!contrast.usesMaterial && contrast.sidebarOpacity == 1, "Increase Contrast needs an opaque sidebar")
    try expect(ChromeIcon.allCases.allSatisfy { $0.image?.size == NSSize(width: 24, height: 24) },
               "Missing or invalid Lucide SVG resource")
    for name in Set(ChromeIcon.allCases.compactMap(\.symbolName)) {
        try expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil,
                   "Unknown workspace symbol: \(name)")
    }
}

@MainActor
func terminalMaterialTracksPreferences() async throws {
    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = workspace.settings
    try expect(settings.allowTransparency && settings.opacity == 60 && settings.terminalThemeId == ChromeColors.followPalette,
               "New terminals should follow the palette at 60% opacity")
    let pane = Pane()
    workspace.addTab(WorkspaceTab(id: "glass", name: "Local", isLocal: true, host: "localhost",
                                  username: "", status: .pending, pane: pane))
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
    window.installContent(WorkspaceChrome(workspace: workspace))
    workspace.appearance.attach(to: window)
    func expectOpacity(_ alpha: CGFloat) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            if abs(pane.terminal.backgroundOpacity - alpha) < 0.001 { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw TestFailure(message: "Expected a terminal opacity of \(alpha), got \(pane.terminal.backgroundOpacity)")
    }
    let accessible = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ||
        NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    try await expectOpacity(accessible ? 1 : settings.opacity / 100)
    try expect(pane.terminal.nativeForegroundColor == rgb(0xd6d9df) &&
               pane.terminal.selectedTextBackgroundColor == rgb(0x344960),
               "SwiftTerm should receive Graphite text and selection colors")
    settings.opacity = 85
    settings.allowTransparency = false
    settings.save()
    try await expectOpacity(1)
    let saved = AppSettings(directory: directory)
    try expect(!saved.allowTransparency && saved.opacity == 85, "An explicit solid preference must round-trip")
    settings.allowTransparency = true
    try await expectOpacity(accessible ? 1 : 0.85)
    try expect(pane.terminal.nativeForegroundColor.alphaComponent == 1, "Transparency should leave text opaque")
}

@MainActor
func palettesDecodeEveryVariant() throws {
    let appearance = temporaryWorkspace().appearance
    try expect(appearance.theme == .dark && appearance.palette == .graphite, "Appearance defaults differ")

    let palettes = ChromeResources.appearance.palettes
    try expect(Set(palettes.keys) == Set(ChromePalette.allCases.map(\.rawValue)),
               "Appearance.json does not cover the five palettes")
    try expect(palettes["system"]?.terminal == "vs-code-dark" && palettes["graphite"]?.terminal == "graphite"
               && palettes["midnight"]?.terminal == "tokyo-night" && palettes["nordic"]?.terminal == "nord"
               && palettes["cupertino"]?.terminal == "vs-code-dark",
               "Unexpected terminal theme recommendations")

    for palette in ChromePalette.allCases {
        for dark in [true, false] {
            let colors = ChromeColors(palette: palette, dark: dark)
            let following = colors.resolvedTerminalThemeId(ChromeColors.followPalette)
            try expect(following == (dark ? colors.paletteTerminalThemeId : "vs-code-light"),
                       "Following the workspace should respect its effective appearance")
            for choice in AppSettings.terminalThemeOptions {
                try expect(colors.terminalTheme(override: choice.id).ansi.count == 16,
                           "Incomplete ANSI palette for \(choice.name)")
            }
            try expect(colors.sidebar.alphaComponent == 1 && colors.terminalBackground.alphaComponent == 1,
                       "\(palette.rawValue) \(dark ? "dark" : "light") tokens did not decode")
        }
    }
    let dark = ChromeColors(palette: .cupertino, dark: true)
    let night = ChromeColors(palette: .cupertino, dark: true, workspaceThemeId: "tokyo-night")
    let panel = try unwrap(night.panelSurface.usingColorSpace(.sRGB), "Missing panel color")
    try expect(panel.alphaComponent > night.sidebarOpacity && panel.alphaComponent < 1 &&
               panel.blueComponent > panel.redComponent && panel.redComponent > night.toolbarBackground.redComponent,
               "The file panel needs a translucent, lifted tint")
    try expect(ChromeColors(palette: .cupertino, dark: true, reduceTransparency: true,
                            workspaceThemeId: "tokyo-night").panelSurface == dark.background,
               "Reduced transparency should make the panel opaque")
    try expect(ChromeColors(palette: .cupertino, dark: true, increaseContrast: true,
                            workspaceThemeId: "tokyo-night").panelSurface == dark.background,
               "High contrast should keep the palette background")
    try expect(ChromeColors(palette: .cupertino, dark: false, workspaceThemeId: "tokyo-night").panelSurface.withAlphaComponent(1)
               == ChromeColors(palette: .cupertino, dark: false).background,
               "A dark terminal theme must not darken the light file browser")
    try expect(ChromeColors(palette: .system, dark: true).sidebar == rgb(0x1e1e21), "System dark sidebar differs")
    try expect(dark.workspaceToolbarBackground(terminalThemeId: "tokyo-night") == dark.terminalTheme(override: "tokyo-night").background
               && dark.workspaceToolbarBackground(terminalThemeId: "solarized-light") == dark.workspaceBackground
               && dark.workspaceToolbarBackground(terminalThemeId: nil) == dark.workspaceBackground,
               "The toolbar must match compatible terminal themes and fall back to the workspace color")

    let translucent = ChromeColorValue.color("rgb(255 255 255 / 0.85)")
    try expect(translucent.redComponent == 1 && translucent.alphaComponent == 0.85, "rgb() parsing differs")
    try expect(ChromeColorValue.color("var(--system-accent, #0a84ff)") == NSColor.controlAccentColor,
               "The system accent token must follow macOS")
}

@MainActor
func graphiteFollowsWorkspaceAndKeepsOverrides() throws {
    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = workspace.settings
    settings.save()
    let saved = AppSettings(directory: directory)
    try expect(saved.terminalThemeId == ChromeColors.followPalette && saved.palette == .graphite,
               "Following the palette should round-trip")
    let graphite = ChromeColors(palette: .graphite, dark: true, workspaceThemeId: saved.terminalThemeId)
    let theme = graphite.terminalTheme(override: saved.terminalThemeId)
    try expect(theme.ansi[8] == rgb(0xa3aab5) && theme.ansi[4] == graphite.primary &&
               theme.cursor == rgb(0xb4d3ff) && theme.background == rgb(0x181818) &&
               graphite.toolbarBackground == theme.background, "Graphite colors should agree across surfaces")
    try expect(graphite.sidebarOpacity == 0.25 && abs(graphite.panelSurface.alphaComponent - 0.45) < 0.001,
               "Graphite should use independent sidebar and panel tints")
    let nordic = ChromeColors(palette: .nordic, dark: true)
    try expect(nordic.terminalTheme(override: saved.terminalThemeId).foreground == rgb(0xd8dee9),
               "Following should switch terminals when the palette changes")
    saved.terminalThemeId = "one-dark"
    saved.allowTransparency = false
    saved.opacity = 85
    saved.save()
    let manual = AppSettings(directory: directory)
    try expect(manual.terminalThemeId == "one-dark" && !manual.allowTransparency && manual.opacity == 85,
               "An existing manual choice must not migrate to the new preset")
    try expect(graphite.terminalTheme(override: manual.terminalThemeId).background == rgb(0x181818) &&
               nordic.terminalTheme(override: manual.terminalThemeId).ansi[8] == rgb(0x5c6370),
               "Preserve One Dark's previous Graphite background and ANSI colors")
}

@MainActor
func menuBarCommandsAndShortcuts() throws {
    let delegate = AppDelegate(workspace: temporaryWorkspace())
    let submenus = delegate.buildMenu().items.compactMap(\.submenu)
    try expect(submenus.map(\.title) == ["skd", "File", "Edit", "Tools", "Connection", "Window"],
               "Menu bar submenus differ")

    func entries(_ title: String) -> [String] {
        (submenus.first { $0.title == title }?.items ?? []).map { $0.isSeparatorItem ? "—" : $0.title }
    }
    try expect(entries("File") == ["New Connection...", "New Local Terminal", "—", "Save Connection", "Close"],
               "File menu differs")
    try expect(entries("Edit") == ["Undo", "Redo", "—", "Cut", "Copy", "Paste", "—", "Select All", "—",
                                   "Find...", "Clear Screen"], "Edit menu differs")
    try expect(entries("Tools") == ["Options...", "—", "Check for Updates"], "Tools menu differs")
    try expect(entries("Connection") == ["New Tab", "Duplicate Tab", "—", "Next Tab", "Previous Tab", "—",
                                         "Reconnect", "Disconnect", "—", "Port Forwarding…"],
               "Connection menu differs")
    try expect(entries("Window") == ["Minimize", "Zoom", "Enter Full Screen"], "Window menu differs")

    func item(_ id: String) throws -> NSMenuItem {
        guard let item = submenus.flatMap(\.items).first(where: { $0.identifier?.rawValue == id }) else {
            throw TestFailure(message: "Missing menu item \(id)")
        }
        return item
    }
    func expectAccelerator(_ id: String, _ key: String, _ mask: NSEvent.ModifierFlags) throws {
        let item = try item(id)
        try expect(item.keyEquivalent == key && item.keyEquivalentModifierMask == mask,
                   "\(id) accelerator is \(item.keyEquivalent) with mask \(item.keyEquivalentModifierMask)")
    }
    try expectAccelerator("new_connection", "n", [.command])
    try expectAccelerator("new_local_terminal", "l", [.command, .shift])
    try expectAccelerator("save_connection", "s", [.command])
    try expectAccelerator("close_connection", "w", [.command])
    try expectAccelerator("find", "f", [.command])
    try expectAccelerator("clear_screen", "l", [.command])
    try expectAccelerator("new_tab", "t", [.command])
    try expectAccelerator("clone_tab", "d", [.command])
    try expectAccelerator("reconnect", f5KeyEquivalent, [])
    try expectAccelerator("settings", ",", [.command])
    for id in ["options", "check_updates", "next_tab", "prev_tab", "disconnect", "port_forwarding"] {
        try expectAccelerator(id, "", [])
    }

    for id in ["new_connection", "new_tab", "new_local_terminal", "close_connection", "settings", "check_updates"] {
        try expect(delegate.validateMenuItem(try item(id)), "\(id) must stay enabled")
    }
    for id in ["save_connection", "find", "clone_tab", "next_tab",
               "prev_tab", "port_forwarding", "clear_screen", "reconnect", "disconnect"] {
        try expect(!delegate.validateMenuItem(try item(id)), "\(id) must be disabled without a session")
    }
    try expect(NSApp.servicesMenu != nil && NSApp.windowsMenu != nil, "Services and Window menus are not wired")
}

@MainActor
func workspaceShortcutsRouteByFocus() throws {
    let workspace = temporaryWorkspace()
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                 styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.workspace = workspace
    workspace.container.frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    window.contentView?.addSubview(workspace.container)
    workspace.openLocalTerminal()

    func key(_ characters: String, _ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                         windowNumber: 0, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
    }

    let firstGroup = workspace.activeGroup.id
    window.sendEvent(key("\\", 42, [.control]))
    try expect(workspace.activePage.grid.leafIds.count == 2, "Ctrl+\\ did not split right")
    try expect(workspace.activeGroup.id != firstGroup, "The new pane did not take focus")
    window.sendEvent(key("|", 42, [.control, .shift]))
    try expect(workspace.activePage.grid.leafIds.count == 3, "Ctrl+Shift+\\ did not split down")
    window.sendEvent(key("1", 18, [.control]))
    try expect(workspace.activeGroup.id == firstGroup, "Ctrl+1 did not focus the first group")

    window.sendEvent(key("b", 11, [.command]))
    try expect(!workspace.sidebarVisible, "⌘B did not hide the sidebar")
    guard let terminal = workspace.activePane?.terminal else {
        throw TestFailure(message: "The focused group has no terminal")
    }
    try expect(window.makeFirstResponder(terminal), "Cannot focus the terminal")
    window.sendEvent(key("b", 11, [.command]))
    try expect(!workspace.sidebarVisible, "⌘B must be ignored while the terminal has focus")
    window.sendEvent(key("\\", 42, [.control]))
    try expect(workspace.activePage.grid.leafIds.count == 4, "Ctrl+\\ must still split under the terminal")

    workspace.focus(groupId: firstGroup)
    workspace.duplicateActiveTab()
    let tabs = workspace.activeGroup.tabs.map(\.id)
    try expect(tabs.count == 2, "Duplicating a local tab must add it to the same group")
    window.sendEvent(key("\t", 48, [.control]))
    try expect(workspace.activeGroup.activeTabId == tabs[0], "⌃Tab did not wrap to the first tab")
    window.sendEvent(key("\t", 48, [.control, .shift]))
    try expect(workspace.activeGroup.activeTabId == tabs[1], "⌃⇧Tab did not move back")
    workspace.activateAdjacentTab(forward: true, wrapping: false)
    try expect(workspace.activeGroup.activeTabId == tabs[1], "The menu item must clamp at the last tab")

    for group in workspace.groups.values {
        for tab in group.tabs { tab.pane?.disconnect() }
    }
}

@MainActor
func rebindingShortcutsChangesBehaviour() throws {
    let workspace = temporaryWorkspace()
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                 styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.workspace = workspace
    workspace.container.frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    window.contentView?.addSubview(workspace.container)
    workspace.openLocalTerminal()
    workspace.duplicateActiveTab()
    let tabs = workspace.activeGroup.tabs.map(\.id)
    try expect(tabs.count == 2, "Duplicating a local tab must add it to the same group")

    func key(_ characters: String, _ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                         windowNumber: 0, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
    }

    workspace.settings.nextTabShortcut = "⌘+]"
    workspace.settings.previousTabShortcut = "⌘+["
    window.sendEvent(key("\t", 48, [.control]))
    try expect(workspace.activeGroup.activeTabId == tabs[1], "⌃Tab must be inert once next tab is rebound")
    window.sendEvent(key("]", 30, [.command]))
    try expect(workspace.activeGroup.activeTabId == tabs[0], "⌘] did not wrap to the first tab")
    window.sendEvent(key("[", 33, [.command]))
    try expect(workspace.activeGroup.activeTabId == tabs[1], "⌘[ did not move back")

    // The Close menu item owns ⌘W, so the default binding must not close here too.
    window.sendEvent(key("w", 13, [.command]))
    try expect(workspace.activeGroup.tabs.count == 2, "⌘W must stay with the Close menu item")
    workspace.settings.closeTabShortcut = "⌘+⇧+W"
    window.sendEvent(key("W", 13, [.command, .shift]))
    try expect(workspace.activeGroup.tabs.count == 1, "The rebound close shortcut did not close a tab")

    for group in workspace.groups.values {
        for tab in group.tabs { tab.pane?.disconnect() }
    }
}

@MainActor
func settingsWindowUsesNativeMaterialAndAppliesLive() throws {
    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    defer { try? FileManager.default.removeItem(at: directory) }

    workspace.settings.sidebarWidth = 280
    workspace.settings.rightPanelVisible = true
    workspace.openSettings()
    defer { workspace.settingsWindow.close() }

    let window = try unwrap(workspace.settingsWindow.window, "Settings window did not open")
    let session = try unwrap(workspace.settingsWindow.session, "Settings session was not created")
    try expect(window.styleMask.contains(.fullSizeContentView) && window.titlebarAppearsTransparent
               && window.titleVisibility == .hidden,
               "Settings window must match the workspace's transparent full-size titlebar")
    let layers = window.contentView?.subviews ?? []
    guard layers.count == 2, let visualEffect = layers.first as? NSVisualEffectView else {
        throw TestFailure(message: "Settings window must install a behind-window NSVisualEffectView")
    }
    try expect(!window.isOpaque && window.backgroundColor == .clear
               && visualEffect.material == .sidebar && visualEffect.blendingMode == .behindWindow,
               "Settings window must use the same behind-window sidebar material as the workspace")

    session.settings.theme = .light
    session.settings.palette = .nordic
    session.settings.fontSize = 16
    session.scheduleSave()
    try expect(workspace.appearance.theme == .light && workspace.appearance.palette == .nordic
               && window.appearance?.name == .aqua,
               "Settings edits must update the workspace and settings appearance immediately")

    workspace.settingsWindow.close()
    let reloaded = AppSettings(directory: directory)
    try expect(reloaded.theme == .light && reloaded.palette == .nordic && reloaded.fontSize == 16,
               "Closing Settings must flush pending saves immediately")

    workspace.openSettings()
    let reopened = try unwrap(workspace.settingsWindow.session, "Settings session did not reopen")
    reopened.resetToDefaults()
    try expect(workspace.settings.theme == .dark && workspace.settings.palette == .graphite
               && workspace.appearance.theme == .dark && workspace.appearance.palette == .graphite,
               "Reset to defaults must restore default preferences immediately")
    try expect(workspace.settings.sidebarWidth == 280 && workspace.settings.rightPanelVisible,
               "Resetting preferences must preserve workspace panel layout")
}
