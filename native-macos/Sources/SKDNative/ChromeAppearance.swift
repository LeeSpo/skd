import AppKit
import Observation
import SwiftUI

package enum ChromeTheme: String, CaseIterable {
    case light, dark, automatic

    package var title: String {
        switch self {
        case .light: "Light"
        case .dark: "Dark"
        case .automatic: "Auto (System)"
        }
    }

    var appearance: NSAppearance? {
        switch self {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        case .automatic: nil
        }
    }
}

package enum ChromePalette: String, CaseIterable {
    case system, graphite, midnight, nordic, cupertino

    package var title: String {
        switch self {
        case .system: "System"
        case .graphite: "Graphite"
        case .midnight: "Midnight"
        case .nordic: "Nordic"
        case .cupertino: "Cupertino"
        }
    }
}

package enum ChromeResources {
    package static let bundle: Bundle = {
        let name = "SKDNative_SKDNative"
        return Bundle.main.url(forResource: name, withExtension: "bundle").flatMap(Bundle.init(url:)) ?? .module
    }()

    package static let appearance: ChromeAppearanceData = {
        guard let url = bundle.url(forResource: "Appearance", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(ChromeAppearanceData.self, from: data)
        else {
            fatalError("The bundled Appearance.json is missing or invalid.")
        }
        return decoded
    }()
}

package struct ChromeAppearanceData: Decodable {
    package struct Variant: Decodable {
        package let light: [String: String]
        package let dark: [String: String]
        package let terminal: String
    }

    package let palettes: [String: Variant]
    package let terminalThemes: [String: [String: String]]
}

package struct ChromeTerminalTheme {
    package let foreground: NSColor
    package let background: NSColor
    package let cursor: NSColor
    package let selection: NSColor
    package let ansi: [NSColor]
}

package enum ChromeColorValue {
    package static func color(_ raw: String) -> NSColor {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("#") { return hex(value) }
        if value.hasPrefix("var(--system-accent") { return NSColor.controlAccentColor }
        if value.hasPrefix("rgb") { return components(value) }
        fatalError("Unsupported palette colour: \(raw)")
    }

    package static func isLight(_ raw: String) -> Bool {
        let digits = raw.dropFirst()
        guard raw.hasPrefix("#"), digits.count >= 6,
              let red = UInt8(digits.prefix(2), radix: 16),
              let green = UInt8(digits.dropFirst(2).prefix(2), radix: 16),
              let blue = UInt8(digits.dropFirst(4).prefix(2), radix: 16) else { return false }
        return (Int(red) * 299 + Int(green) * 587 + Int(blue) * 114) / 1000 > 128
    }

    private static func hex(_ value: String) -> NSColor {
        let digits = value.dropFirst()
        guard digits.count == 6, let number = UInt32(digits, radix: 16) else {
            fatalError("Unsupported palette colour: \(value)")
        }
        return NSColor(srgbRed: CGFloat((number >> 16) & 255) / 255,
                       green: CGFloat((number >> 8) & 255) / 255,
                       blue: CGFloat(number & 255) / 255,
                       alpha: 1)
    }

    /// Parses `rgb(0 0 0 / 0.85)` and `rgba(255, 255, 255, 0.3)`.
    private static func components(_ value: String) -> NSColor {
        let inner = value.drop(while: { $0 != "(" }).dropFirst().dropLast()
        let parts = inner.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "/" })
        guard parts.count == 3 || parts.count == 4 else {
            fatalError("Unsupported palette colour: \(value)")
        }
        func channel(_ part: Substring) -> CGFloat {
            if part.hasSuffix("%") {
                return (Double(part.dropLast()) ?? 0) / 100
            }
            return (Double(part) ?? 0) / 255
        }
        let alpha = parts.count == 4 ? CGFloat(Double(parts[3]) ?? 1) : 1
        return NSColor(srgbRed: channel(parts[0]), green: channel(parts[1]), blue: channel(parts[2]), alpha: alpha)
    }
}

