import SwiftUI

@MainActor
struct WorkspaceChrome: View {
    let workspace: Workspace
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var search = ""
    @State private var sidebarVisible = true
    @State private var zenMode = false
    @State private var connectionsExpanded = true
    @State private var settingsOpen = false

    private var showsSidebar: Bool { sidebarVisible && !zenMode }

    var body: some View {
        let colors = ChromeColors(palette: workspace.appearance.palette, dark: scheme == .dark,
                                  reduceTransparency: reduceTransparency, increaseContrast: contrast == .increased)
        GeometryReader { geometry in
            let sidebarWidth = min(360, max(200, geometry.size.width * 0.18))
            HStack(spacing: 0) {
                if showsSidebar {
                    sidebar(colors)
                        .frame(width: sidebarWidth)
                        .overlay(alignment: .trailing) {
                            Rectangle().fill(colors.hairline).frame(width: 1)
                        }
                }
                VStack(spacing: 0) {
                    toolbar(colors)
                    ExistingView(view: workspace.container)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(colors.foreground)
        .ignoresSafeArea()
    }

    private func toolbar(_ colors: ChromeColors) -> some View {
        HStack(spacing: 8) {
            if !showsSidebar {
                iconButton("Toggle Connection Manager", .showSidebar, colors: colors) {
                    zenMode = false
                    sidebarVisible = true
                }
            }
            HStack(spacing: 0) {
                ForEach(workspace.panes, id: \.id) { pane in
                    SessionCapsule(pane: pane, active: workspace.active === pane, colors: colors,
                                   focus: { workspace.focus(pane) },
                                   close: { workspace.focus(pane); workspace.closeActive() })
                }
            }
            .frame(height: 28)
            .background(colors.tabFill, in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(.white.opacity(colors.dark ? 0.06 : 0.45), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(colors.dark ? 0.22 : 0.08), radius: 1, y: 1)

            menu("Open New Tab", .newTab, colors: colors, size: 14) {
                Button("New SSH Connection") { workspace.newConnection() }
                Divider()
                Button("Split Right") { workspace.split(right: true) }
                Button("Split Down") { workspace.split(right: false) }
            }
            HStack(spacing: 4) {
                iconButton("Toggle Zen Mode", zenMode ? .minimize : .maximize, colors: colors, selected: zenMode) {
                    zenMode.toggle()
                }
                iconButton("Options", .settings, colors: colors, selected: settingsOpen) {
                    settingsOpen.toggle()
                }
                .popover(isPresented: $settingsOpen, arrowEdge: .bottom) {
                    AppearanceSettings(appearance: workspace.appearance, dismiss: { settingsOpen = false })
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.leading, showsSidebar ? 0 : 68)
        .frame(height: 44)
        .background(colors.toolbarTint)
        .overlay(alignment: .bottom) {
            Rectangle().fill(colors.hairline).frame(height: 1)
        }
    }

    private func sidebar(_ colors: ChromeColors) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Spacer(minLength: 80)
                iconButton("Toggle Connection Manager", .hideSidebar, colors: colors) { sidebarVisible = false }
            }
            .padding(.trailing, 8)
            .frame(height: 44)

            HStack(spacing: 4) {
                Text("Connections")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(colors.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                menu("Quick Connect", .quickConnect, colors: colors, size: 14) {
                    ForEach(workspace.panes.filter { !$0.host.isEmpty }, id: \.id) { pane in
                        Button(pane.sessionLabel) { workspace.focus(pane) }
                    }
                    Button("New SSH Connection") { workspace.newConnection() }
                }
                iconButton("New Connection", .add, colors: colors, size: 16) { workspace.newConnection() }
            }
            .padding(.horizontal, 12)
            .frame(height: 36)

            HStack(spacing: 8) {
                ChromeIcon.search.view(size: 14).foregroundStyle(colors.muted)
                ZStack(alignment: .leading) {
                    if search.isEmpty {
                        Text("Search connections")
                            .foregroundStyle(colors.muted)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    TextField("", text: $search)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Search connections")
                }
                .font(.system(size: 12))
                if !search.isEmpty {
                    iconButton("Clear Search", .close, colors: colors, size: 12, box: 18) { search = "" }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(colors.foreground.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 12)

            let namedPanes = workspace.panes.filter { !$0.host.trimmingCharacters(in: .whitespaces).isEmpty }
            ScrollView {
                if namedPanes.isEmpty && search.isEmpty {
                    VStack(spacing: 10) {
                        ChromeIcon.server.view(size: 24).foregroundStyle(colors.muted)
                        Text("No connections yet").font(.system(size: 13, weight: .medium))
                        Button {
                            workspace.newConnection()
                        } label: {
                            HStack(spacing: 6) {
                                ChromeIcon.add.view(size: 14)
                                Text("New Connection")
                            }
                        }
                        .padding(.top, 6)
                    }
                    .padding(.top, 52)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity)
                } else {
                    VStack(spacing: 0) {
                        Button {
                            connectionsExpanded.toggle()
                        } label: {
                            HStack(spacing: 8) {
                                ChromeIcon.down.view(size: 14).rotationEffect(.degrees(connectionsExpanded ? 0 : -90))
                                ChromeIcon.folder.view(size: 14)
                                Text("All Connections").lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .frame(height: 28)
                            .padding(.horizontal, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(connectionsExpanded ? "Expanded" : "Collapsed")
                        if connectionsExpanded {
                            ForEach(namedPanes.filter { search.isEmpty || $0.sessionLabel.localizedCaseInsensitiveContains(search) },
                                    id: \.id) { pane in
                                Button { workspace.focus(pane) } label: {
                                    HStack(spacing: 8) {
                                        ChromeIcon.server.view(size: 14).foregroundStyle(colors.muted)
                                        Text(pane.sessionLabel).lineLimit(1)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.leading, 8)
                                    .frame(height: 28)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .background {
                                    if workspace.active === pane {
                                        RoundedRectangle(cornerRadius: 6).fill(
                                            workspace.appearance.isKey ? colors.selectedRow : colors.foreground.opacity(0.07)
                                        )
                                    }
                                }
                                .padding(.leading, 24)
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                }
            }
            if workspace.active.connected {
                Button("Disconnect") { workspace.active.disconnect() }
                    .controlSize(.small)
                    .padding(12)
            }
        }
        .background(colors.materialTint)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Connections")
    }

    private func iconButton(_ title: String, _ icon: ChromeIcon, colors: ChromeColors,
                            size: CGFloat = 17, box: CGFloat = 28, selected: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) { icon.view(size: size) }
            .buttonStyle(ChromeButtonStyle(colors: colors, box: box, selected: selected))
            .accessibilityLabel(title)
            .help(title)
    }

    private func menu<Items: View>(_ title: String, _ icon: ChromeIcon, colors: ChromeColors, size: CGFloat,
                                   @ViewBuilder items: () -> Items) -> some View {
        Menu(content: items) {
            Group {
                if let image = icon.menuImage(size: size) {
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

@MainActor
private struct SessionCapsule: View {
    let pane: Pane
    let active: Bool
    let colors: ChromeColors
    let focus: () -> Void
    let close: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: focus) {
            Text(pane.sessionLabel)
                .font(.system(size: 13, weight: active ? .medium : .regular))
                .lineLimit(1)
                .padding(.horizontal, 28)
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(active ? colors.foreground : colors.muted)
        .overlay(alignment: .leading) {
            if hovered {
                Button(action: close) { ChromeIcon.close.view(size: 12).frame(width: 14, height: 14) }
                    .buttonStyle(.plain)
                    .foregroundStyle(colors.muted)
                    .accessibilityLabel("Close \(pane.sessionLabel)")
                    .padding(.leading, 10)
            } else {
                ChromeIcon.terminal.view(size: 14)
                    .foregroundStyle(colors.muted)
                    .padding(.leading, 10)
                    .allowsHitTesting(false)
            }
        }
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Close Pane", action: close)
        }
    }
}

@MainActor
private struct ChromeButtonStyle: ButtonStyle {
    let colors: ChromeColors
    let box: CGFloat
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        ChromeButtonBody(label: configuration.label, colors: colors, box: box,
                         selected: selected, pressed: configuration.isPressed)
    }
}

@MainActor
private struct ChromeButtonBody<Label: View>: View {
    let label: Label
    let colors: ChromeColors
    let box: CGFloat
    let selected: Bool
    let pressed: Bool
    @State private var hovering = false

    var body: some View {
        label
            .foregroundStyle(pressed || selected ? colors.foreground : colors.muted)
            .frame(width: box, height: box)
            .background(colors.foreground.opacity(pressed ? 0.12 : selected ? 0.10 : hovering ? 0.04 : 0),
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

@MainActor
private struct AppearanceSettings: View {
    @Bindable var appearance: ChromeAppearance
    let dismiss: () -> Void

    var body: some View {
        Form {
            Picker("Application Theme", selection: $appearance.theme) {
                ForEach(ChromeTheme.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            Picker("Workspace Color Palette", selection: $appearance.palette) {
                ForEach(ChromePalette.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            Button("Done", action: dismiss)
                .keyboardShortcut(.cancelAction)
        }
        .padding(16)
        .frame(width: 335)
    }
}
