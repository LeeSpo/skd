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

    /// Generated from `src/styles/palettes.css` and `src/styles/tokens.css` by
    /// `native-macos/scripts/generate-resources.mjs`.
    package static let appearance: ChromeAppearanceData = {
        guard let url = bundle.url(forResource: "Appearance", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(ChromeAppearanceData.self, from: data)
        else {
            fatalError("Appearance.json is missing; run native-macos/scripts/generate-resources.mjs")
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

    /// `isLightBackground` in `src/lib/terminal-config.ts`.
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
        didSet { applyTheme() }
    }
    package var palette = ChromePalette.system
    var isKey = true
    @ObservationIgnored private weak var window: WorkspaceWindow?

    package func attach(to window: WorkspaceWindow) {
        self.window = window
        applyTheme()
    }

    private func applyTheme() {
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

    package init(palette: ChromePalette, dark: Bool,
                 reduceTransparency: Bool = false, increaseContrast: Bool = false) {
        self.palette = palette
        self.dark = dark
        self.reduceTransparency = reduceTransparency
        self.increaseContrast = increaseContrast
    }

    package var usesMaterial: Bool { !reduceTransparency && !increaseContrast }
    package var sidebarOpacity: Double { usesMaterial ? (dark ? 0.46 : 0.58) : 1 }
    package var sidebar: NSColor { color("sidebar") }
    package var background: NSColor { color("background") }
    package var terminalBackground: NSColor { color("terminal-bg") }
    package var workspaceBackground: NSColor { color("workspace-bg") }
    package var card: NSColor { color("card") }
    package var border: NSColor { color("border") }
    package var panelBorder: NSColor { color("panel-border") }
    package var primary: NSColor { color("primary") }
    package var destructive: NSColor { color("destructive") }
    package var foreground: Color { Color(nsColor: color("foreground")) }
    package var muted: Color { Color(nsColor: color("muted-foreground")) }
    package var materialTint: Color { Color(nsColor: sidebar).opacity(sidebarOpacity) }
    package var toolbarTint: Color { usesMaterial ? materialTint : Color(nsColor: color("panel-header-bg")) }
    package var panelToolbar: Color { Color(nsColor: color("panel-toolbar-bg")) }
    package var hairline: Color { increaseContrast ? muted : foreground.opacity(0.10) }
    package var selectedRow: Color { foreground.opacity(dark ? 0.13 : 0.11) }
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

    /// The terminal theme this palette recommends, from `PALETTE_TERMINAL_THEMES`.
    package var paletteTerminalThemeId: String {
        guard let variant = ChromeResources.appearance.palettes[palette.rawValue] else {
            fatalError("Appearance.json has no palette named \(palette.rawValue)")
        }
        return variant.terminal
    }

    /// Mirrors `getThemeAwareTerminalTheme` in `src/lib/terminal-config.ts`. The
    /// theme comes from the settings (default `vs-code-dark`); the palette only
    /// harmonises the background in dark mode.
    package func terminalTheme(override: String? = nil) -> ChromeTerminalTheme {
        let themes = ChromeResources.appearance.terminalThemes
        let id = override ?? "vs-code-dark"
        var name = id
        if !dark {
            if id == "vs-code-dark" {
                name = "vs-code-light"
            } else {
                let light = id.replacingOccurrences(of: "-dark", with: "-light")
                if themes[light] != nil { name = light }
            }
        }
        guard var theme = themes[name] else {
            fatalError("Appearance.json has no terminal theme named \(name)")
        }
        if dark, id == "vs-code-dark" || id == paletteTerminalThemeId {
            theme["background"] = tokens["terminal-bg"]
        }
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
        guard let image = image?.copy() as? NSImage else { return nil }
        image.size = NSSize(width: size, height: size)
        return image
    }

    @MainActor
    func view(size: CGFloat) -> some View {
        Group {
            if let image {
                Image(nsImage: image).renderingMode(.template).resizable()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    /// Menu labels render `resizable()` images at their natural size, so a menu
    /// has to size the `NSImage` itself instead of framing it.
    @MainActor
    func menuView(size: CGFloat) -> some View {
        Group {
            if let image = menuImage(size: size) {
                Image(nsImage: image).renderingMode(.template)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
