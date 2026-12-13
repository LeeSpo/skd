import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SKDCodeEditor

private extension TerminalRenderer {
    var label: String {
        switch self {
        case .metal: "Metal (GPU)"
        case .coreGraphics: "Core Graphics (CPU)"
        }
    }
}

private extension ChromeTheme {
    var shortTitle: String {
        switch self {
        case .light: "Light"
        case .dark: "Dark"
        case .automatic: "Auto"
        }
    }
}

private struct Choice: Identifiable, Hashable {
    let id: String
    let name: String
}

/// Resolved elevation surfaces for the Settings window across every palette
/// and color scheme, matching the workspace glass and card hierarchy.
private struct SettingsSurfaces {
    let colors: ChromeColors

    /// Detail canvas tint sitting above the window's behind-window blur.
    var canvas: Color {
        // Light palettes whose `background` and `card` are both pure white
        // use `sidebar` as the grouped canvas so white cards lift cleanly.
        let base = (!colors.dark && colors.background == colors.card) ? colors.sidebar : colors.background
        guard colors.usesMaterial else { return Color(nsColor: base) }
        return Color(nsColor: base).opacity(colors.dark ? 0.88 : 0.90)
    }

    /// Elevated grouped section fill.
    var card: Color {
        guard colors.usesMaterial else { return Color(nsColor: colors.card) }
        return Color(nsColor: colors.card).opacity(colors.dark ? 0.78 : 0.88)
    }

    /// Subtle control fill for pop-up buttons and keycap inputs.
    func controlFill(hovering: Bool = false) -> Color {
        if colors.dark {
            return colors.foreground.opacity(hovering ? 0.12 : 0.08)
        }
        return colors.foreground.opacity(hovering ? 0.085 : 0.05)
    }
}

