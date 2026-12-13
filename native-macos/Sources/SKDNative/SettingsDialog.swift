import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SKDCodeEditor

/// Tokens `ChromeColors` does not expose (`popover`, `panel-header-bg`,
/// `surface-hover`, …), resolved from the same generated `Appearance.json`.
private struct DialogTokens {
    private let colors: ChromeColors

    init(_ colors: ChromeColors) { self.colors = colors }

    func color(_ token: String) -> Color {
        guard let raw = tokens[token] else { return Color(nsColor: .windowBackgroundColor) }
        return Color(nsColor: ChromeColorValue.color(raw))
    }

    /// Background for grouped controls.
    var groupedBackground: Color {
        Color(nsColor: ChromeColorValue.color(colors.dark ? "rgb(255 255 255 / 0.05)" : "#f2f2f7"))
    }

    private var tokens: [String: String] {
        guard let variant = ChromeResources.appearance.palettes[colors.palette.rawValue] else { return [:] }
        return colors.dark ? variant.dark : variant.light
    }
}

private extension TerminalRenderer {
    var label: String {
        switch self {
        case .metal: "Metal (GPU Accelerated)"
        case .coreGraphics: "Core Graphics (CPU)"
        }
    }
}

private struct Choice: Identifiable, Hashable {
    let id: String
    let name: String
}

