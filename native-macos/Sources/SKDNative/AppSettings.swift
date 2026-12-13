import AppKit
import Foundation
import ImageIO
import Observation
import SKDCodeEditor

package enum TerminalRenderer: String, CaseIterable {
    case metal, coreGraphics
}

/// Defaults shared by `AppSettings` and `SettingsDialog`.
enum AppSettingsDefaults {
    static let theme: ChromeTheme = .dark
    static let palette: ChromePalette = .graphite
    static let terminalThemeId = ChromeColors.followPalette
    static let terminalRenderer: TerminalRenderer = .metal
    static let fontSize: Double = 14
    static let lineHeight: Double = 1.2
    static let cursorStyle = "block"
    static let cursorBlink = true
    static let scrollback = 10_000
    // This tint sits over AppKit's already blurred, shaded material.
    static let allowTransparency = true
    static let opacity: Double = 60
    static let backgroundImageOpacity: Double = 30
    static let backgroundImageBlur: Double = 0
    static let backgroundImagePosition = "cover"
    static let connectionTimeout = 10
    static let keepAliveInterval = 60
    static let autoReconnect = true
    static let hostKeyVerification = true
    static let closeTabShortcut = "⌘+W"
    static let nextTabShortcut = "⌃+Tab"
    static let previousTabShortcut = "⌃+⇧+Tab"
    static let bottomPanelVisible = false
    static let bottomPanelSize: Double = 30
    static let rightPanelVisible = false
    static let rightPanelWidthRange: ClosedRange<Double> = 240...360
    static let sidebarWidthRange: ClosedRange<Double> = 200...360
    static let enableNotifications = true

    static let fontSizeRange: ClosedRange<Double> = 8...32
    static let lineHeightRange: ClosedRange<Double> = 1.0...2.0
    static let opacityRange: ClosedRange<Double> = 10...100
    static let backgroundImageOpacityRange: ClosedRange<Double> = 0...100
    static let backgroundImageBlurRange: ClosedRange<Double> = 0...20
    static let backgroundImagePositions = ["cover", "contain", "center", "tile"]
    /// Bounds the memory needed to read and decode an image.
    static let backgroundImageMaxBytes = 20 * 1024 * 1024
    static let scrollbackRange: ClosedRange<Double> = 1_000...50_000
    static let connectionTimeoutRange: ClosedRange<Double> = 5...120
    static let keepAliveIntervalRange: ClosedRange<Double> = 30...300
    static let bottomPanelSizeRange: ClosedRange<Double> = 0...100
    static let cursorStyles = ["block", "underline", "bar"]

    static let systemFontName = "System (Multilingual)"
    static let installedFontsGroup = "Installed Monospace Fonts"
}