@MainActor @Observable
package final class ChromeAppearance {
    package var theme = ChromeTheme.dark {
        didSet { if oldValue != theme { applyTheme() } }
    }
    package var palette = AppSettingsDefaults.palette
    var isKey = true
    func terminalThemeId(_ settings: AppSettings) -> String {
        settings.terminalThemeId
    }
    @ObservationIgnored private weak var window: WorkspaceWindow?

    @ObservationIgnored weak var settingsWindow: NSWindow?

    package func attach(to window: WorkspaceWindow) {
        self.window = window
        applyTheme()
    }

    private func applyTheme() {
        settingsWindow?.appearance = theme.appearance
        if let settingsWindow = settingsWindow as? SettingsWindow {
            settingsWindow.positionTrafficLights()
            Task { @MainActor [weak settingsWindow] in settingsWindow?.positionTrafficLights() }
        }
        guard let window else { return }
        window.appearance = theme.appearance
        window.positionTrafficLights()
        Task { @MainActor [weak window] in window?.positionTrafficLights() }
    }
}

package struct ChromeColors: Equatable {
    let palette: ChromePalette
    let dark: Bool
    let reduceTransparency: Bool
    let increaseContrast: Bool
    private let workspaceThemeId: String?

    package init(palette: ChromePalette, dark: Bool,
                 reduceTransparency: Bool = false, increaseContrast: Bool = false,
                 workspaceThemeId: String? = nil) {
        self.palette = palette
        self.dark = dark
        self.reduceTransparency = reduceTransparency
        self.increaseContrast = increaseContrast
        self.workspaceThemeId = workspaceThemeId
    }

    package var usesMaterial: Bool { !reduceTransparency && !increaseContrast }
    var graphiteDark: Bool { dark && palette == .graphite }
    package var sidebarOpacity: Double {
        guard usesMaterial else { return 1 }
        return graphiteDark ? 0.25 : (dark ? 0.16 : 0.24)
    }
    @MainActor
    func terminalOpacity(_ settings: AppSettings, appearance: ChromeAppearance) -> Double {
        usesMaterial ? settings.terminalOpacity : 1
    }
    package var sidebar: NSColor { color("sidebar") }
    package var background: NSColor { color("background") }
    package var terminalBackground: NSColor { color("terminal-bg") }
    package var workspaceBackground: NSColor { color("workspace-bg") }
    package var card: NSColor { color("card") }
    package var border: NSColor { increaseContrast ? color("muted-foreground") : color("border") }
    package var panelBorder: NSColor { increaseContrast ? border : color("panel-border") }
    package var primary: NSColor { color("primary") }
    package var destructive: NSColor { color("destructive") }
    package var foreground: Color { Color(nsColor: color("foreground")) }
    package var muted: Color { Color(nsColor: color("muted-foreground")) }
    package var toolbarBackground: NSColor { workspaceToolbarBackground(terminalThemeId: workspaceThemeId) }
    package var materialTint: Color {
        let tint = dark && !graphiteDark && workspaceThemeId != nil
            ? sidebar.blended(withFraction: 0.6, of: toolbarBackground) ?? sidebar
            : sidebar
        return Color(nsColor: tint).opacity(sidebarOpacity)
    }

    /// One tint for the entire drawer. Nested browser and editor surfaces must stay clear.
    package var panelSurface: NSColor {
        guard workspaceThemeId != nil, usesMaterial else { return background }
        let tint = dark ? toolbarBackground.blended(withFraction: 0.06, of: .white) ?? background : background
        return tint.withAlphaComponent(graphiteDark ? 0.45 : (dark ? 0.34 : 0.48))
    }
    package var toolbarTint: Color {
        usesMaterial ? Color(nsColor: sidebar).opacity(dark ? 0.46 : 0.58) : Color(nsColor: color("panel-header-bg"))
    }
    package var panelToolbar: Color { Color(nsColor: color("panel-toolbar-bg")) }
    package var hairline: Color {
        if graphiteDark { return Color(nsColor: border) }
        return increaseContrast ? muted : foreground.opacity(dark ? 0.08 : 0.12)
    }
    var hoveredRow: Color { graphiteDark ? Color(nsColor: color("surface-hover")) : foreground.opacity(0.05) }
    package var selectedRow: Color {
        if graphiteDark {
            return increaseContrast ? Color(nsColor: primary).opacity(0.32) : Color(nsColor: color("surface-selected"))
        }
        return foreground.opacity(dark ? 0.13 : 0.11)
    }
    package var tabFill: Color { .white.opacity(dark ? 0.1 : 0.85) }

    private func color(_ token: String) -> NSColor {
        guard let raw = tokens[token] else {
            fatalError("Palette \(palette.rawValue) has no token \(token)")
        }
        return ChromeColorValue.color(raw)
    }

    private var tokens: [String: String] {
        guard let variant = ChromeResources.appearance.palettes[palette.rawValue] else {
            fatalError("Appearance.json has no palette named \(palette.rawValue)")
        }
        return dark ? variant.dark : variant.light
    }

    /// Persist the choice to follow, so switching palettes never overwrites a manual choice.
    package static let followPalette = "follow-palette"

    package var paletteTerminalThemeId: String {
        guard let variant = ChromeResources.appearance.palettes[palette.rawValue] else {
            fatalError("Appearance.json has no palette named \(palette.rawValue)")
        }
        return variant.terminal
    }

    package func resolvedTerminalThemeId(_ choice: String) -> String {
        if choice == Self.followPalette {
            return dark ? paletteTerminalThemeId : "vs-code-light"
        }
        // Preserve the light counterparts used by existing settings.
        let light = choice.replacingOccurrences(of: "-dark", with: "-light")
        if !dark, ChromeResources.appearance.terminalThemes[light] != nil { return light }
        return choice
    }

    private func terminalThemeValues(override: String?) -> [String: String] {
        let themes = ChromeResources.appearance.terminalThemes
        let name = resolvedTerminalThemeId(override ?? Self.followPalette)
        guard var theme = themes[name] else {
            fatalError("Appearance.json has no terminal theme named \(name)")
        }
        // Graphite used to pair with One Dark. Keep its saved background intact.
        if dark, name == "vs-code-dark" || name == paletteTerminalThemeId || (graphiteDark && name == "one-dark") {
            theme["background"] = tokens["terminal-bg"]
        }
        return theme
    }

    package func workspaceToolbarBackground(terminalThemeId: String?) -> NSColor {
        guard let terminalThemeId else { return workspaceBackground }
        let background = terminalThemeValues(override: terminalThemeId)["background"]!
        return ChromeColorValue.isLight(background) == dark ? workspaceBackground : ChromeColorValue.color(background)
    }

    package func terminalTheme(override: String? = nil) -> ChromeTerminalTheme {
        let theme = terminalThemeValues(override: override)
        let background = theme["background"]!
        let selection = theme["selectionBackground"]
            ?? (ChromeColorValue.isLight(background) ? "rgba(0, 90, 200, 0.3)" : "rgba(255, 255, 255, 0.3)")
        return ChromeTerminalTheme(
            foreground: ChromeColorValue.color(theme["foreground"]!),
            background: ChromeColorValue.color(background),
            cursor: ChromeColorValue.color(theme["cursor"]!),
            selection: ChromeColorValue.color(selection),
            ansi: ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white",
                   "brightBlack", "brightRed", "brightGreen", "brightYellow",
                   "brightBlue", "brightMagenta", "brightCyan", "brightWhite"]
                .map { ChromeColorValue.color(theme[$0]!) })
    }
}