@MainActor
package struct SettingsDialog: View {
    enum Tab: String, CaseIterable, Hashable {
        case general, appearance, terminal, editor, shortcuts

        var label: String {
            switch self {
            case .general: "General"
            case .appearance: "Appearance"
            case .terminal: "Terminal"
            case .editor: "Editor"
            case .shortcuts: "Shortcuts"
            }
        }

        var icon: ChromeIcon {
            switch self {
            case .general: .settings
            case .appearance: .palette
            case .terminal: .terminal
            case .editor: .code
            case .shortcuts: .keyboard
            }
        }
    }

    private static let cursorStyles = [
        Choice(id: "block", name: "Block"),
        Choice(id: "underline", name: "Underline"),
        Choice(id: "bar", name: "Bar"),
    ]

    private static let imagePositions = [
        Choice(id: "cover", name: "Cover"),
        Choice(id: "contain", name: "Contain"),
        Choice(id: "center", name: "Center"),
        Choice(id: "tile", name: "Tile"),
    ]

    private static let sidebarWidth: CGFloat = 192
    private static let sidebarHeaderHeight: CGFloat = WorkspaceMetrics.toolbarHeight - 2 * WorkspaceMetrics.sidebarInset

    private let session: SettingsSession
    private var settings: AppSettings { session.settings }
    private var appearance: ChromeAppearance { session.appearance }
    private let onTabChange: (Tab) -> Void
    private let onCheckForUpdates: () -> Void
    private let onClose: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var activeTab: Tab
    @State private var installedFonts: [String]?
    @State private var showingResetConfirmation = false
    @State private var backgroundImageError: String?

    init(session: SettingsSession, tab: Tab, onTabChange: @escaping (Tab) -> Void,
         onCheckForUpdates: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.session = session
        _activeTab = State(initialValue: tab)
        self.onTabChange = onTabChange
        self.onCheckForUpdates = onCheckForUpdates
        self.onClose = onClose
    }

    package var body: some View {
        let colors = ChromeColors(palette: appearance.palette, dark: scheme == .dark,
                                  reduceTransparency: reduceTransparency,
                                  increaseContrast: contrast == .increased)
        let surfaces = SettingsSurfaces(colors: colors)
        HStack(spacing: 0) {
            sidebar(colors, surfaces)
            detailPane(colors, surfaces)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .font(Typography.Token.body.font)
        .foregroundStyle(colors.foreground)
        .ignoresSafeArea()
        .onChange(of: activeTab) { _, tab in onTabChange(tab) }
        .onAppear {
            if installedFonts == nil { installedFonts = AppSettings.installedMonospaceFonts() }
        }
        .onExitCommand { onClose() }
        .confirmationDialog("Reset all settings to defaults?",
                            isPresented: $showingResetConfirmation, titleVisibility: .visible) {
            Button("Reset to Defaults", role: .destructive) {
                backgroundImageError = nil
                session.resetToDefaults()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Theme, terminal, editor, connection, and shortcut preferences will be restored to their default values.")
        }
    }

    // MARK: - Sidebar

    private func sidebar(_ colors: ChromeColors, _ surfaces: SettingsSurfaces) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Reserve the traffic-light band matching ConnectionSidebar.
            Color.clear.frame(height: Self.sidebarHeaderHeight)
            VStack(spacing: 2) {
                ForEach(Tab.allCases, id: \.self) { tab in
                    SettingsNavRow(label: tab.label, icon: tab.icon, selected: activeTab == tab, colors: colors) {
                        activeTab = tab
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)

            Spacer(minLength: 12)

            Rectangle()
                .fill(colors.hairline)
                .frame(height: 1)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)

            HStack(spacing: 6) {
                SettingsSidebarResetButton(colors: colors) {
                    showingResetConfirmation = true
                }
                Spacer(minLength: 4)
                Text("v\(session.version)")
                    .font(Typography.Token.secondaryMono.font)
                    .foregroundStyle(colors.muted.opacity(0.75))
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipShape(ConnectionSidebar.shape)
        .modifier(WorkspaceGlass(colors: colors, shape: ConnectionSidebar.shape))
        .padding(WorkspaceMetrics.sidebarInset)
        .frame(width: Self.sidebarWidth)
        .background {
            // Match WorkspaceChrome's cutout so Graphite glass stays crisp underneath.
            surfaces.canvas.overlay {
                if colors.graphiteDark && colors.usesMaterial {
                    ConnectionSidebar.shape
                        .padding(WorkspaceMetrics.sidebarInset)
                        .blendMode(.destinationOut)
                }
            }
            .compositingGroup()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Settings Navigation")
    }

    // MARK: - Detail Pane

    private func detailPane(_ colors: ChromeColors, _ surfaces: SettingsSurfaces) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(activeTab.label)
                    .font(Typography.Token.sheetTitle.font)
                    .foregroundStyle(colors.foreground)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .frame(height: WorkspaceMetrics.toolbarHeight)

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch activeTab {
                    case .general: generalTab(colors, surfaces)
                    case .appearance: appearanceTab(colors, surfaces)
                    case .terminal: terminalTab(colors, surfaces)
                    case .editor: editorTab(colors, surfaces)
                    case .shortcuts: shortcutsTab(colors, surfaces)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(surfaces.canvas)
    }

    // MARK: - General

    private func generalTab(_ colors: ChromeColors, _ surfaces: SettingsSurfaces) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            section("Connection", colors: colors, surfaces: surfaces) {
                sliderRow("Connection Timeout",
                          description: "Maximum wait time when opening an SSH session",
                          value: intBinding(\.connectionTimeout, immediate: false),
                          valueText: "\(settings.connectionTimeout)s",
                          range: AppSettingsDefaults.connectionTimeoutRange, step: 5, colors: colors)
                rowDivider(colors)
                sliderRow("Keep Alive Interval",
                          description: "Frequency of keep-alive probes sent to remote hosts",
                          value: intBinding(\.keepAliveInterval, immediate: false),
                          valueText: "\(settings.keepAliveInterval)s",
                          range: AppSettingsDefaults.keepAliveIntervalRange, step: 30, colors: colors)
                rowDivider(colors)
                toggleRow("Auto Reconnect",
                          description: "Automatically reconnect when a session drops unexpectedly",
                          isOn: binding(\.autoReconnect), colors: colors)
            }

            section("Security", colors: colors, surfaces: surfaces) {
                toggleRow("Host Key Verification",
                          description: "Verify remote SSH host keys against known_hosts before connecting",
                          isOn: binding(\.hostKeyVerification), colors: colors)
            }

            section("Notifications & Updates", colors: colors, surfaces: surfaces) {
                toggleRow("In-App Notifications",
                          description: "Show toast banners for connection status, transfers, and errors",
                          isOn: binding(\.enableNotifications), colors: colors)
                rowDivider(colors)
                settingsRow("Software Updates",
                            description: "Current version \(session.version)",
                            colors: colors) {
                    Button("Check for Updates", action: onCheckForUpdates)
                        .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Appearance

    private func appearanceTab(_ colors: ChromeColors, _ surfaces: SettingsSurfaces) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            section("Interface", colors: colors, surfaces: surfaces, headerAccessory: {
                Button("Use Graphite Preset") {
                    settings.applyGraphitePreset()
                    session.saveNow()
                }
                .buttonStyle(.borderless)
                .font(Typography.Token.secondaryMedium.font)
                .foregroundStyle(Color(nsColor: colors.primary))
                .help("Dark Graphite palette with matching terminal colors and 60% opacity")
            }) {
                settingsRow("Theme", colors: colors) {
                    Picker("Theme", selection: themeBinding) {
                        ForEach(ChromeTheme.allCases, id: \.self) { theme in
                            Text(theme.shortTitle).tag(theme)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                }
                rowDivider(colors)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Color Palette")
                        .font(Typography.Token.body.font)
                        .foregroundStyle(colors.foreground)
                    HStack(spacing: 10) {
                        ForEach(ChromePalette.allCases, id: \.self) { palette in
                            PaletteSwatchTile(palette: palette, selected: settings.palette == palette,
                                              colors: colors) {
                                settings.palette = palette
                                session.saveNow()
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }

            section("Terminal Surface",
                    footer: "Color themes and glass translucency update every open terminal immediately.",
                    colors: colors, surfaces: surfaces) {
                terminalPreview(colors)
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .padding(.bottom, 10)
                rowDivider(colors)
                settingsRow("Color Theme", colors: colors) {
                    SettingsPopUpMenu(title: terminalThemeName(colors), colors: colors, surfaces: surfaces) {
                        ForEach(AppSettings.terminalThemeOptions.map { Choice(id: $0.id, name: $0.name) }) { choice in
                            if choice.id == "graphite" { Divider() }
                            Button(choice.name) {
                                settings.terminalThemeId = choice.id
                                session.saveNow()
                            }
                        }
                    }
                }
                rowDivider(colors)
                toggleRow("Translucent Background",
                          description: transparencyBlocked
                              ? "Unavailable while Reduce Transparency or Increase Contrast is enabled"
                              : "Reveal the blurred desktop behind the terminal",
                          isOn: transparencyBinding, disabled: transparencyBlocked, colors: colors)
                if settings.allowTransparency && !transparencyBlocked {
                    rowDivider(colors)
                    sliderRow("Background Opacity",
                              value: binding(\.opacity, immediate: false),
                              valueText: "\(Int(settings.opacity.rounded()))%",
                              range: AppSettingsDefaults.opacityRange, step: 5, colors: colors)
                }
                rowDivider(colors)
                backgroundImageRows(colors, surfaces)
            }

            section("Remote File Editor", colors: colors, surfaces: surfaces) {
                settingsRow("Editor Theme",
                            description: "Applied independently of the workspace and terminal theme",
                            colors: colors) {
                    SettingsPopUpMenu(title: settings.editorOptions.theme.title, colors: colors, surfaces: surfaces) {
                        ForEach(EditorThemeChoice.allCases, id: \.self) { theme in
                            Button(theme.title) {
                                settings.editorOptions.theme = theme
                                session.saveNow()
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func backgroundImageRows(_ colors: ChromeColors, _ surfaces: SettingsSurfaces) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            settingsRow("Background Image",
                        description: backgroundImageError,
                        descriptionColor: backgroundImageError == nil ? colors.muted : Color(nsColor: colors.destructive),
                        colors: colors) {
                HStack(spacing: 8) {
                    if let backgroundImage = settings.backgroundImage {
                        TerminalBackgroundImage(data: backgroundImage, opacityPercent: 100, blur: 0, position: "cover")
                            .frame(width: 24, height: 24)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(colors.hairline, lineWidth: 0.5))
                            .accessibilityHidden(true)
                    }
                    Button(settings.hasBackgroundImage ? "Change…" : "Choose…") {
                        chooseBackgroundImage()
                    }
                    .controlSize(.small)
                    if settings.hasBackgroundImage {
                        Button("Remove", role: .destructive) {
                            settings.backgroundImage = nil
                            backgroundImageError = nil
                            session.saveNow()
                        }
                        .buttonStyle(.borderless)
                        .font(Typography.Token.dense.font)
                        .foregroundStyle(Color(nsColor: colors.destructive))
                    }
                }
            }
            if settings.hasBackgroundImage {
                rowDivider(colors)
                sliderRow("Image Opacity",
                          value: binding(\.backgroundImageOpacity, immediate: false),
                          valueText: "\(Int(settings.backgroundImageOpacity.rounded()))%",
                          range: AppSettingsDefaults.backgroundImageOpacityRange, step: 5, colors: colors)
                rowDivider(colors)
                sliderRow("Image Blur",
                          value: binding(\.backgroundImageBlur, immediate: false),
                          valueText: "\(Int(settings.backgroundImageBlur.rounded())) px",
                          range: AppSettingsDefaults.backgroundImageBlurRange, step: 1, colors: colors)
                rowDivider(colors)
                settingsRow("Image Fit", colors: colors) {
                    SettingsPopUpMenu(title: imagePositionName, colors: colors, surfaces: surfaces) {
                        ForEach(Self.imagePositions) { choice in
                            Button(choice.name) {
                                settings.backgroundImagePosition = choice.id
                                session.saveNow()
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Terminal

    private func terminalTab(_ colors: ChromeColors, _ surfaces: SettingsSurfaces) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            section("Typography", colors: colors, surfaces: surfaces) {
                terminalPreview(colors)
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .padding(.bottom, 10)
                rowDivider(colors)
                settingsRow("Font Family", colors: colors) {
                    fontMenu(selection: settings.fontFamily, colors: colors, surfaces: surfaces) { font in
                        settings.fontFamily = font
                        session.saveNow()
                    }
                }
                rowDivider(colors)
                sliderRow("Font Size",
                          value: binding(\.fontSize, immediate: false),
                          valueText: "\(Int(settings.fontSize.rounded())) pt",
                          range: AppSettingsDefaults.fontSizeRange, step: 1, colors: colors)
                rowDivider(colors)
                sliderRow("Line Height",
                          value: binding(\.lineHeight, immediate: false),
                          valueText: settings.lineHeight.formatted(.number.precision(.fractionLength(1))),
                          range: AppSettingsDefaults.lineHeightRange, step: 0.1, colors: colors)
            }

            section("Cursor & Buffer", colors: colors, surfaces: surfaces) {
                settingsRow("Cursor Style", colors: colors) {
                    Picker("Cursor Style", selection: binding(\.cursorStyle)) {
                        ForEach(Self.cursorStyles) { style in
                            Text(style.name).tag(style.id)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                }
                rowDivider(colors)
                toggleRow("Cursor Blink",
                          description: "Animate cursor blinking in active terminals",
                          isOn: binding(\.cursorBlink), colors: colors)
                rowDivider(colors)
                sliderRow("Scrollback Buffer",
                          value: intBinding(\.scrollback, immediate: false),
                          valueText: "\(settings.scrollback.formatted())",
                          range: AppSettingsDefaults.scrollbackRange, step: 1_000, colors: colors)
            }

            section("Rendering",
                    footer: "Applies immediately to all terminals. Falls back to Core Graphics if Metal is unavailable.",
                    colors: colors, surfaces: surfaces) {
                settingsRow("Renderer", colors: colors) {
                    SettingsPopUpMenu(title: settings.terminalRenderer.label, colors: colors, surfaces: surfaces) {
                        ForEach(TerminalRenderer.allCases, id: \.self) { renderer in
                            Button(renderer.label) {
                                settings.terminalRenderer = renderer
                                session.saveNow()
                            }
                        }
                    }
                    .accessibilityLabel("Renderer")
                    .accessibilityValue(settings.terminalRenderer.label)
                }
            }
        }
    }

    // MARK: - Editor

    private func editorTab(_ colors: ChromeColors, _ surfaces: SettingsSurfaces) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            section("Typography & Indentation", colors: colors, surfaces: surfaces) {
                settingsRow("Font Family", colors: colors) {
                    fontMenu(selection: settings.editorOptions.fontFamily, colors: colors, surfaces: surfaces) { font in
                        settings.editorOptions.fontFamily = font
                        session.saveNow()
                    }
                }
                rowDivider(colors)
                sliderRow("Font Size",
                          value: binding(\.editorOptions.fontSize, immediate: false),
                          valueText: "\(Int(settings.editorOptions.fontSize.rounded())) pt",
                          range: 10...28, step: 1, colors: colors)
                rowDivider(colors)
                settingsRow("Tab Size", colors: colors) {
                    Picker("Tab Size", selection: binding(\.editorOptions.tabSize)) {
                        ForEach([2, 4, 8], id: \.self) { size in
                            Text("\(size) spaces").tag(size)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                }
            }

            section("Display",
                    footer: "Applies to the embedded editor used for viewing and editing remote files.",
                    colors: colors, surfaces: surfaces) {
                toggleRow("Line Numbers",
                          description: "Show line numbers in the gutter",
                          isOn: binding(\.editorOptions.lineNumbers), colors: colors)
                rowDivider(colors)
                toggleRow("Word Wrap",
                          description: "Soft-wrap long lines to fit the editor viewport",
                          isOn: binding(\.editorOptions.wordWrap), colors: colors)
                rowDivider(colors)
                toggleRow("Highlight Active Line",
                          description: "Subtly highlight the line containing the cursor",
                          isOn: binding(\.editorOptions.highlightActiveLine), colors: colors)
                rowDivider(colors)
                toggleRow("Code Folding",
                          description: "Show fold and unfold controls in the gutter",
                          isOn: binding(\.editorOptions.foldGutter), colors: colors)
                rowDivider(colors)
                toggleRow("Bracket Matching",
                          description: "Highlight matching pairs when the cursor is next to a bracket",
                          isOn: binding(\.editorOptions.bracketMatching), colors: colors)
            }
        }
    }

    // MARK: - Shortcuts

    private func shortcutsTab(_ colors: ChromeColors, _ surfaces: SettingsSurfaces) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            section("Tabs",
                    footer: "Changes take effect immediately, including while a terminal is focused. Menu bar items keep their standard macOS labels (Close remains ⌘W). Tab switching defaults to ⌃ so it does not conflict with ⌘Tab.",
                    colors: colors, surfaces: surfaces) {
                shortcutRow("Close Tab",
                            text: binding(\.closeTabShortcut, immediate: false),
                            placeholder: AppSettingsDefaults.closeTabShortcut,
                            colors: colors, surfaces: surfaces)
                rowDivider(colors)
                shortcutRow("Next Tab",
                            text: binding(\.nextTabShortcut, immediate: false),
                            placeholder: AppSettingsDefaults.nextTabShortcut,
                            colors: colors, surfaces: surfaces)
                rowDivider(colors)
                shortcutRow("Previous Tab",
                            text: binding(\.previousTabShortcut, immediate: false),
                            placeholder: AppSettingsDefaults.previousTabShortcut,
                            colors: colors, surfaces: surfaces)
            }
        }
    }

    // MARK: - Terminal Preview

    private func terminalPreview(_ colors: ChromeColors) -> some View {
        let theme = colors.terminalTheme(override: settings.terminalThemeId)
        let translucent = colors.usesMaterial && settings.allowTransparency && !transparencyBlocked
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
                previewCursor(color: Color(nsColor: theme.cursor))
            }
        }
        .font(previewFont)
        .foregroundStyle(Color(nsColor: theme.foreground))
        .lineSpacing(CGFloat(max(0, settings.lineHeight - 1) * settings.fontSize))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background {
            ZStack {
                if translucent {
                    // Subtle ambient backdrop so opacity changes are visibly readable.
                    LinearGradient(
                        colors: [
                            Color(nsColor: colors.primary).opacity(colors.dark ? 0.32 : 0.25),
                            Color(nsColor: theme.ansi[5]).opacity(colors.dark ? 0.22 : 0.16),
                            Color(nsColor: theme.ansi[6]).opacity(colors.dark ? 0.24 : 0.18),
                        ],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                }
                Color(nsColor: theme.background)
                    .opacity(translucent ? settings.terminalOpacity : 1)
                if let backgroundImage = settings.visibleBackgroundImage {
                    TerminalBackgroundImage(data: backgroundImage,
                                            opacityPercent: settings.backgroundImageOpacity,
                                            blur: settings.backgroundImageBlur,
                                            position: settings.backgroundImagePosition)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(colors.hairline, lineWidth: 0.5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Terminal preview")
    }

    @ViewBuilder
    private func previewCursor(color: Color) -> some View {
        switch settings.cursorStyle {
        case "underline":
            Text(" ")
                .overlay(alignment: .bottom) {
                    Rectangle().fill(color).frame(height: 2)
                }
        case "bar":
            Text(" ")
                .overlay(alignment: .leading) {
                    Rectangle().fill(color).frame(width: 2)
                }
        default:
            Text(" ").background(color)
        }
    }

    private var previewFont: Font {
        if let name = settings.fontFamily,
           let font = NSFont(name: name, size: CGFloat(settings.fontSize)) {
            return Font(font)
        }
        return .system(size: CGFloat(settings.fontSize), design: .monospaced)  // typography:exempt previews the user's font setting
    }

    // MARK: - Building Blocks

    private func section<Content: View>(
        _ title: String,
        footer: String? = nil,
        colors: ChromeColors,
        surfaces: SettingsSurfaces,
        @ViewBuilder content: () -> Content
    ) -> some View {
        section(title, footer: footer, colors: colors, surfaces: surfaces, headerAccessory: { EmptyView() }, content: content)
    }

    private func section<HeaderAccessory: View, Content: View>(
        _ title: String,
        footer: String? = nil,
        colors: ChromeColors,
        surfaces: SettingsSurfaces,
        @ViewBuilder headerAccessory: () -> HeaderAccessory,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(Typography.Token.secondarySemibold.font)
                    .foregroundStyle(colors.muted)
                Spacer(minLength: 8)
                headerAccessory()
            }
            .padding(.horizontal, 12)

            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(surfaces.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(colors.hairline, lineWidth: 0.5)
                    .allowsHitTesting(false)
            }

            if let footer {
                Text(footer)
                    .font(Typography.Token.secondary.font)
                    .foregroundStyle(colors.muted)
                    .padding(.horizontal, 12)
                    .padding(.top, 2)
            }
        }
    }

    private func rowDivider(_ colors: ChromeColors) -> some View {
        Rectangle()
            .fill(colors.hairline)
            .frame(height: 1)
            .padding(.horizontal, 14)
    }

    private func settingsRow<Control: View>(
        _ label: String,
        description: String? = nil,
        descriptionColor: Color? = nil,
        colors: ChromeColors,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(Typography.Token.body.font)
                    .foregroundStyle(colors.foreground)
                if let description {
                    Text(description)
                        .font(Typography.Token.secondary.font)
                        .foregroundStyle(descriptionColor ?? colors.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 40)
    }

    private func toggleRow(
        _ label: String,
        description: String? = nil,
        isOn: Binding<Bool>,
        disabled: Bool = false,
        colors: ChromeColors
    ) -> some View {
        settingsRow(label, description: description, colors: colors) {
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(disabled)
                .accessibilityLabel(label)
        }
    }

    private func sliderRow(
        _ label: String,
        description: String? = nil,
        value: Binding<Double>,
        valueText: String,
        range: ClosedRange<Double>,
        step: Double,
        colors: ChromeColors
    ) -> some View {
        settingsRow(label, description: description, colors: colors) {
            HStack(spacing: 10) {
                Slider(value: value, in: range, step: step)
                    .controlSize(.small)
                    .frame(width: 148)
                    .accessibilityLabel(label)
                Text(valueText)
                    .font(Typography.Token.denseMono.font)
                    .foregroundStyle(colors.muted)
                    .frame(minWidth: 50, alignment: .trailing)
            }
        }
    }

    private func shortcutRow(
        _ label: String,
        text: Binding<String>,
        placeholder: String,
        colors: ChromeColors,
        surfaces: SettingsSurfaces
    ) -> some View {
        settingsRow(label, colors: colors) {
            ShortcutTextField(label: label, text: text, placeholder: placeholder, colors: colors, surfaces: surfaces)
        }
    }

    private func fontMenu(
        selection: String?,
        colors: ChromeColors,
        surfaces: SettingsSurfaces,
        onSelect: @escaping (String?) -> Void
    ) -> some View {
        let matching = installedFonts?.first { $0.caseInsensitiveCompare(selection ?? "") == .orderedSame }
        let title: String
        if let selection {
            if let matching {
                title = matching
            } else {
                title = installedFonts == nil ? selection : "\(selection) (Unavailable)"
            }
        } else {
            title = AppSettingsDefaults.systemFontName
        }
        return SettingsPopUpMenu(title: title, colors: colors, surfaces: surfaces) {
            Button(AppSettingsDefaults.systemFontName) { onSelect(nil) }
            if let selection, matching == nil {
                Button(installedFonts == nil ? selection : "\(selection) (Unavailable)") {}
                    .disabled(true)
            }
            if let installedFonts, !installedFonts.isEmpty {
                Section(AppSettingsDefaults.installedFontsGroup) {
                    ForEach(installedFonts, id: \.self) { font in
                        Button(font) { onSelect(font) }
                    }
                }
            }
        }
    }

    // MARK: - Helpers & Bindings

    private var transparencyBlocked: Bool { reduceTransparency || contrast == .increased }

    private var imagePositionName: String {
        Self.imagePositions.first { $0.id == settings.backgroundImagePosition }?.name
            ?? settings.backgroundImagePosition
    }

    private func terminalThemeName(_ colors: ChromeColors) -> String {
        let options = AppSettings.terminalThemeOptions
        let id = settings.terminalThemeId
        let title = options.first { $0.id == id }?.name ?? id
        let resolved = colors.resolvedTerminalThemeId(id)
        guard resolved != id else { return title }
        let name = options.first { $0.id == resolved }?.name ?? "VS Code Light"
        return "\(title) · \(name)"
    }

    private func binding<T>(_ keyPath: ReferenceWritableKeyPath<AppSettings, T>, immediate: Bool = true) -> Binding<T> {
        Binding(
            get: { settings[keyPath: keyPath] },
            set: { newValue in
                settings[keyPath: keyPath] = newValue
                if immediate { session.saveNow() } else { session.scheduleSave() }
            }
        )
    }

    private func intBinding(_ keyPath: ReferenceWritableKeyPath<AppSettings, Int>, immediate: Bool = true) -> Binding<Double> {
        Binding(
            get: { Double(settings[keyPath: keyPath]) },
            set: { newValue in
                settings[keyPath: keyPath] = Int(newValue.rounded())
                if immediate { session.saveNow() } else { session.scheduleSave() }
            }
        )
    }

    private var themeBinding: Binding<ChromeTheme> {
        Binding(
            get: { settings.theme },
            set: { newValue in
                settings.theme = newValue
                session.saveNow()
            }
        )
    }

    private var transparencyBinding: Binding<Bool> {
        Binding(
            get: { settings.allowTransparency && !transparencyBlocked },
            set: { enabled in
                if enabled && settings.opacity == 100 { settings.opacity = AppSettingsDefaults.opacity }
                settings.allowTransparency = enabled
                session.saveNow()
            }
        )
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
        if let window = session.window {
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
        guard data.count <= AppSettingsDefaults.backgroundImageMaxBytes else {
            backgroundImageError = "Image must be less than \(AppSettingsDefaults.backgroundImageMaxBytes / (1024 * 1024))MB."
            return
        }
        guard AppSettings.isValidBackgroundImage(data) else {
            backgroundImageError = "Choose a valid image file."
            return
        }
        settings.backgroundImage = data
        backgroundImageError = nil
        session.saveNow()
    }
}

// MARK: - Sidebar Components

@MainActor
private struct SettingsNavRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let label: String
    let icon: ChromeIcon
    let selected: Bool
    let colors: ChromeColors
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                icon.view(size: 14)
                    .frame(width: 16)
                    .foregroundStyle(selected && !colors.increaseContrast
                                     ? Color(nsColor: colors.primary)
                                     : (selected || hovering ? colors.foreground : colors.muted))
                Text(label)
                    .font(selected ? Typography.Token.bodyMedium.font : Typography.Token.body.font)
                    .foregroundStyle(selected || hovering ? colors.foreground : colors.muted)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? colors.selectedRow : (hovering ? colors.hoveredRow : .clear))
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

@MainActor
private struct SettingsSidebarResetButton: View {
    let colors: ChromeColors
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                ChromeIcon.retry.view(size: 12)
                Text("Reset Defaults…")
                    .font(Typography.Token.secondaryMedium.font)
            }
            .foregroundStyle(hovering ? colors.foreground : colors.muted)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hovering ? colors.hoveredRow : .clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Restore all settings to their default values")
    }
}

// MARK: - Palette Swatch Tile

@MainActor
private struct PaletteSwatchTile: View {
    let palette: ChromePalette
    let selected: Bool
    let colors: ChromeColors
    let action: () -> Void
    @State private var hovering = false

    private var summary: String {
        switch palette {
        case .system: "Uses your macOS accent color and follows the active theme."
        case .graphite: "Neutral graphite surfaces with a soft blue accent."
        case .midnight: "Deep navy canvas with cool indigo highlights."
        case .nordic: "Soft slate tones with arctic cyan accents."
        case .cupertino: "macOS-inspired neutrals with a classic blue accent."
        }
    }

    var body: some View {
        let preview = ChromeColors(palette: palette, dark: colors.dark)
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    Color(nsColor: preview.terminalBackground)
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Color(nsColor: preview.sidebar))
                            .overlay {
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .strokeBorder(Color(nsColor: preview.border), lineWidth: 0.5)
                            }
                            .frame(width: 24)
                            .padding(.vertical, 4)
                            .padding(.leading, 4)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 3) {
                                Circle()
                                    .fill(Color(nsColor: preview.primary))
                                    .frame(width: 5, height: 5)
                                Capsule()
                                    .fill(preview.foreground.opacity(0.45))
                                    .frame(width: 24, height: 3)
                            }
                            Capsule()
                                .fill(preview.foreground.opacity(0.22))
                                .frame(width: 34, height: 3)
                            Capsule()
                                .fill(preview.foreground.opacity(0.16))
                                .frame(width: 18, height: 3)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, 4)
                    }
                }
                .frame(height: 44)
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(
                        selected ? Color(nsColor: colors.primary)
                        : (hovering ? colors.foreground.opacity(0.25) : colors.hairline),
                        lineWidth: selected ? 2 : 0.75
                    )
                }

                Text(palette.title)
                    .font(selected ? Typography.Token.secondarySemibold.font : Typography.Token.secondaryMedium.font)
                    .foregroundStyle(selected || hovering ? colors.foreground : colors.muted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(summary)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Native-Style Pop-Up Menu & Shortcut Input

@MainActor
private struct SettingsPopUpMenu<Content: View>: View {
    let title: String
    let colors: ChromeColors
    let surfaces: SettingsSurfaces
    let disabled: Bool
    private let content: () -> Content
    @State private var hovering = false

    init(title: String, colors: ChromeColors, surfaces: SettingsSurfaces, disabled: Bool = false,
         @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.colors = colors
        self.surfaces = surfaces
        self.disabled = disabled
        self.content = content
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Menu(content: content) {
            HStack(spacing: 6) {
                Text(title)
                    .font(Typography.Token.body.font)
                    .foregroundStyle(colors.foreground)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.up.chevron.down")
                    .font(Typography.Token.glyphSmall.font)
                    .foregroundStyle(colors.muted)
            }
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(surfaces.controlFill(hovering: hovering), in: shape)
            .overlay {
                shape.strokeBorder(colors.hairline, lineWidth: 0.5)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .onHover { hovering = $0 }
    }
}

@MainActor
private struct ShortcutTextField: View {
    let label: String
    @Binding var text: String
    let placeholder: String
    let colors: ChromeColors
    let surfaces: SettingsSurfaces
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        TextField(label, text: $text, prompt: Text(placeholder))
            .textFieldStyle(.plain)
            .font(Typography.Token.denseMono.font)
            .multilineTextAlignment(.center)
            .focused($focused)
            .padding(.horizontal, 8)
            .frame(width: 140, height: 24)
            .background(surfaces.controlFill(hovering: focused), in: shape)
            .overlay {
                shape.strokeBorder(focused ? Color(nsColor: colors.primary) : colors.hairline,
                                   lineWidth: focused ? 1 : 0.5)
            }
            .accessibilityLabel(label)
    }
}