/// User preferences stored in the app’s Application Support directory.
@MainActor @Observable
package final class AppSettings {
    package var theme: ChromeTheme = AppSettingsDefaults.theme
    package var palette: ChromePalette = AppSettingsDefaults.palette
    package var terminalThemeId: String = AppSettingsDefaults.terminalThemeId
    package var terminalRenderer = AppSettingsDefaults.terminalRenderer
    /// `nil` means `System (Multilingual)`.
    package var fontFamily: String?
    package var fontSize: Double = AppSettingsDefaults.fontSize
    package var lineHeight: Double = AppSettingsDefaults.lineHeight
    package var cursorStyle: String = AppSettingsDefaults.cursorStyle
    package var cursorBlink: Bool = AppSettingsDefaults.cursorBlink
    package var scrollback: Int = AppSettingsDefaults.scrollback
    package var allowTransparency: Bool = AppSettingsDefaults.allowTransparency
    package var opacity: Double = AppSettingsDefaults.opacity
    var terminalOpacity: Double { allowTransparency ? opacity / 100 : 1 }
    /// Raw image bytes stored in a sibling file to keep settings saves small.
    package var backgroundImage: Data?
    package var backgroundImageOpacity: Double = AppSettingsDefaults.backgroundImageOpacity
    package var backgroundImageBlur: Double = AppSettingsDefaults.backgroundImageBlur
    package var backgroundImagePosition: String = AppSettingsDefaults.backgroundImagePosition
    package var connectionTimeout: Int = AppSettingsDefaults.connectionTimeout
    package var keepAliveInterval: Int = AppSettingsDefaults.keepAliveInterval
    package var autoReconnect: Bool = AppSettingsDefaults.autoReconnect
    package var hostKeyVerification: Bool = AppSettingsDefaults.hostKeyVerification
    package var closeTabShortcut: String = AppSettingsDefaults.closeTabShortcut
    package var nextTabShortcut: String = AppSettingsDefaults.nextTabShortcut
    package var previousTabShortcut: String = AppSettingsDefaults.previousTabShortcut
    package var bottomPanelVisible = AppSettingsDefaults.bottomPanelVisible
    /// Last open height, as a percentage of the vertical workspace excluding the divider.
    package var bottomPanelSize: Double = AppSettingsDefaults.bottomPanelSize
    package var rightPanelVisible = AppSettingsDefaults.rightPanelVisible
    /// An explicit width in points. Until the first resize, the panel follows the window width.
    package var rightPanelWidth: Double?
    /// An explicit width in points. Until the first resize, the sidebar follows the window width.
    package var sidebarWidth: Double?
    package var monitorPanels: Set<MonitorPanel> = [.overview]
    package var editorOptions = EditorOptions()
    /// `skd-compose-clear-after-send` in `localStorage`. It is not a dialog
    /// field, so the settings draft and Reset to Defaults leave it alone.
    package var composeClearAfterSend = false
    package var enableNotifications = AppSettingsDefaults.enableNotifications

    @ObservationIgnored private let directory: URL
    /// What `terminal-background-image` held the last time it was read or
    /// written, so unrelated saves do not rewrite the image every time.
    @ObservationIgnored private var savedBackgroundImage: Data?
    @ObservationIgnored private var backgroundImageStateLoaded = false

    /// `directory` is the folder that holds `settings.json`; `nil` uses the
    /// app’s Application Support directory.
    package init(directory: URL? = nil) {
        self.directory = directory ?? Self.defaultDirectory
        load()
    }

    /// A detached copy that writes nowhere, used as the settings dialog's draft.
    init(copying other: AppSettings) {
        directory = other.directory
        copyValues(from: other)
    }

    func copyValues(from other: AppSettings) {
        theme = other.theme
        palette = other.palette
        terminalThemeId = other.terminalThemeId
        terminalRenderer = other.terminalRenderer
        fontFamily = other.fontFamily
        fontSize = other.fontSize
        lineHeight = other.lineHeight
        cursorStyle = other.cursorStyle
        cursorBlink = other.cursorBlink
        scrollback = other.scrollback
        allowTransparency = other.allowTransparency
        opacity = other.opacity
        backgroundImage = other.backgroundImage
        backgroundImageOpacity = other.backgroundImageOpacity
        backgroundImageBlur = other.backgroundImageBlur
        backgroundImagePosition = other.backgroundImagePosition
        connectionTimeout = other.connectionTimeout
        keepAliveInterval = other.keepAliveInterval
        autoReconnect = other.autoReconnect
        hostKeyVerification = other.hostKeyVerification
        closeTabShortcut = other.closeTabShortcut
        nextTabShortcut = other.nextTabShortcut
        previousTabShortcut = other.previousTabShortcut
        editorOptions = other.editorOptions
        enableNotifications = other.enableNotifications
        // Panel geometry is deliberately left out: it is not a dialog field, and
        // a draft that predates a resize would otherwise put the panel back.
    }

    // MARK: - Persistence

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Library/Application Support", directoryHint: .isDirectory)
        return base.appending(path: "com.spo.skd.native-prototype", directoryHint: .isDirectory)
    }

    private var fileURL: URL { directory.appending(path: "settings.json") }

    private var backgroundImageURL: URL { directory.appending(path: "terminal-background-image") }

    package func save() {
        var payload: [String: Any] = [
            "theme": theme.rawValue,
            "palette": palette.rawValue,
            "terminalThemeId": terminalThemeId,
            "terminalRenderer": terminalRenderer.rawValue,
            "fontSize": fontSize,
            "lineHeight": lineHeight,
            "cursorStyle": cursorStyle,
            "cursorBlink": cursorBlink,
            "scrollback": scrollback,
            "allowTransparency": allowTransparency,
            "opacity": opacity,
            "backgroundImageOpacity": backgroundImageOpacity,
            "backgroundImageBlur": backgroundImageBlur,
            "backgroundImagePosition": backgroundImagePosition,
            "connectionTimeout": connectionTimeout,
            "keepAliveInterval": keepAliveInterval,
            "autoReconnect": autoReconnect,
            "hostKeyVerification": hostKeyVerification,
            "closeTabShortcut": closeTabShortcut,
            "nextTabShortcut": nextTabShortcut,
            "previousTabShortcut": previousTabShortcut,
            "bottomPanelVisible": bottomPanelVisible,
            "bottomPanelSize": bottomPanelSize,
            "rightPanelVisible": rightPanelVisible,
            "composeClearAfterSend": composeClearAfterSend,
            "enableNotifications": enableNotifications,
            "monitorPanels": monitorPanels.map(\.rawValue).sorted(),
        ]
        if let fontFamily { payload["fontFamily"] = fontFamily }
        if let rightPanelWidth { payload["rightPanelWidth"] = rightPanelWidth }
        if let sidebarWidth { payload["sidebarWidth"] = sidebarWidth }

        do {
            payload["editor"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(editorOptions))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: fileURL, options: .atomic)
        } catch {
            NSLog("skd: could not save settings to %@: %@", fileURL.path, String(describing: error))
        }
        persistBackgroundImage()
    }

    /// Writes or removes the sibling image file, but only when the chosen
    /// image changed since it was last read or written.
    private func persistBackgroundImage() {
        guard backgroundImageStateLoaded, backgroundImage != savedBackgroundImage else { return }
        do {
            if let backgroundImage {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try backgroundImage.write(to: backgroundImageURL, options: .atomic)
            } else if FileManager.default.fileExists(atPath: backgroundImageURL.path) {
                try FileManager.default.removeItem(at: backgroundImageURL)
            }
            savedBackgroundImage = backgroundImage
        } catch {
            NSLog("skd: could not save terminal background image to %@: %@", backgroundImageURL.path, String(describing: error))
        }
    }

    /// Restores every property in memory. Nothing is written; the dialog still
    /// needs an explicit save, exactly like the original modal.
    package func resetToDefaults() {
        theme = AppSettingsDefaults.theme
        palette = AppSettingsDefaults.palette
        terminalThemeId = AppSettingsDefaults.terminalThemeId
        terminalRenderer = AppSettingsDefaults.terminalRenderer
        fontFamily = nil
        fontSize = AppSettingsDefaults.fontSize
        lineHeight = AppSettingsDefaults.lineHeight
        cursorStyle = AppSettingsDefaults.cursorStyle
        cursorBlink = AppSettingsDefaults.cursorBlink
        scrollback = AppSettingsDefaults.scrollback
        allowTransparency = AppSettingsDefaults.allowTransparency
        opacity = AppSettingsDefaults.opacity
        backgroundImage = nil
        backgroundImageOpacity = AppSettingsDefaults.backgroundImageOpacity
        backgroundImageBlur = AppSettingsDefaults.backgroundImageBlur
        backgroundImagePosition = AppSettingsDefaults.backgroundImagePosition
        connectionTimeout = AppSettingsDefaults.connectionTimeout
        keepAliveInterval = AppSettingsDefaults.keepAliveInterval
        autoReconnect = AppSettingsDefaults.autoReconnect
        hostKeyVerification = AppSettingsDefaults.hostKeyVerification
        closeTabShortcut = AppSettingsDefaults.closeTabShortcut
        nextTabShortcut = AppSettingsDefaults.nextTabShortcut
        previousTabShortcut = AppSettingsDefaults.previousTabShortcut
        bottomPanelVisible = AppSettingsDefaults.bottomPanelVisible
        bottomPanelSize = AppSettingsDefaults.bottomPanelSize
        rightPanelVisible = AppSettingsDefaults.rightPanelVisible
        rightPanelWidth = nil
        sidebarWidth = nil
        monitorPanels = [.overview]
        editorOptions = EditorOptions()
        enableNotifications = AppSettingsDefaults.enableNotifications
    }

    /// Resets user preferences exposed in Settings while preserving workspace
    /// panel layout (open drawers, widths, and selected monitor panels).
    package func resetPreferences() {
        theme = AppSettingsDefaults.theme
        palette = AppSettingsDefaults.palette
        terminalThemeId = AppSettingsDefaults.terminalThemeId
        terminalRenderer = AppSettingsDefaults.terminalRenderer
        fontFamily = nil
        fontSize = AppSettingsDefaults.fontSize
        lineHeight = AppSettingsDefaults.lineHeight
        cursorStyle = AppSettingsDefaults.cursorStyle
        cursorBlink = AppSettingsDefaults.cursorBlink
        scrollback = AppSettingsDefaults.scrollback
        allowTransparency = AppSettingsDefaults.allowTransparency
        opacity = AppSettingsDefaults.opacity
        backgroundImage = nil
        backgroundImageOpacity = AppSettingsDefaults.backgroundImageOpacity
        backgroundImageBlur = AppSettingsDefaults.backgroundImageBlur
        backgroundImagePosition = AppSettingsDefaults.backgroundImagePosition
        connectionTimeout = AppSettingsDefaults.connectionTimeout
        keepAliveInterval = AppSettingsDefaults.keepAliveInterval
        autoReconnect = AppSettingsDefaults.autoReconnect
        hostKeyVerification = AppSettingsDefaults.hostKeyVerification
        closeTabShortcut = AppSettingsDefaults.closeTabShortcut
        nextTabShortcut = AppSettingsDefaults.nextTabShortcut
        previousTabShortcut = AppSettingsDefaults.previousTabShortcut
        editorOptions = EditorOptions()
        enableNotifications = AppSettingsDefaults.enableNotifications
    }

    private func load() {
        loadBackgroundImage()
        guard let data = try? Data(contentsOf: fileURL),
              let object = try? JSONSerialization.jsonObject(with: data),
              let json = object as? [String: Any] else { return }

        if let raw = Self.text(json["theme"]), let value = ChromeTheme(rawValue: raw) { theme = value }
        if let raw = Self.text(json["palette"]), let value = ChromePalette(rawValue: raw) { palette = value }
        if let raw = Self.text(json["terminalThemeId"]), Self.selectableThemeIds.contains(raw) {
            terminalThemeId = raw
        }
        if let raw = Self.text(json["terminalRenderer"]), let renderer = TerminalRenderer(rawValue: raw) {
            terminalRenderer = renderer
        }
        if let raw = Self.text(json["fontFamily"]) { fontFamily = Self.validFontName(raw) }
        if let value = Self.number(json["fontSize"]) {
            fontSize = Self.clamp(value, AppSettingsDefaults.fontSizeRange)
        }
        if let value = Self.number(json["lineHeight"]) {
            lineHeight = Self.clamp(value, AppSettingsDefaults.lineHeightRange)
        }
        if let raw = Self.text(json["cursorStyle"]), AppSettingsDefaults.cursorStyles.contains(raw) {
            cursorStyle = raw
        }
        if let value = Self.boolean(json["cursorBlink"]) { cursorBlink = value }
        if let value = Self.number(json["scrollback"]) {
            scrollback = Int(Self.clamp(value, AppSettingsDefaults.scrollbackRange).rounded())
        }
        if let value = Self.boolean(json["allowTransparency"]) { allowTransparency = value }
        if let value = Self.number(json["opacity"]) {
            opacity = Self.clamp(value, AppSettingsDefaults.opacityRange)
        }
        if let value = Self.number(json["backgroundImageOpacity"]) {
            backgroundImageOpacity = Self.clamp(value, AppSettingsDefaults.backgroundImageOpacityRange)
        }
        if let value = Self.number(json["backgroundImageBlur"]) {
            backgroundImageBlur = Self.clamp(value, AppSettingsDefaults.backgroundImageBlurRange)
        }
        if let raw = Self.text(json["backgroundImagePosition"]),
           AppSettingsDefaults.backgroundImagePositions.contains(raw) {
            backgroundImagePosition = raw
        }
        if let value = Self.number(json["connectionTimeout"]) {
            connectionTimeout = Int(Self.clamp(value, AppSettingsDefaults.connectionTimeoutRange).rounded())
        }
        if let value = Self.number(json["keepAliveInterval"]) {
            keepAliveInterval = Int(Self.clamp(value, AppSettingsDefaults.keepAliveIntervalRange).rounded())
        }
        if let value = Self.boolean(json["autoReconnect"]) { autoReconnect = value }
        if let value = Self.boolean(json["hostKeyVerification"]) { hostKeyVerification = value }
        if let raw = Self.text(json["closeTabShortcut"]), Self.isValidShortcut(raw),
           !Self.legacyCloseTabShortcuts.contains(Self.compactShortcut(raw)) {
            closeTabShortcut = raw
        }
        if let raw = Self.text(json["nextTabShortcut"]), Self.isValidShortcut(raw) { nextTabShortcut = raw }
        if let raw = Self.text(json["previousTabShortcut"]), Self.isValidShortcut(raw) {
            previousTabShortcut = raw
        }
        if let value = Self.boolean(json["bottomPanelVisible"]) { bottomPanelVisible = value }
        if let value = Self.number(json["bottomPanelSize"]) {
            if value <= 0 {
                // Older settings could leave the panel marked open at zero height.
                bottomPanelVisible = false
                bottomPanelSize = AppSettingsDefaults.bottomPanelSize
            } else {
                bottomPanelSize = Self.clamp(value, AppSettingsDefaults.bottomPanelSizeRange)
            }
        }
        if let value = Self.boolean(json["rightPanelVisible"]) { rightPanelVisible = value }
        if let value = Self.boolean(json["composeClearAfterSend"]) { composeClearAfterSend = value }
        if let value = Self.boolean(json["enableNotifications"]) { enableNotifications = value }
        if let value = Self.number(json["rightPanelWidth"]) {
            rightPanelWidth = Self.clamp(value, AppSettingsDefaults.rightPanelWidthRange)
        }
        if let value = Self.number(json["sidebarWidth"]) {
            sidebarWidth = Self.clamp(value, AppSettingsDefaults.sidebarWidthRange)
        }
        if let ids = json["monitorPanels"] as? [String] {
            monitorPanels = Set(ids.compactMap(MonitorPanel.init(rawValue:)))
        }
        if let editor = json["editor"] as? [String: Any],
           let data = try? JSONSerialization.data(withJSONObject: editor),
           var options = try? JSONDecoder().decode(EditorOptions.self, from: data) {
            options.fontFamily = options.fontFamily.flatMap(Self.validFontName)
            options.fontSize = Self.clamp(options.fontSize, 10...28)
            if ![2, 4, 8].contains(options.tabSize) { options.tabSize = 2 }
            editorOptions = options
        }
    }

    /// Reads the sibling image file. A missing, oversized or undecodable
    /// file leaves the background unset.
    private func loadBackgroundImage() {
        if let data = try? Data(contentsOf: backgroundImageURL), Self.isValidBackgroundImage(data) {
            backgroundImage = data
            savedBackgroundImage = data
        }
        backgroundImageStateLoaded = true
    }

    package static let backgroundImageMaxBytes = AppSettingsDefaults.backgroundImageMaxBytes

    /// `backgroundImageMaxBytes`, plus a real decode so a renamed text
    /// file cannot become a phantom background.
    package static func isValidBackgroundImage(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= AppSettingsDefaults.backgroundImageMaxBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil
        else { return false }
        return true
    }

    package var hasBackgroundImage: Bool { backgroundImage?.isEmpty == false }

    package var visibleBackgroundImage: Data? {
        hasBackgroundImage && backgroundImageOpacity > 0 ? backgroundImage : nil
    }

    // MARK: - Terminal themes

    /// Only change the draft's color and material preferences.
    func applyGraphitePreset() {
        theme = .dark
        palette = .graphite
        terminalThemeId = ChromeColors.followPalette
        allowTransparency = true
        opacity = AppSettingsDefaults.opacity
    }

    package static var terminalThemeOptions: [(id: String, name: String)] {
        [
            (ChromeColors.followPalette, "Follow Workspace Palette"),
            ("graphite", "Graphite"),
            ("vs-code-dark", "VS Code Dark"),
            ("monokai", "Monokai"),
            ("solarized-dark", "Solarized Dark"),
            ("solarized-light", "Solarized Light"),
            ("dracula", "Dracula"),
            ("one-dark", "One Dark"),
            ("nord", "Nord"),
            ("gruvbox-dark", "Gruvbox Dark"),
            ("tokyo-night", "Tokyo Night"),
            ("matrix", "Matrix"),
        ]
    }

    private static let selectableThemeIds: Set<String> = Set(terminalThemeOptions.map { $0.id })

    // MARK: - Fonts

    /// Installed monospace families through the UniFFI export, which calls
    /// AppKit and therefore has to run on the main thread.
    package static func installedMonospaceFonts() -> [String] {
        let families: [String]
        do {
            families = try nativeMonospaceFamilies()
        } catch {
            NSLog("skd: could not list monospace fonts: %@", String(describing: error))
            return []
        }
        var byName: [String: String] = [:]
        for family in families where validFontName(family) != nil {
            // `byName.set(name.toLowerCase(), name)` keeps the last spelling.
            byName[family.lowercased()] = family
        }
        return byName.values.sorted { $0.localizedCompare($1) == .orderedAscending }
    }

    // MARK: - Validation helpers

    private static func validFontName(_ value: String) -> String? {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        return value
    }

    private static func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }

    private static func text(_ value: Any?) -> String? { value as? String }

    private static func number(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber:
            let value = number.doubleValue
            return value.isFinite ? value : nil
        case let string as String:
            return Double(string).flatMap { $0.isFinite ? $0 : nil }
        default:
            return nil
        }
    }

    private static func boolean(_ value: Any?) -> Bool? {
        switch value {
        case let number as NSNumber: return number.boolValue
        case let string as String:
            switch string.lowercased() {
            case "true", "yes", "1": return true
            case "false", "no", "0": return false
            default: return nil
            }
        default:
            return nil
        }
    }

    /// A shortcut is usable when it includes a non-modifier key.
    private static func isValidShortcut(_ value: String) -> Bool {
        let parts = value.split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return false }
        for part in parts {
            let normalized = part.lowercased()
            if part == "⌃" || normalized == "ctrl" || normalized == "control" || normalized == "cmdorctrl" { continue }
            if part == "⇧" || normalized == "shift" { continue }
            if part == "⌥" || normalized == "alt" || normalized == "option" { continue }
            if part == "⌘" || normalized == "meta" || normalized == "cmd" || normalized == "command"
                || normalized == "super" { continue }
            return true
        }
        return false
    }

    private static func compactShortcut(_ value: String) -> String {
        value.replacingOccurrences(of: "\\s+", with: "", options: .regularExpression).lowercased()
    }

    /// Close-tab bindings that used to steal ⌘W from the menu fall back to ⌘+W.
    private static let legacyCloseTabShortcuts: Set<String> = ["ctrl+w", "cmdorctrl+w"]
}