@MainActor
package struct SettingsDialog: View {
    private enum Tab: String, CaseIterable, Hashable {
        case appearance, terminal, editor, connection, security, keyboard, advanced

        var label: String {
            switch self {
            case .appearance: "Appearance"
            case .terminal: "Terminal"
            case .editor: "Editor"
            case .connection: "Connection"
            case .security: "Security"
            case .keyboard: "Keyboard"
            case .advanced: "Advanced"
            }
        }

        var icon: ChromeIcon {
            switch self {
            case .appearance: .palette
            case .terminal: .terminal
            case .editor: .code
            case .connection: .portForwarding
            case .security: .shield
            case .keyboard: .keyboard
            case .advanced: .monitor
            }
        }
    }

    private static let cursorStyles = [
        Choice(id: "block", name: "Block"),
        Choice(id: "underline", name: "Underline"),
        Choice(id: "bar", name: "Bar"),
    ]

    private static let imagePositions = [
        Choice(id: "cover", name: "Cover (fill & crop)"),
        Choice(id: "contain", name: "Contain (fit inside)"),
        Choice(id: "center", name: "Center (original size)"),
        Choice(id: "tile", name: "Tile (repeat)"),
    ]

    private let settings: AppSettings
    private let appearance: ChromeAppearance
    private let onCheckForUpdates: () -> Void
    private let onClose: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var draft: AppSettings
    @State private var originalTheme: ChromeTheme
    @State private var originalPalette: ChromePalette
    @State private var activeTab: Tab = .appearance
    @State private var installedFonts: [String]?
    @State private var showingResetConfirmation = false
    @State private var backgroundImageError: String?
    @State private var closed = false

    package init(settings: AppSettings,
                 appearance: ChromeAppearance,
                 onCheckForUpdates: @escaping () -> Void = {},
                 onClose: @escaping () -> Void) {
        self.settings = settings
        self.appearance = appearance
        self.onCheckForUpdates = onCheckForUpdates
        self.onClose = onClose
        _draft = State(initialValue: AppSettings(copying: settings))
        _originalTheme = State(initialValue: appearance.theme)
        _originalPalette = State(initialValue: appearance.palette)
    }

    package var body: some View {
        let colors = ChromeColors(palette: appearance.palette, dark: scheme == .dark,
                                  reduceTransparency: reduceTransparency,
                                  increaseContrast: contrast == .increased)
        let tokens = DialogTokens(colors)
        GeometryReader { geometry in
            ZStack {
                // Radix closes the dialog on a pointer-down outside the sheet.
                Color.black.opacity(0.15)
                    .onTapGesture { cancel() }
                sheet(colors, tokens)
                    .frame(width: min(896, geometry.size.width), height: geometry.size.height * 0.85)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .font(Typography.Token.body.font)
        .foregroundStyle(colors.foreground)
        .onAppear {
            if installedFonts == nil { installedFonts = AppSettings.installedMonospaceFonts() }
        }
        .onChange(of: draft.terminalOpacity) { _, opacity in
            appearance.previewTerminalOpacity = opacity
        }
        .onChange(of: draft.terminalThemeId) { _, id in
            appearance.previewTerminalThemeId = id
        }
        .onDisappear {
            appearance.previewTerminalOpacity = nil
            appearance.previewTerminalThemeId = nil
        }
        .onExitCommand { cancel() }
        .confirmationDialog("Are you sure you want to reset all settings to defaults?",
                            isPresented: $showingResetConfirmation, titleVisibility: .visible) {
            Button("Reset to Defaults", role: .destructive) { resetDraft() }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Frame

    private func sheet(_ colors: ChromeColors, _ tokens: DialogTokens) -> some View {
        VStack(spacing: 0) {
            header(colors, tokens)
            HStack(spacing: 0) {
                navigation(colors, tokens)
                contentPane(colors, tokens)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer(colors, tokens)
        }
        .background(tokens.color("popover"))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .strokeBorder(Color(nsColor: colors.border), lineWidth: 1))
        .shadow(color: .black.opacity(0.16), radius: 14, y: 8)
    }

    private func header(_ colors: ChromeColors, _ tokens: DialogTokens) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ChromeIcon.settings.view(size: 16).foregroundStyle(colors.muted)
                Text("Settings & Preferences").font(Typography.Token.sheetTitle.font)
            }
            Text("Customize your SSH client experience and preferences")
                .font(Typography.Token.dense.font)
                .foregroundStyle(colors.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 20)
        .padding(.trailing, 48)
        .padding(.vertical, 16)
        .background(tokens.color("panel-header-bg"))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color(nsColor: colors.panelBorder)).frame(height: 1)
        }
        .overlay(alignment: .topTrailing) {
            DialogCloseButton(colors: colors, tokens: tokens) { cancel() }
                .padding(12)
        }
    }

    private func navigation(_ colors: ChromeColors, _ tokens: DialogTokens) -> some View {
        ScrollView {
            VStack(spacing: 6) {
                ForEach(Tab.allCases, id: \.self) { tab in
                    DialogNavRow(label: tab.label, icon: tab.icon, selected: activeTab == tab,
                                 colors: colors, tokens: tokens) { activeTab = tab }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
        }
        .frame(width: 224)
        .background(tokens.color("sidebar"))
        .overlay(alignment: .trailing) {
            Rectangle().fill(Color(nsColor: colors.panelBorder)).frame(width: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Settings & Preferences")
    }

    private func contentPane(_ colors: ChromeColors, _ tokens: DialogTokens) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(activeTab.label)
                .font(Typography.Token.pageTitle.font)
                .padding(.top, 20)
                .padding(.horizontal, 20)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch activeTab {
                    case .appearance: appearanceTab(colors, tokens)
                    case .terminal: terminalTab(colors, tokens)
                    case .editor: editorTab(colors, tokens)
                    case .connection: connectionTab(colors, tokens)
                    case .security: securityTab(colors, tokens)
                    case .keyboard: keyboardTab(colors, tokens)
                    case .advanced: advancedTab(colors, tokens)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func footer(_ colors: ChromeColors, _ tokens: DialogTokens) -> some View {
        HStack(spacing: 8) {
            Button("Reset to Defaults") { showingResetConfirmation = true }
                .buttonStyle(.borderless)
            Spacer(minLength: 8)
            Button("Cancel") { cancel() }
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)
            Button {
                save()
            } label: {
                Text("Save Settings").frame(minWidth: 120)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(nsColor: colors.primary))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(tokens.color("panel-toolbar-bg"))
        .overlay(alignment: .top) {
            Rectangle().fill(Color(nsColor: colors.panelBorder)).frame(height: 1)
        }
    }

    // MARK: - Appearance

    private func appearanceTab(_ colors: ChromeColors, _ tokens: DialogTokens) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            section("Interface Colors", colors, tokens) {
                VStack(alignment: .leading, spacing: 8) {
                    fieldLabel("Application Theme")
                    Picker("Application Theme", selection: themeBinding) {
                        ForEach(ChromeTheme.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        fieldLabel("Workspace Color Palette")
                        Spacer()
                        Button("Use Graphite Preset") {
                            draft.applyGraphitePreset()
                            appearance.theme = draft.theme
                            appearance.palette = draft.palette
                        }
                        .controlSize(.small)
                        .help("Dark Graphite, matching terminal colors and 60% opacity")
                    }
                    Text("The Graphite preset uses dark mode, matching terminal colors and 60% opacity. Pick a palette below to change just the workspace.")
                        .font(Typography.Token.dense.font)
                        .foregroundStyle(colors.muted)
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                              spacing: 8) {
                        ForEach(ChromePalette.allCases, id: \.self) { palette in
                            DialogPaletteCard(palette: palette, selected: draft.palette == palette,
                                              colors: colors, tokens: tokens) { select(palette) }
                        }
                    }
                }
            }

            section("Terminal Colors & Background",
                    footer: "Choose terminal colors and backgrounds here. Fonts and terminal behavior are configured in Terminal.",
                    colors, tokens) {
                VStack(alignment: .leading, spacing: 8) {
                    fieldLabel("Color Theme")
                    DialogMenu(title: terminalThemeName(colors), colors: colors, tokens: tokens) {
                        ForEach(AppSettings.terminalThemeOptions.map { Choice(id: $0.id, name: $0.name) }) { choice in
                            if choice.id == "graphite" { Divider() }
                            Button(choice.name) { draft.terminalThemeId = choice.id }
                        }
                    }
                }
                toggleRow("Allow Transparency",
                          description: "Show a blurred backdrop through the terminal. Lower the opacity for more glass.",
                          isOn: transparencyBinding, disabled: transparencyBlocked, colors)
                if transparencyBlocked {
                    Text("Turn off Reduce Transparency or Increase Contrast in System Settings to use a translucent terminal.")
                        .font(Typography.Token.secondary.font)
                        .foregroundStyle(colors.muted)
                }
                if draft.allowTransparency && !transparencyBlocked {
                    sliderRow("Opacity: \(Int(draft.opacity.rounded()))%", value: binding(\.opacity),
                              range: AppSettingsDefaults.opacityRange, step: 5)
                }
                Divider()
                backgroundImageControls(colors, tokens)
                Divider()
                terminalPreview(colors, tokens)
            }

            section("Editor Colors",
                    footer: "Choose an editor theme independently of the interface and terminal.",
                    colors, tokens) {
                VStack(alignment: .leading, spacing: 8) {
                    fieldLabel("Theme")
                    DialogMenu(title: draft.editorOptions.theme.title, colors: colors, tokens: tokens) {
                        ForEach(EditorThemeChoice.allCases, id: \.self) { theme in
                            Button(theme.title) { draft.editorOptions.theme = theme }
                        }
                    }
                }
            }
        }
    }

    /// Mirrors the Background Image section of `settings-modal.tsx`: upload
    /// or change the image, remove it, then tune opacity, blur and position.
    private func backgroundImageControls(_ colors: ChromeColors, _ tokens: DialogTokens) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Background Image").font(Typography.Token.groupTitle.font)
            HStack(spacing: 8) {
                Button { chooseBackgroundImage() } label: {
                    HStack(spacing: 8) {
                        ChromeIcon.upload.view(size: 16)
                        Text(draft.hasBackgroundImage ? "Change Image" : "Upload Image")
                    }
                }
                .buttonStyle(.bordered)
                if draft.hasBackgroundImage {
                    Button(role: .destructive) {
                        draft.backgroundImage = nil
                        backgroundImageError = nil
                    } label: {
                        HStack(spacing: 8) {
                            ChromeIcon.close.view(size: 16)
                            Text("Remove")
                        }
                    }
                    .buttonStyle(.borderless)
                }
            }
            if let backgroundImageError {
                Text(backgroundImageError)
                    .font(Typography.Token.secondary.font)
                    .foregroundStyle(Color(nsColor: colors.destructive))
            }
            if let backgroundImage = draft.backgroundImage {
                HStack(alignment: .top, spacing: 12) {
                    TerminalBackgroundImage(data: backgroundImage, opacityPercent: 100, blur: 0, position: "cover")
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(tokens.color("input"), lineWidth: 0.5))
                        .accessibilityHidden(true)
                    Text("Background image will be displayed behind the terminal text. Adjust opacity and blur for better readability.")
                        .font(Typography.Token.secondary.font)
                        .foregroundStyle(colors.muted)
                }
                sliderRow("Image Opacity: \(Int(draft.backgroundImageOpacity.rounded()))%",
                          value: binding(\.backgroundImageOpacity),
                          range: AppSettingsDefaults.backgroundImageOpacityRange, step: 5)
                sliderRow("Image Blur: \(Int(draft.backgroundImageBlur.rounded()))px",
                          value: binding(\.backgroundImageBlur), range: 0...20, step: 1)
                VStack(alignment: .leading, spacing: 8) {
                    fieldLabel("Image Position")
                    DialogMenu(title: imagePositionName, colors: colors, tokens: tokens) {
                        ForEach(Self.imagePositions) { choice in
                            Button(choice.name) { draft.backgroundImagePosition = choice.id }
                        }
                    }
                }
            }
        }
    }

    private var imagePositionName: String {
        Self.imagePositions.first { $0.id == draft.backgroundImagePosition }?.name
            ?? draft.backgroundImagePosition
    }

    private func chooseBackgroundImage() {
        let panel = NSOpenPanel()
        panel.title = "Choose Background Image"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.canCreateDirectories = false
        let load: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            loadBackgroundImage(from: url)
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: load)
        } else {
            load(panel.runModal())
        }
    }

    private func loadBackgroundImage(from url: URL) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            backgroundImageError = "Could not read the selected image."
            return
        }
        // Reject oversized files before decoding them; the wording is
        // derived from the cap so it cannot drift from the constant.
        guard data.count <= AppSettingsDefaults.backgroundImageMaxBytes else {
            backgroundImageError = "Image must be less than \(AppSettingsDefaults.backgroundImageMaxBytes / (1024 * 1024))MB"
            return
        }
        guard AppSettings.isValidBackgroundImage(data) else {
            backgroundImageError = "Choose a valid image file."
            return
        }
        draft.backgroundImage = data
        backgroundImageError = nil
    }

    /// Renders the sample lines with the draft’s theme, font and opacity.
    private func terminalPreview(_ colors: ChromeColors, _ tokens: DialogTokens) -> some View {
        let theme = colors.terminalTheme(override: draft.terminalThemeId)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text("user@host ").foregroundStyle(Color(nsColor: theme.ansi[2]))
                Text("~/api ").foregroundStyle(Color(nsColor: theme.ansi[4]))
                Text("$ tail server.log")
            }
            HStack(spacing: 0) {
                Text("14:21:03  ").foregroundStyle(Color(nsColor: theme.ansi[8]))
                Text("INFO  ").foregroundStyle(Color(nsColor: theme.ansi[6]))
                Text("Listening on ")
                Text("127.0.0.1:8080").background(Color(nsColor: theme.selection))
            }
            HStack(spacing: 0) {
                Text("14:22:16  ").foregroundStyle(Color(nsColor: theme.ansi[8]))
                Text("WARN  ").foregroundStyle(Color(nsColor: theme.ansi[3]))
                Text("Slow query")
            }
            HStack(spacing: 0) {
                Text("$ ")
                Text(" ").background(Color(nsColor: theme.cursor))
            }
        }
        .font(previewFont)
        .foregroundStyle(Color(nsColor: theme.foreground))
        .lineSpacing(CGFloat(max(0, draft.lineHeight - 1) * draft.fontSize))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background {
            ZStack {
                Color(nsColor: theme.background)
                    .opacity(colors.usesMaterial ? draft.terminalOpacity : 1)
                if let backgroundImage = draft.visibleBackgroundImage {
                    TerminalBackgroundImage(data: backgroundImage,
                                            opacityPercent: draft.backgroundImageOpacity,
                                            blur: draft.backgroundImageBlur,
                                            position: draft.backgroundImagePosition)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(tokens.color("muted"), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Terminal preview")
    }

    private var previewFont: Font {
        if let name = draft.fontFamily,
           let font = NSFont(name: name, size: CGFloat(draft.fontSize)) {
            return Font(font)
        }
        return .system(size: CGFloat(draft.fontSize), design: .monospaced)  // typography:exempt previews the user's font setting
    }

    // MARK: - Terminal

    private func terminalTab(_ colors: ChromeColors, _ tokens: DialogTokens) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Button("Go to Appearance settings") { activeTab = .appearance }
                .buttonStyle(.link)
            section("Terminal Text & Behavior",
                    footer: "Saving applies the renderer to all terminals. If Metal is unavailable, terminals use Core Graphics.",
                    colors, tokens) {
                VStack(alignment: .leading, spacing: 8) {
                    fieldLabel("Renderer")
                    DialogMenu(title: draft.terminalRenderer.label, colors: colors, tokens: tokens) {
                        ForEach(TerminalRenderer.allCases, id: \.self) { renderer in
                            Button(renderer.label) { draft.terminalRenderer = renderer }
                        }
                    }
                    .accessibilityLabel("Renderer")
                    .accessibilityValue(draft.terminalRenderer.label)
                }
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        fieldLabel("Font Family")
                        fontMenu(colors, tokens)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    sliderRow("Font Size: \(Int(draft.fontSize.rounded()))px", value: binding(\.fontSize),
                              range: 8...32, step: 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                sliderRow("Line Height: \(draft.lineHeight.formatted(.number.precision(.fractionLength(0...1))))",
                          value: binding(\.lineHeight), range: 1.0...2.0, step: 0.1)
                VStack(alignment: .leading, spacing: 8) {
                    fieldLabel("Cursor Style")
                    DialogMenu(title: cursorStyleName, colors: colors, tokens: tokens) {
                        ForEach(Self.cursorStyles) { style in
                            Button(style.name) { draft.cursorStyle = style.id }
                        }
                    }
                }
                sliderRow("Scrollback Lines: \(draft.scrollback.formatted())", value: intBinding(\.scrollback),
                          range: 1_000...50_000, step: 1_000)
                Divider()
                toggleRow("Cursor Blink", description: "Enable cursor blinking animation",
                          isOn: binding(\.cursorBlink), colors)
                terminalPreview(colors, tokens)
            }
        }
    }

    private func fontMenu(_ colors: ChromeColors, _ tokens: DialogTokens) -> some View {
        let selected = draft.fontFamily
        let matching = installedFonts?.first { $0.caseInsensitiveCompare(selected ?? "") == .orderedSame }
        let title: String
        if let selected {
            if let matching {
                title = matching
            } else {
                title = installedFonts == nil ? selected : "\(selected) (Unavailable)"
            }
        } else {
            title = AppSettingsDefaults.systemFontName
        }
        return DialogMenu(title: title, colors: colors, tokens: tokens) {
            Button(AppSettingsDefaults.systemFontName) { draft.fontFamily = nil }
            if let selected, matching == nil {
                Button(installedFonts == nil ? selected : "\(selected) (Unavailable)") {}
                    .disabled(true)
            }
            if let installedFonts, !installedFonts.isEmpty {
                Section(AppSettingsDefaults.installedFontsGroup) {
                    ForEach(installedFonts, id: \.self) { font in
                        Button(font) { draft.fontFamily = font }
                    }
                }
            }
        }
    }

    // MARK: - Editor

    private func editorTab(_ colors: ChromeColors, _ tokens: DialogTokens) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Button("Go to Appearance settings") { activeTab = .appearance }
                .buttonStyle(.link)
            section("Code Editor",
                    footer: "Configure the embedded text editor used for viewing and editing remote files.",
                    colors, tokens) {
                VStack(alignment: .leading, spacing: 8) {
                    fieldLabel("Font Family")
                    DialogMenu(title: draft.editorOptions.fontFamily ?? AppSettingsDefaults.systemFontName,
                               colors: colors, tokens: tokens) {
                        Button(AppSettingsDefaults.systemFontName) { draft.editorOptions.fontFamily = nil }
                        if let installedFonts, !installedFonts.isEmpty {
                            Section(AppSettingsDefaults.installedFontsGroup) {
                                ForEach(installedFonts, id: \.self) { font in
                                    Button(font) { draft.editorOptions.fontFamily = font }
                                }
                            }
                        }
                    }
                }
                HStack(alignment: .top, spacing: 16) {
                    sliderRow("Font Size: \(Int(draft.editorOptions.fontSize))pt",
                              value: binding(\.editorOptions.fontSize), range: 10...28, step: 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 8) {
                        fieldLabel("Tab Size")
                        DialogMenu(title: "\(draft.editorOptions.tabSize) spaces", colors: colors, tokens: tokens) {
                            ForEach([2, 4, 8], id: \.self) { size in
                                Button("\(size) spaces") { draft.editorOptions.tabSize = size }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                toggleRow("Line Numbers", description: "Show line numbers in the gutter",
                          isOn: binding(\.editorOptions.lineNumbers), colors)
                toggleRow("Word Wrap", description: "Soft-wrap long lines to fit the viewport",
                          isOn: binding(\.editorOptions.wordWrap), colors)
                toggleRow("Highlight Active Line",
                          description: "Visually highlight the line where the cursor is",
                          isOn: binding(\.editorOptions.highlightActiveLine), colors)
                toggleRow("Code Folding", description: "Show fold/unfold arrows in the gutter",
                          isOn: binding(\.editorOptions.foldGutter), colors)
                toggleRow("Bracket Matching",
                          description: "Highlight matching brackets when the cursor is next to one",
                          isOn: binding(\.editorOptions.bracketMatching), colors)
            }
        }
    }

    // MARK: - Connection, security, keyboard, advanced

    private func connectionTab(_ colors: ChromeColors, _ tokens: DialogTokens) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            section("Connection Settings", footer: "Configure default connection behavior and timeouts.",
                    colors, tokens) {
                sliderRow("Connection Timeout: \(draft.connectionTimeout)s",
                          value: intBinding(\.connectionTimeout), range: 5...120, step: 5)
                sliderRow("Keep Alive Interval: \(draft.keepAliveInterval)s",
                          value: intBinding(\.keepAliveInterval), range: 30...300, step: 30)
                toggleRow("Auto Reconnect", description: "Automatically reconnect when connection is lost",
                          isOn: binding(\.autoReconnect), colors)
            }
        }
    }

    private func securityTab(_ colors: ChromeColors, _ tokens: DialogTokens) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            section("Security Settings", footer: "Configure security options and authentication settings.",
                    colors, tokens) {
                toggleRow("Host Key Verification", description: "Verify SSH host keys for enhanced security",
                          isOn: binding(\.hostKeyVerification), colors)
            }
        }
    }

    private func keyboardTab(_ colors: ChromeColors, _ tokens: DialogTokens) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            section("Keyboard Shortcuts", footer: "Customize keyboard shortcuts for common actions.",
                    colors, tokens) {
                VStack(alignment: .leading, spacing: 8) {
                    fieldLabel("Close Tab")
                    TextField("Close Tab", text: binding(\.closeTabShortcut),
                              prompt: Text(AppSettingsDefaults.closeTabShortcut))
                        .textFieldStyle(.roundedBorder)
                }
                VStack(alignment: .leading, spacing: 8) {
                    fieldLabel("Next Tab")
                    TextField("Next Tab", text: binding(\.nextTabShortcut),
                              prompt: Text(AppSettingsDefaults.nextTabShortcut))
                        .textFieldStyle(.roundedBorder)
                }
                VStack(alignment: .leading, spacing: 8) {
                    fieldLabel("Previous Tab")
                    TextField("Previous Tab", text: binding(\.previousTabShortcut),
                              prompt: Text(AppSettingsDefaults.previousTabShortcut))
                        .textFieldStyle(.roundedBorder)
                }
                Text("Shortcut changes apply after you save, including while a terminal is focused. They do not change the shortcuts shown in the macOS menu. Close in the menu stays ⌘W. Tab switching uses ⌃ so it does not take over ⌘Tab.")
                    .font(Typography.Token.dense.font)
                    .foregroundStyle(colors.muted)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(tokens.color("muted"), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func advancedTab(_ colors: ChromeColors, _ tokens: DialogTokens) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            section("Notifications", colors, tokens) {
                toggleRow("Enable Notifications",
                          description: "Show in-app toasts for successes, failures, and other events. Turning this off hides those toasts.",
                          isOn: binding(\.enableNotifications), colors)
            }
            section("Updates", colors, tokens) {
                Button("Check for Updates", action: onCheckForUpdates)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - Building blocks

    private func section<Content: View>(_ title: String, footer: String? = nil,
                                        _ colors: ChromeColors, _ tokens: DialogTokens,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(Typography.Token.secondarySemibold.font)
                .foregroundStyle(colors.muted)
                .padding(.horizontal, 12)
            VStack(alignment: .leading, spacing: 16) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(tokens.groupedBackground, in: RoundedRectangle(cornerRadius: 10))
            if let footer {
                Text(footer)
                    .font(Typography.Token.secondary.font)
                    .foregroundStyle(colors.muted)
                    .padding(.horizontal, 12)
            }
        }
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text).font(Typography.Token.bodyMedium.font)
    }

    private func sliderRow(_ label: String, value: Binding<Double>, range: ClosedRange<Double>,
                           step: Double) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            fieldLabel(label)
            Slider(value: value, in: range, step: step)
                .accessibilityLabel(label)
        }
    }

    private func toggleRow(_ label: String, description: String? = nil, isOn: Binding<Bool>,
                           disabled: Bool = false, _ colors: ChromeColors) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                fieldLabel(label)
                if let description {
                    Text(description)
                        .font(Typography.Token.dense.font)
                        .foregroundStyle(colors.muted)
                }
            }
            Spacer(minLength: 8)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(disabled)
                .accessibilityLabel(label)
        }
    }

    // MARK: - Draft plumbing

    private var transparencyBlocked: Bool { reduceTransparency || contrast == .increased }

    private func terminalThemeName(_ colors: ChromeColors) -> String {
        let options = AppSettings.terminalThemeOptions
        let id = draft.terminalThemeId
        let title = options.first { $0.id == id }?.name ?? id
        let resolved = colors.resolvedTerminalThemeId(id)
        guard resolved != id else { return title }
        let name = options.first { $0.id == resolved }?.name ?? "VS Code Light"
        return "\(title) · \(name)"
    }

    private var cursorStyleName: String {
        Self.cursorStyles.first { $0.id == draft.cursorStyle }?.name ?? draft.cursorStyle
    }

    private func binding<T>(_ keyPath: ReferenceWritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(get: { draft[keyPath: keyPath] }, set: { draft[keyPath: keyPath] = $0 })
    }

    private func intBinding(_ keyPath: ReferenceWritableKeyPath<AppSettings, Int>) -> Binding<Double> {
        Binding(get: { Double(draft[keyPath: keyPath]) },
                set: { draft[keyPath: keyPath] = Int($0.rounded()) })
    }

    /// Theme and palette preview live, like `applyTheme` in the original.
    private var themeBinding: Binding<ChromeTheme> {
        Binding(get: { draft.theme }, set: { draft.theme = $0; appearance.theme = $0 })
    }

    private var transparencyBinding: Binding<Bool> {
        Binding(get: { draft.allowTransparency && !transparencyBlocked },
                set: { enabled in
                    if enabled && draft.opacity == 100 { draft.opacity = AppSettingsDefaults.opacity }
                    draft.allowTransparency = enabled
                })
    }

    private func select(_ palette: ChromePalette) {
        draft.palette = palette
        appearance.palette = palette
    }

    private func resetDraft() {
        draft.resetToDefaults()
        backgroundImageError = nil
        appearance.theme = draft.theme
        appearance.palette = draft.palette
    }

    private func cancel() {
        guard !closed else { return }
        closed = true
        appearance.theme = originalTheme
        appearance.palette = originalPalette
        onClose()
    }

    private func save() {
        guard !closed else { return }
        closed = true
        settings.copyValues(from: draft)
        settings.save()
        onClose()
    }
}

