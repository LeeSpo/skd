import AppKit
import SwiftUI

enum WorkspaceMetrics {
    static let toolbarHeight: CGFloat = 54
    static let sidebarInset: CGFloat = 8
    static let contentInset: CGFloat = 16
}

/// Glass is reserved for navigation and grouped controls. On older systems
/// the window already provides the blur, so only add a translucent highlight.
struct WorkspaceGlass<Surface: InsettableShape>: ViewModifier {
    let colors: ChromeColors
    let shape: Surface

    func body(content: Content) -> some View {
        if !colors.usesMaterial {
            content
                .background(Color(nsColor: colors.sidebar), in: shape)
                .overlay { shape.strokeBorder(colors.hairline).allowsHitTesting(false) }
        } else if #available(macOS 26, *) {
            content.glassEffect(colors.graphiteDark ? .regular.tint(colors.materialTint) : .regular, in: shape)
        } else {
            content.background {
                shape.fill(colors.materialTint)
                    .overlay {
                        shape.fill(LinearGradient(
                            colors: [.white.opacity(colors.graphiteDark ? 0.075 : (colors.dark ? 0.14 : 0.76)),
                                     .white.opacity(colors.graphiteDark ? 0.015 : (colors.dark ? 0.065 : 0.38))],
                            startPoint: .topLeading, endPoint: .bottomTrailing))
                    }
                    .overlay { shape.strokeBorder(colors.hairline) }
                    .shadow(color: .black.opacity(0.09), radius: 5, y: 2)
            }
        }
    }
}