package enum ChromeIcon: String, CaseIterable {
    case hideSidebar = "PanelLeftClose", showSidebar = "PanelLeftOpen"
    case newTab = "ListPlus", maximize = "Maximize2", minimize = "Minimize2"
    case settings = "Settings", terminal = "Terminal", close = "X"
    case quickConnect = "Zap", add = "Plus", search = "Search"
    case folder = "FolderOpen", down = "ChevronDown", server = "Server"
    case bottomPanelClose = "PanelBottomClose", bottomPanelOpen = "PanelBottomOpen"
    case rightPanelClose = "PanelRightClose", rightPanelOpen = "PanelRightOpen"
    case portForwarding = "Network"
    case arrowUpRight = "ArrowUpRight", chevronRight = "ChevronRight", settings2 = "Settings2"
    case clock = "Clock", refresh = "RefreshCw", copy = "Copy", closeOthers = "XCircle"
    case arrowLeft = "ArrowLeft", arrowRight = "ArrowRight", arrowUp = "ArrowUp", arrowDown = "ArrowDown"
    case moveRight = "MoveRight"
    case externalLink = "ExternalLink", clipboard = "Clipboard", fileText = "FileText", trash = "Trash2"
    case palette = "Palette", code = "Code2", shield = "Shield", keyboard = "Keyboard", monitor = "Monitor"
    case check = "Check", info = "Info", loader = "Loader2", pencil = "Pencil", upload = "Upload"
    case alert = "TriangleAlert", retry = "RotateCcw"
    case send = "Send", eraser = "Eraser"
    case folderClosed = "Folder", folderEdit = "FolderEdit", folderPlus = "FolderPlus"
    case more = "MoreHorizontal", locateFixed = "LocateFixed"

    /// Match the system controls in the workspace. Other artwork stays bundled.
    package var symbolName: String? {
        switch self {
        case .hideSidebar, .showSidebar: "sidebar.left"
        case .rightPanelOpen, .rightPanelClose: "sidebar.right"
        case .bottomPanelOpen, .bottomPanelClose: "rectangle.bottomthird.inset.filled"
        case .newTab, .add: "plus"
        case .maximize: "arrow.up.left.and.arrow.down.right"
        case .minimize: "arrow.down.right.and.arrow.up.left"
        case .settings: "gearshape"
        case .terminal: "terminal"
        case .close: "xmark"
        case .quickConnect: "bolt"
        case .search: "magnifyingglass"
        case .folder, .folderClosed: "folder"
        case .folderPlus: "folder.badge.plus"
        case .down: "chevron.down"
        case .chevronRight: "chevron.right"
        case .server: "server.rack"
        case .monitor: "desktopcomputer"
        case .portForwarding: "network"
        case .clock: "clock"
        case .refresh: "arrow.clockwise"
        case .arrowLeft: "arrow.left"
        case .arrowRight: "arrow.right"
        case .upload: "square.and.arrow.up"
        case .more: "ellipsis"
        case .locateFixed: "scope"
        case .palette: "paintbrush"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .shield: "shield"
        case .keyboard: "keyboard"
        case .retry: "arrow.counterclockwise"
        default: nil
        }
    }

    @MainActor
    private static let images: [ChromeIcon: NSImage] = {
        let resources = ChromeResources.bundle
        return Dictionary(uniqueKeysWithValues: allCases.compactMap { icon in
            guard let url = resources.url(forResource: icon.rawValue, withExtension: "svg", subdirectory: "ChromeIcons"),
                  let image = NSImage(contentsOf: url) else { return nil }
            image.isTemplate = true
            return (icon, image)
        })
    }()

    @MainActor package var image: NSImage? { Self.images[self] }

    @MainActor
    func menuImage(size: CGFloat) -> NSImage? {
        if let symbolName, let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            return symbol.withSymbolConfiguration(.init(pointSize: size, weight: .regular))
        }
        guard let image = image?.copy() as? NSImage else { return nil }
        image.size = NSSize(width: size, height: size)
        return image
    }

    @MainActor
    func view(size: CGFloat) -> some View {
        Group {
            if let symbolName {
                Image(systemName: symbolName).resizable().scaledToFit()
            } else if let image {
                Image(nsImage: image).renderingMode(.template).resizable()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Native pop-up buttons expose both the menu title and its actions to VoiceOver.
@MainActor
struct ChromeIconMenu<Content: View>: View {
    let title: String
    let icon: ChromeIcon
    let colors: ChromeColors
    @ViewBuilder var content: Content

    var body: some View {
        Menu {
            content
        } label: {
            Group {
                if let image = icon.menuImage(size: 14) {
                    Image(nsImage: image).renderingMode(.template)
                }
            }
            .frame(width: 28, height: 28)
            .foregroundStyle(colors.muted)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(title)
        .help(title)
    }
}