@MainActor
private struct DialogCloseButton: View {
    let colors: ChromeColors
    let tokens: DialogTokens
    let action: () -> Void
    @State private var hovering = false

    init(colors: ChromeColors, tokens: DialogTokens, action: @escaping () -> Void) {
        self.colors = colors
        self.tokens = tokens
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            ChromeIcon.close.view(size: 16)
                .frame(width: 28, height: 28)
                .background(Circle().fill(hovering ? tokens.color("surface-hover") : Color.clear))
                .foregroundStyle(hovering ? colors.foreground : colors.muted)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("Close")
    }
}

@MainActor
private struct DialogNavRow: View {
    let label: String
    let icon: ChromeIcon
    let selected: Bool
    let colors: ChromeColors
    let tokens: DialogTokens
    let action: () -> Void
    @State private var hovering = false

    init(label: String, icon: ChromeIcon, selected: Bool, colors: ChromeColors,
         tokens: DialogTokens, action: @escaping () -> Void) {
        self.label = label
        self.icon = icon
        self.selected = selected
        self.colors = colors
        self.tokens = tokens
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                icon.view(size: 16)
                Text(label).font(Typography.Token.body.font)
                Spacer(minLength: 0)
            }
            .foregroundStyle(selected || hovering ? colors.foreground : colors.muted)
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? tokens.color("surface-selected")
                          : (hovering ? tokens.color("surface-hover") : Color.clear))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