@MainActor
package struct WorkspaceChrome: View {
    @Bindable var workspace: Workspace
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var newTabMenuOpen = false
    @State private var sidebarTranslation: CGFloat = 0

    package init(workspace: Workspace) {
        self.workspace = workspace
    }

    private static let toastTopInset = WorkspaceMetrics.toolbarHeight + 8

    private var showsSidebar: Bool { workspace.sidebarVisible && !workspace.zenMode }

    package var body: some View {
        let colors = ChromeColors(palette: workspace.appearance.palette, dark: scheme == .dark,
                                  reduceTransparency: reduceTransparency, increaseContrast: contrast == .increased,
                                  workspaceThemeId: workspace.activePane == nil ? nil : workspace.appearance.terminalThemeId(workspace.settings))
        let opacity = workspace.activePane == nil ? 1 : colors.terminalOpacity(workspace.settings, appearance: workspace.appearance)
        let tint = Color(nsColor: colors.toolbarBackground).opacity(opacity)
        GeometryReader { geometry in
            let sidebarWidth = resolvedSidebarWidth(available: geometry.size.width,
                                                   translation: sidebarTranslation)
            HStack(spacing: 0) {
                if showsSidebar {
                    ConnectionSidebar(store: workspace.connections, colors: colors,
                                      appearance: workspace.appearance,
                                      activeConnectionId: workspace.activeConnectionId,
                                      onConnect: { workspace.connect($0) },
                                      onEdit: { workspace.editConnection($0) },
                                      onNewConnection: { workspace.newConnection() },
                                      onNewLocalTerminal: { workspace.openLocalTerminal() },
                                      onToggleSidebar: { workspace.sidebarVisible = false })
                        .padding(WorkspaceMetrics.sidebarInset)
                        .frame(width: sidebarWidth)
                        .background {
                            // Continue the toolbar tint around the card, keeping Graphite glass clear underneath.
                            tint.overlay {
                                if colors.graphiteDark && colors.usesMaterial {
                                    ConnectionSidebar.shape
                                        .padding(WorkspaceMetrics.sidebarInset)
                                        .blendMode(.destinationOut)
                                }
                            }
                            .compositingGroup()
                        }
                }
                VStack(spacing: 0) {
                    toolbar(colors).background(tint)
                    GeometryReader { content in
                        VStack(spacing: 0) {
                            ExistingView(view: workspace.container)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background { WorkspaceBackdrop(workspace: workspace, colors: colors) }
                                .transaction { $0.animation = nil }
                            if workspace.showsBottomPanel || workspace.showsPanelShortcuts {
                                bottomDrawer(colors, available: content.size)
                                    .background(tint)
                            }
                        }
                    }
                }
                if workspace.showsRightPanel {
                    RightPanelFrame(workspace: workspace, colors: colors, available: geometry.size.width)
                        .background(tint)
                }
            }
            .overlay(alignment: .topLeading) {
                if showsSidebar {
                    SidebarDivider(colors: colors, isDragging: sidebarTranslation != 0,
                                   onDrag: { sidebarTranslation = $0 },
                                   onEnd: { finishSidebarResize($0, available: geometry.size.width) })
                        .frame(width: sidebarWidth, alignment: .trailing)
                }
            }
            .overlay { overlays(colors) }
            .overlay {
                if let update = workspace.updates.available {
                    UpdateDialog(update: update, colors: colors,
                                 onOpen: {
                                     NSWorkspace.shared.open(update.pageURL)
                                     workspace.updates.dismiss()
                                 },
                                 onDismiss: { workspace.updates.dismiss() })
                }
            }
            .overlay(alignment: .topTrailing) {
                if workspace.settings.enableNotifications {
                    ToastStackView(center: workspace.toasts, colors: colors)
                        .padding(.top, Self.toastTopInset)
                        .padding(.trailing, 12)
                }
            }
        }
        .font(Typography.Token.body.font)
        .foregroundStyle(colors.foreground)
        .ignoresSafeArea()
        .onChange(of: workspace.showsBottomPanel) { wasOpen, isOpen in
            if wasOpen && !isOpen && workspace.activePane != nil {
                workspace.focus(groupId: workspace.activeGroup.id)
            }
        }
        .onChange(of: workspace.activePortForwards?.id) { _, id in
            if workspace.portForwardDialog?.id != id { workspace.closePortForwarding() }
        }
    }

    private func toggleBottomPanel() {
        // A drag or restored layout already has its final position. Only animate button presses.
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.24)) {
            workspace.toggleBottomPanel()
        }
    }

    private func bottomDrawer(_ colors: ChromeColors, available: CGSize) -> some View {
        let bar = BottomPanelBar(workspace: workspace, colors: colors, width: available.width,
                                 toggle: toggleBottomPanel)
        let sizing = BottomPanelSizing(available: available.height, savedSize: workspace.settings.bottomPanelSize)
        // Slide the drawer from the capsule's resting position without animating the terminal grid.
        return ZStack(alignment: .bottom) {
            if workspace.showsBottomPanel {
                BottomPanelFrame(workspace: workspace, colors: colors, bar: bar, sizing: sizing)
                    .transition(.offset(y: max(0, sizing.height() - BottomPanelBar.height)))
                    .zIndex(1)
            } else {
                bar.transition(.identity)
            }
        }
    }

    /// Use 18% of the window until the first resize, then the dragged width in points.
    private func resolvedSidebarWidth(available: CGFloat, translation: CGFloat = 0) -> Double {
        let range = AppSettingsDefaults.sidebarWidthRange
        let resting = workspace.settings.sidebarWidth ?? available * 0.18
        let clamped = min(range.upperBound, max(range.lowerBound, resting))
        return min(range.upperBound, max(range.lowerBound, clamped + translation))
    }

    private func finishSidebarResize(_ translation: CGFloat, available: CGFloat) {
        defer { sidebarTranslation = 0 }
        let resized = resolvedSidebarWidth(available: available, translation: translation)
        guard resized != resolvedSidebarWidth(available: available) else { return }
        workspace.settings.sidebarWidth = resized
        workspace.settings.save()
    }

    /// One modal at a time, in the order the original can reach them.
    @ViewBuilder
    private func overlays(_ colors: ChromeColors) -> some View {
        if let pending = workspace.connectionDialog {
            ZStack {
                SwiftUI.Color.black.opacity(0.15)
                ConnectionDialog(store: workspace.connections, editing: pending.editing,
                                 appearance: workspace.appearance,
                                 onConnect: { request in
                                     workspace.connectionDialog = nil
                                     workspace.connect(request)
                                 },
                                 onCancel: { workspace.connectionDialog = nil })
                    .id(pending.id)
            }
        } else if let pane = workspace.paneAwaitingTrust {
            HostKeyTrustDialog(host: pane.host, port: pane.port, fingerprint: pane.fingerprint ?? "",
                               expectedFingerprint: pane.expectedFingerprint,
                               colors: colors, isTrusting: pane.busy,
                               onTrust: { pane.start(trusting: true) },
                               onCancel: { pane.disconnect() })
        } else if let pane = workspace.paneAwaitingKeyboardInteractive,
                  let challenge = pane.keyboardInteractive {
            KeyboardInteractiveDialog(host: pane.host, challenge: challenge, colors: colors,
                                      onSubmit: { pane.respondKeyboardInteractive($0) },
                                      onCancel: { pane.disconnect() })
                .id(challenge.id)
        } else if let forwards = workspace.portForwardDialog {
            PortForwardDialog(session: forwards, store: workspace.connections, colors: colors,
                              onClose: { workspace.closePortForwarding() })
                .id(forwards.id)
        } else if workspace.settingsOpen {
            SettingsDialog(settings: workspace.settings, appearance: workspace.appearance,
                           onCheckForUpdates: { workspace.updates.checkForUpdates() },
                           onClose: { workspace.settingsOpen = false })
        }
    }

    private func toolbar(_ colors: ChromeColors) -> some View {
        HStack(spacing: 8) {
            if !showsSidebar {
                iconButton("Toggle Connection Manager", .showSidebar, colors: colors) {
                    workspace.zenMode = false
                    workspace.sidebarVisible = true
                }
            }
            HStack(spacing: 4) {
                if workspace.hasAnyTabs {
                    workspaceTabs(colors)
                    Button { newTabMenuOpen.toggle() } label: {
                        ChromeIcon.newTab.view(size: 14)
                    }
                    .buttonStyle(ChromeButtonStyle(colors: colors, box: 28, selected: newTabMenuOpen))
                    .accessibilityLabel("Open New Tab")
                    .help("Open New Tab")
                    .popover(isPresented: $newTabMenuOpen, arrowEdge: .bottom) {
                        NewTabMenuView(workspace: workspace, colors: colors, dismiss: { newTabMenuOpen = false })
                    }
                } else {
                    Text("Workspace")
                        .font(Typography.Token.bodySemibold.font)
                        .padding(.leading, PageCapsule.inset)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                iconButton("Toggle Bottom Panel",
                           workspace.showsBottomPanel ? .bottomPanelClose : .bottomPanelOpen,
                           colors: colors, selected: workspace.showsBottomPanel,
                           disabled: workspace.activePane == nil, action: toggleBottomPanel)
                iconButton("Toggle Right Panel",
                           workspace.rightPanelVisible ? .rightPanelClose : .rightPanelOpen,
                           colors: colors, selected: workspace.rightPanelVisible,
                           disabled: workspace.activePane == nil) { workspace.rightPanelVisible.toggle() }
                iconButton("Toggle Zen Mode", workspace.zenMode ? .minimize : .maximize,
                           colors: colors, size: 14, selected: workspace.zenMode) {
                    workspace.zenMode.toggle()
                }
                ChromeIconMenu(title: "More Workspace Actions", icon: .more, colors: colors) {
                    Button("Port Forwarding…", systemImage: "network") { workspace.openPortForwarding() }
                        .disabled(workspace.activePortForwards == nil)
                    Divider()
                    Button("Settings…", systemImage: "gearshape") { workspace.settingsOpen = true }
                }
            }
            .padding(3)
            .modifier(WorkspaceGlass(colors: colors, shape: Capsule()))
        }
        .padding(.trailing, 12)
        .padding(.leading, showsSidebar ? WorkspaceMetrics.contentInset - PageCapsule.inset : 92)
        .frame(height: WorkspaceMetrics.toolbarHeight)
        .overlay(alignment: .bottom) {
            if colors.increaseContrast { Rectangle().fill(colors.hairline).frame(height: 1) }
        }
    }

    private func workspaceTabs(_ colors: ChromeColors) -> some View {
        let pages = workspace.pages.compactMap { page -> PageCapsule? in
            let sessions = workspace.sessions(of: page)
            return sessions.isEmpty ? nil : PageCapsule(workspace: workspace, page: page, sessions: sessions, colors: colors)
        }
        let spacing: CGFloat = 4
        let contentWidth = pages.reduce(0) { $0 + $1.contentWidth }
            + CGFloat(max(0, pages.count - 1)) * spacing

        return ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: spacing) {
                    ForEach(pages, id: \.page.id) { $0 }
                }
            }
            .scrollIndicators(.hidden)
            .onChange(of: workspace.activeTab?.id, initial: true) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
        .frame(minWidth: 0, maxWidth: contentWidth)
        .frame(height: PageCapsule.height)
    }

    private func iconButton(_ title: String, _ icon: ChromeIcon, colors: ChromeColors,
                            size: CGFloat = 17, box: CGFloat = 28, selected: Bool = false,
                            disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { icon.view(size: size) }
            .buttonStyle(ChromeButtonStyle(colors: colors, box: box, selected: selected))
            .disabled(disabled)
            .opacity(disabled ? 0.5 : 1)
            .accessibilityLabel(title)
            .help(title)
    }
}

@MainActor
struct ChromeButtonStyle: ButtonStyle {
    let colors: ChromeColors
    let box: CGFloat
    let selected: Bool
    var fillsSelection = true

    func makeBody(configuration: Configuration) -> some View {
        ChromeButtonBody(label: configuration.label, colors: colors, box: box,
                         selected: selected, fillsSelection: fillsSelection, pressed: configuration.isPressed)
    }
}

@MainActor
private struct ChromeButtonBody<Label: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let label: Label
    let colors: ChromeColors
    let box: CGFloat
    let selected: Bool
    let fillsSelection: Bool
    let pressed: Bool
    @State private var hovering = false

    var body: some View {
        label
            .foregroundStyle(selected && !colors.increaseContrast ? Color(nsColor: colors.primary)
                             : pressed || hovering || selected ? colors.foreground : colors.muted)
            .frame(width: box, height: box)
            .background(pressed ? colors.foreground.opacity(0.12) : selected && fillsSelection ? colors.selectedRow : hovering ? colors.hoveredRow : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
