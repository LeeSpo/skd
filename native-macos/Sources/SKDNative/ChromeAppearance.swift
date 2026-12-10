import AppKit
import Observation
import SwiftUI

package enum ChromeTheme: String, CaseIterable {
    case light = "Light"
    case dark = "Dark"
    case automatic = "Auto (System)"

    var appearance: NSAppearance? {
        switch self {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        case .automatic: nil
        }
    }
}

package enum ChromePalette: String, CaseIterable {
    case cupertino = "Cupertino"
    case system = "System"
}

@MainActor @Observable
package final class ChromeAppearance {
    package var theme = ChromeTheme.dark {
        didSet { applyTheme() }
    }
    package var palette = ChromePalette.cupertino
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

// Values used by the Tauri System and Cupertino palettes in palettes.css and
// the shared translucency rules in tokens.css and workspace.css.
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
    package var sidebar: NSColor {
        shade(palette == .cupertino ? (dark ? 0x242426 : 0xeeeef0) : (dark ? 0x2a2a2a : 0xe8e8e8))
    }
    package var terminalBackground: NSColor {
        shade(dark ? (palette == .cupertino ? 0x161618 : 0x1e1e1e) : 0xffffff)
    }

    var foreground: Color {
        if palette == .system { return (dark ? Color.white : .black).opacity(0.85) }
        return Color(nsColor: shade(dark ? 0xf5f5f7 : 0x1d1d1f))
    }
    var muted: Color {
        if palette == .system { return (dark ? Color.white : .black).opacity(0.6) }
        return Color(nsColor: shade(dark ? 0xb0b0b8 : 0x56565c))
    }
    var materialTint: Color { Color(nsColor: sidebar).opacity(sidebarOpacity) }
    var toolbarTint: Color {
        if usesMaterial || increaseContrast { return materialTint }
        return Color(nsColor: shade(palette == .cupertino ? (dark ? 0x2c2c2e : 0xeeeef0) : (dark ? 0x282828 : 0xf0f0f0)))
    }
    var hairline: Color { increaseContrast ? muted : foreground.opacity(0.10) }
    var selectedRow: Color { foreground.opacity(dark ? 0.13 : 0.11) }
    var tabFill: Color { .white.opacity(dark ? 0.1 : 0.85) }
}

package enum ChromeIcon: String, CaseIterable {
    case hideSidebar = "PanelLeftClose", showSidebar = "PanelLeftOpen"
    case newTab = "ListPlus", maximize = "Maximize2", minimize = "Minimize2"
    case settings = "Settings", terminal = "Terminal", close = "X"
    case quickConnect = "Zap", add = "Plus", search = "Search"
    case folder = "FolderOpen", down = "ChevronDown", server = "Server"

    @MainActor
    private static let images: [ChromeIcon: NSImage] = {
        let name = "SKDNative_SKDNative"
        let bundled = Bundle.main.url(forResource: name, withExtension: "bundle").flatMap(Bundle.init(url:))
        let resources = bundled ?? .module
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
}