@MainActor
private struct DialogPaletteCard: View {
    let palette: ChromePalette
    let selected: Bool
    let colors: ChromeColors
    let tokens: DialogTokens
    let action: () -> Void
    @State private var hovering = false

    init(palette: ChromePalette, selected: Bool, colors: ChromeColors, tokens: DialogTokens,
         action: @escaping () -> Void) {
        self.palette = palette
        self.selected = selected
        self.colors = colors
        self.tokens = tokens
        self.action = action
    }

    private static let swatches: [ChromePalette: [String]] = [
        .system: ["#FFFFFF", "#1E1E1E", "var(--system-accent, #007AFF)"],
        .graphite: ["#181818", "#212121", "#8AB4F8"],
        .midnight: ["#07101F", "#14223A", "#6B9BFA"],
        .nordic: ["#20262F", "#303947", "#88C0D0"],
        .cupertino: ["#F5F5F7", "#1C1C1E", "#0A84FF"],
    ]

    private var summary: String {
        switch palette {
        case .system: "Uses your macOS accent color. Light and dark follow the application theme above."
        case .graphite: "Cursor-inspired neutrals with a soft blue accent"
        case .midnight: "Deep navy with cool indigo highlights"
        case .nordic: "Soft slate with calm arctic cyan"
        case .cupertino: "macOS-inspired neutrals with a fixed blue accent"
        }
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(Self.swatches[palette] ?? [], id: \.self) { raw in
                        Color(nsColor: ChromeColorValue.color(raw))
                            .frame(maxWidth: .infinity)
                            .frame(height: 28)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
                .padding(.bottom, 8)

                Text(palette.title).font(Typography.Token.subheadMedium.font)
                Text(summary)
                    .font(Typography.Token.dense.font)
                    .foregroundStyle(colors.muted)
                    .padding(.top, 2)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? tokens.color("surface-selected")
                          : (hovering ? tokens.color("surface-hover") : tokens.color("card")))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(selected ? Color(nsColor: colors.primary) : Color(nsColor: colors.border),
                                  lineWidth: 1)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(selected ? Color(nsColor: colors.primary).opacity(0.5) : Color.clear,
                                  lineWidth: 2)
                    .padding(-2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A select-style dropdown shaped like the original `SelectTrigger`.
@MainActor
private struct DialogMenu<Content: View>: View {
    let title: String
    let colors: ChromeColors
    let tokens: DialogTokens
    let disabled: Bool
    private let content: () -> Content
    @State private var hovering = false

    init(title: String, colors: ChromeColors, tokens: DialogTokens, disabled: Bool = false,
         @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.colors = colors
        self.tokens = tokens
        self.disabled = disabled
        self.content = content
    }

    var body: some View {
        Menu(content: content) {
            HStack(spacing: 8) {
                Text(title).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(Typography.Token.glyphSmall.font)
                    .foregroundStyle(Color.white)
                    .frame(width: 16, height: 16)
                    .background(tokens.color("primary"), in: RoundedRectangle(cornerRadius: 4))
            }
            .font(Typography.Token.body.font)
            .foregroundStyle(colors.foreground)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(tokens.color("input-background"), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .strokeBorder(tokens.color("input"), lineWidth: 0.5))
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
    }
}
