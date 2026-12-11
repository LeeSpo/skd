import AppKit
import SwiftUI

@MainActor
package struct WorkspaceChrome: View {
    @Bindable var workspace: Workspace
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var newTabMenuOpen = false
    @State private var sidebarTranslation: CGFloat = 0

    package init(workspace: Workspace) {
        self.workspace = workspace
    }

    /// The toolbar is 44pt tall, so the stack starts just below it.
    private static let toastTopInset: CGFloat = 52

    private var showsSidebar: Bool { workspace.sidebarVisible && !workspace.zenMode }

    package var body: some View {
        let colors = ChromeColors(palette: workspace.appearance.palette, dark: scheme == .dark,
                                  reduceTransparency: reduceTransparency, increaseContrast: contrast == .increased)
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
                        .frame(width: sidebarWidth)
                }
                VStack(spacing: 0) {
                    toolbar(colors)
                    GeometryReader { content in
                        VStack(spacing: 0) {
                            ExistingView(view: workspace.container)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            if workspace.showsBottomPanel {
                                BottomPanelFrame(workspace: workspace, colors: colors,
                                                 available: content.size.height)
                            }
                        }
                    }
                }
                if workspace.showsRightPanel {
                    RightPanelFrame(workspace: workspace, colors: colors, available: geometry.size.width)
                }
            }
            .overlay(alignment: .topLeading) {
                if showsSidebar {
                    SidebarDivider(colors: colors, edge: sidebarWidth, isDragging: sidebarTranslation != 0,
                                   onDrag: { sidebarTranslation = $0 },
                                   onEnd: { finishSidebarResize($0, available: geometry.size.width) })
                }
            }
            .overlay { overlays(colors) }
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
        .onChange(of: workspace.activePortForwards?.id) { _, id in
            if workspace.portForwardDialog?.id != id { workspace.closePortForwarding() }
        }
    }

    /// `leftSidebarSize` in `src/lib/layout-config.ts`: 18% of the window until
    /// the first resize, then the dragged width in points.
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
                    .padding(.horizontal, 4)
                    .accessibilityLabel("Open New Tab")
                    .help("Open New Tab")
                    .popover(isPresented: $newTabMenuOpen, arrowEdge: .bottom) {
                        NewTabMenuView(workspace: workspace, colors: colors, dismiss: { newTabMenuOpen = false })
                    }
                } else {
                    Text("Workspace")
                        .font(Typography.Token.bodySemibold.font)
                        .padding(.leading, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                iconButton("Toggle Bottom Panel",
                           workspace.bottomPanelVisible ? .bottomPanelClose : .bottomPanelOpen,
                           colors: colors, selected: workspace.bottomPanelVisible,
                           disabled: workspace.activePane == nil) { workspace.bottomPanelVisible.toggle() }
                iconButton("Toggle Right Panel",
                           workspace.rightPanelVisible ? .rightPanelClose : .rightPanelOpen,
                           colors: colors, selected: workspace.rightPanelVisible,
                           disabled: workspace.activePane == nil) { workspace.rightPanelVisible.toggle() }
                iconButton("Toggle Zen Mode", .maximize, colors: colors, selected: workspace.zenMode) {
                    workspace.zenMode.toggle()
                }
                iconButton("Port Forwarding…", .portForwarding, colors: colors,
                           selected: workspace.portForwardDialog != nil,
                           disabled: workspace.activePortForwards == nil) { workspace.openPortForwarding() }
                iconButton("Options", .settings, colors: colors) { workspace.settingsOpen = true }
            }
        }
        .padding(.horizontal, 12)
        .padding(.leading, showsSidebar ? 0 : 80)
        .frame(height: 44)
        .background(colors.toolbarTint)
        .overlay(alignment: .bottom) {
            Rectangle().fill(colors.hairline).frame(height: 1)
        }
    }

    private func workspaceTabs(_ colors: ChromeColors) -> some View {
        let pages = workspace.pages.compactMap { page -> (page: WorkspacePage, sessions: [PaneSession])? in
            let sessions = workspace.sessions(of: page)
            return sessions.isEmpty ? nil : (page, sessions)
        }
        let tabCount = pages.flatMap(\.sessions).reduce(0) { $0 + $1.tabs.count }
        let paneDividers = pages.reduce(0) { $0 + $1.sessions.count - 1 }
        let spacing: CGFloat = 4

        return GeometryReader { geometry in
            let available = geometry.size.width - CGFloat(max(0, pages.count - 1)) * spacing - CGFloat(paneDividers)
            let tabWidth = max(72, available / CGFloat(max(1, tabCount)))
            ScrollView(.horizontal) {
                HStack(spacing: spacing) {
                    ForEach(pages, id: \.page.id) { page, sessions in
                        PageCapsule(workspace: workspace, page: page, sessions: sessions, colors: colors, tabWidth: tabWidth)
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
        .frame(height: 28)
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

/// `ResizableHandle` in `src/components/ui/resizable.tsx`: invisible at rest,
/// with a 1pt `primary` line that appears while hovered or dragged.
@MainActor
private struct SidebarDivider: View {
    let colors: ChromeColors
    /// The sidebar's trailing edge, where the line sits.
    let edge: CGFloat
    let isDragging: Bool
    let onDrag: (CGFloat) -> Void
    let onEnd: (CGFloat) -> Void
    @State private var isHovering = false

    /// The sidebar half of Tauri's `after:w-4` hit area. The other half would
    /// take presses from the terminal's left edge, which has to keep selecting text.
    private static let hitWidth: CGFloat = 8

    var body: some View {
        SidebarResizeHandle(onDrag: onDrag, onEnd: onEnd)
            .frame(width: Self.hitWidth)
            .frame(maxHeight: .infinity)
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(isHovering || isDragging ? Color(nsColor: colors.primary) : Color.clear)
                    .frame(width: 1)
                    .allowsHitTesting(false)
            }
            .animation(.easeOut(duration: 0.15), value: isHovering)
            .onHover { isHovering = $0 }
            .padding(.leading, max(0, edge - Self.hitWidth))
    }
}

@MainActor
private struct SidebarResizeHandle: NSViewRepresentable {
    let onDrag: (CGFloat) -> Void
    let onEnd: (CGFloat) -> Void

    func makeNSView(context: Context) -> SidebarResizeHandleView {
        let view = SidebarResizeHandleView()
        view.identifier = NSUserInterfaceItemIdentifier("skd-sidebar-divider")
        return view
    }

    func updateNSView(_ view: SidebarResizeHandleView, context: Context) {
        view.onDrag = onDrag
        view.onEnd = onEnd
    }
}

@MainActor
private final class SidebarResizeHandleView: NSView {
    var onDrag: ((CGFloat) -> Void)?
    var onEnd: ((CGFloat) -> Void)?
    private var startX: CGFloat?

    // The workspace window allows background dragging, so claim the press at the AppKit hit target.
    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(visibleRect, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        startX = event.locationInWindow.x
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startX else { return }
        onDrag?(event.locationInWindow.x - startX)
    }

    override func mouseUp(with event: NSEvent) {
        guard let startX else { return }
        self.startX = nil
        onEnd?(event.locationInWindow.x - startX)
    }
}

@MainActor
private struct RightPanelFrame: View {
    @Bindable var workspace: Workspace
    let colors: ChromeColors
    let available: CGFloat
    @GestureState private var translation: CGFloat = 0

    private var restingWidth: Double { width(workspace.settings.rightPanelWidth ?? available * 0.24) }

    private func width(_ proposed: Double) -> Double {
        let range = AppSettingsDefaults.rightPanelWidthRange
        return min(range.upperBound, max(range.lowerBound, proposed))
    }

    var body: some View {
        HStack(spacing: 0) {
            Rectangle()
                .fill(colors.hairline)
                .frame(width: 4)
                .onHover { inside in
                    if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                }
                .gesture(
                    DragGesture(coordinateSpace: .global)
                        .updating($translation) { value, translation, _ in
                            translation = value.translation.width
                        }
                        .onEnded { value in
                            workspace.settings.rightPanelWidth = width(restingWidth - value.translation.width)
                            workspace.settings.save()
                        }
                )
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Picker("Right Panel", selection: $workspace.rightPanelTab) {
                        ForEach(Workspace.RightPanelTab.allCases, id: \.self) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer(minLength: 0)
                    if workspace.rightPanelTab == .monitor, workspace.activeMonitorSSH != nil {
                        MonitorPanelPicker(settings: workspace.settings)
                    }
                    Button {
                        workspace.rightPanelVisible = false
                    } label: {
                        ChromeIcon.rightPanelClose.view(size: 14)
                    }
                    .buttonStyle(ChromeButtonStyle(colors: colors, box: 28, selected: false))
                    .accessibilityLabel("Close Right Panel")
                }
                .padding(.horizontal, 10)
                .frame(height: 44)
                .background(colors.toolbarTint)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(colors.hairline).frame(height: 1)
                }
                if let ssh = workspace.activeMonitorSSH, let pane = workspace.activePane {
                    Group {
                        if workspace.rightPanelTab == .monitor {
                            SystemMonitor(session: ssh, panels: workspace.settings.monitorPanels, colors: colors)
                        } else {
                            LogMonitor(model: pane.logMonitor, session: ssh, colors: colors)
                        }
                    }
                    .id(ObjectIdentifier(ssh))
                } else {
                    Text(workspace.rightPanelTab == .monitor ? "Connect to an SSH host to view system metrics."
                         : "Connect to an SSH host to view logs.")
                        .font(.callout)
                        .foregroundStyle(colors.muted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(16)
                }
            }
            .frame(maxWidth: .infinity)
            .background(SwiftUI.Color(nsColor: colors.background))
        }
        .frame(width: width(restingWidth - translation))
        .frame(maxHeight: .infinity)
    }
}

package struct BottomPanelSizing {
    private let available: CGFloat
    private let savedSize: Double

    package init(available: CGFloat, savedSize: Double) {
        self.available = max(0, available)
        self.savedSize = savedSize.isFinite ? savedSize : AppSettingsDefaults.bottomPanelSize
    }

    package func height(translation: CGFloat = 0) -> CGFloat {
        let resting = min(available, max(0, available * savedSize / 100))
        return min(available, max(0, resting - translation))
    }

    package func resizedPercent(translation: CGFloat) -> Double? {
        let resizedHeight = height(translation: translation)
        guard available > 0, resizedHeight != height() else { return nil }
        return Double(resizedHeight / available) * 100
    }
}

@MainActor
private struct BottomPanelFrame: View {
    @Bindable var workspace: Workspace
    let colors: ChromeColors
    let available: CGFloat
    @State private var translation: CGFloat = 0
    @State private var isHoveringHandle = false

    private var pane: Pane? { workspace.activePane }
    private var sizing: BottomPanelSizing {
        BottomPanelSizing(available: available, savedSize: workspace.settings.bottomPanelSize)
    }

    /// Changes whenever the browser has to look at another filesystem.
    private var sessionKey: String {
        guard let pane else { return "" }
        return "\(pane.id)|\(pane.connected)|\(pane.kind == .local)"
    }

    private static let headerHeight: CGFloat = 40
    /// Tauri's `after:h-4` hit area, centred on the panel's top edge. The
    /// divider itself takes no layout space, so the panels sit flush.
    private static let hitHeight: CGFloat = 16

    var body: some View {
        let panelHeight = sizing.height(translation: translation)
        let contentHeight = max(0, panelHeight - Self.headerHeight)
        VStack(spacing: 0) {
            header
            Group {
                if workspace.bottomPanelTab == .fileBrowser {
                    FileBrowserPanel(model: workspace.fileBrowser, transferQueue: workspace.transferQueue,
                                     colors: colors, availableHeight: contentHeight,
                                     title: title(of: .fileBrowser), showsHeader: false,
                                     transferSession: { workspace.transferSession(for: $0) },
                                     onOpenLog: { workspace.openInLogMonitor($0, from: $1) },
                                     onOpenRemoteFile: { workspace.openRemoteFile($0, from: $1, mode: $2) })
                } else if let tab = workspace.activeTab, let pane {
                    ComposePane(connectionId: tab.id, isConnected: pane.connected,
                                drafts: workspace.composeDrafts, settings: workspace.settings,
                                colors: colors, sendToTerminal: { workspace.sendToActiveTerminal($0) })
                        .id(tab.id)
                } else {
                    Text("Select a terminal tab to compose commands")
                        .font(.callout)
                        .foregroundStyle(colors.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(height: contentHeight)
        }
        .frame(height: panelHeight, alignment: .top)
        .clipped()
        .overlay(alignment: .top) { handle }
        .task(id: sessionKey) { await attach() }
        .onChange(of: pane?.currentDirectory) { _, directory in
            guard let directory else { return }
            Task { await workspace.fileBrowser.follow(directory) }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Picker("Bottom Panel", selection: $workspace.bottomPanelTab) {
                ForEach(Workspace.BottomPanelTab.allCases, id: \.self) { tab in
                    Text(title(of: tab)).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer(minLength: 0)
            if workspace.bottomPanelTab == .fileBrowser, workspace.fileBrowser.isLoading {
                ProgressView().controlSize(.small)
            }
            Button { workspace.bottomPanelVisible = false } label: { ChromeIcon.down.view(size: 14) }
                .buttonStyle(ChromeButtonStyle(colors: colors, box: 28, selected: false))
                .accessibilityLabel("Close")
                .help("Close")
        }
        .padding(.horizontal, 10)
        .frame(height: Self.headerHeight)
        .background(colors.toolbarTint)
        .overlay(alignment: .bottom) { Rectangle().fill(colors.hairline).frame(height: 1) }
    }

    private func title(of tab: Workspace.BottomPanelTab) -> String {
        switch tab {
        case .fileBrowser: pane?.kind == .local ? "Local Files" : "File Browser"
        case .compose: "Compose"
        }
    }

    private var handle: some View {
        BottomPanelResizeHandle(onDrag: { translation = $0 }, onEnd: finishResize)
            .frame(maxWidth: .infinity)
            .frame(height: Self.hitHeight)
            .overlay {
                Rectangle()
                    .fill(isHoveringHandle || translation != 0 ? Color(nsColor: colors.primary)
                          : Color(nsColor: colors.panelBorder))
                    .frame(height: 1)
                    .allowsHitTesting(false)
            }
            .onHover { isHoveringHandle = $0 }
            .padding(.top, -Self.hitHeight / 2)
    }

    private func finishResize(_ translation: CGFloat) {
        defer { self.translation = 0 }
        guard let percent = sizing.resizedPercent(translation: translation) else { return }
        if percent == 0 {
            workspace.bottomPanelVisible = false
            return
        }
        workspace.settings.bottomPanelSize = percent
        workspace.settings.save()
    }

    private func attach() async {
        let key = sessionKey
        let browser = workspace.fileBrowser
        guard let pane, pane.connected else {
            await browser.detach()
            return
        }
        if pane.kind == .local {
            await browser.attach(LocalSession(), path: pane.currentDirectory)
            return
        }
        guard let ssh = pane.sshSession else {
            await browser.detach()
            return
        }
        do {
            let tab = workspace.activeTab
            let session = try await SftpSession(
                connectionId: tab?.id ?? pane.id.uuidString,
                connectionName: tab.map { workspace.displayName(of: $0) } ?? pane.sessionLabel,
                ssh: ssh)
            guard key == sessionKey, !Task.isCancelled else {
                await session.close()
                return
            }
            await browser.attach(session, path: pane.currentDirectory)
        } catch where key == sessionKey && !Task.isCancelled {
            await browser.report(sshMessage(error))
        } catch {
            return
        }
    }
}

@MainActor
private struct BottomPanelResizeHandle: NSViewRepresentable {
    let onDrag: (CGFloat) -> Void
    let onEnd: (CGFloat) -> Void

    func makeNSView(context: Context) -> BottomPanelResizeHandleView {
        let view = BottomPanelResizeHandleView()
        view.identifier = NSUserInterfaceItemIdentifier("skd-bottom-panel-divider")
        return view
    }

    func updateNSView(_ view: BottomPanelResizeHandleView, context: Context) {
        view.onDrag = onDrag
        view.onEnd = onEnd
    }
}

@MainActor
private final class BottomPanelResizeHandleView: NSView {
    var onDrag: ((CGFloat) -> Void)?
    var onEnd: ((CGFloat) -> Void)?
    private var startY: CGFloat?

    // The workspace window allows background dragging, so claim the press at the AppKit hit target.
    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(visibleRect, cursor: .resizeUpDown)
    }

    override func mouseDown(with event: NSEvent) {
        startY = event.locationInWindow.y
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startY else { return }
        onDrag?(startY - event.locationInWindow.y)
    }

    override func mouseUp(with event: NSEvent) {
        guard let startY else { return }
        self.startY = nil
        onEnd?(startY - event.locationInWindow.y)
    }
}

/// One titlebar capsule per page, with the tabs of each pane kept together.
@MainActor
private struct PageCapsule: View {
    let workspace: Workspace
    let page: WorkspacePage
    let sessions: [PaneSession]
    let colors: ChromeColors
    let tabWidth: CGFloat
    @State private var hoveredTabId: String?

    private var active: Bool { workspace.activePageId == page.id }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(sessions.enumerated()), id: \.element.groupId) { index, session in
                if index > 0 {
                    Rectangle().fill(SwiftUI.Color(nsColor: colors.border)).frame(width: 1)
                }
                ForEach(session.tabs, id: \.id) { tab in
                    tabLabel(tab, in: session)
                }
            }
        }
        .frame(height: 28)
        .background {
            RoundedRectangle(cornerRadius: 6)
                .fill(active ? colors.tabFill : (hoveredTabId != nil ? colors.foreground.opacity(0.05) : .clear))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(.white.opacity(colors.dark ? 0.06 : 0.45), lineWidth: 1)
                .allowsHitTesting(false)
                .opacity(active ? 1 : 0)
        }
        .shadow(color: .black.opacity(colors.dark ? 0.22 : 0.08), radius: 1, y: 1)
    }

    private func tabLabel(_ tab: WorkspaceTab, in session: PaneSession) -> some View {
        let selected = session.tab.id == tab.id
        let isOwner = selected && session.groupId == page.activeGroupId
        let hovered = hoveredTabId == tab.id
        let showIcon = isOwner || (hovered && session.tabs.count > 1)
        let name = workspace.displayName(of: tab)
        let select = { workspace.activateTab(groupId: session.groupId, tabId: tab.id) }
        return Button(action: select) {
            HStack(spacing: 6) {
                if tab.status != .connected {
                    Circle()
                        .fill(tab.status == .connecting ? SwiftUI.Color(nsColor: .systemOrange)
                              : tab.status == .pending ? SwiftUI.Color(nsColor: colors.primary)
                              : SwiftUI.Color(nsColor: colors.destructive))
                        .frame(width: 8, height: 8)
                }
                Text(name)
                    .font(active && selected ? Typography.Token.bodyMedium.font : Typography.Token.body.font)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, showIcon ? 28 : 8)
            .frame(width: tabWidth, height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(active && selected ? colors.foreground : colors.muted)
        .background {
            if active && selected && session.tabs.count > 1 {
                RoundedRectangle(cornerRadius: 5).fill(colors.foreground.opacity(0.08)).padding(2)
            }
        }
        .overlay {
            TabDragSource(workspace: workspace, payload: TabDragPayload(groupId: session.groupId, tabId: tab.id),
                          indicatorColor: colors.primary, onClick: select)
                .accessibilityHidden(true)
        }
        .overlay(alignment: .leading) {
            if showIcon {
                Group {
                    if hovered {
                        Button { workspace.closeTab(groupId: session.groupId, tabId: tab.id) } label: {
                            ChromeIcon.close.view(size: 12).frame(width: 14, height: 14)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(colors.muted)
                        .accessibilityLabel("Close \(name)")
                    } else {
                        (tab.filePage == nil ? ChromeIcon.terminal : ChromeIcon.folder).view(size: 14)
                            .foregroundStyle(colors.muted)
                            .allowsHitTesting(false)
                    }
                }
                .padding(.leading, 10)
            }
        }
        .onHover { inside in
            if inside { hoveredTabId = tab.id }
            else if hovered { hoveredTabId = nil }
        }
        .help(name)
        .contextMenu {
            TabContextMenu(workspace: workspace, groupId: session.groupId, tab: tab, tabs: session.tabs)
        }
    }
}

/// `NewTabMenu` in `src/components/terminal/new-tab-menu.tsx`.
@MainActor
private struct NewTabMenuView: View {
    let workspace: Workspace
    let colors: ChromeColors
    let dismiss: () -> Void
    @State private var query = ""
    @State private var activeIndex = -1
    @FocusState private var searchFocused: Bool

    private var all: [ConnectionRecord] {
        workspace.connections.connections.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    private var recent: [ConnectionRecord] { workspace.connections.recent(limit: 5) }

    private var searchResults: [ConnectionRecord] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        return all.filter {
            $0.name.localizedCaseInsensitiveContains(needle)
                || $0.host.localizedCaseInsensitiveContains(needle)
                || $0.username.localizedCaseInsensitiveContains(needle)
        }
    }

    private var visible: [ConnectionRecord] {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? recent + all : searchResults
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                row("New Local Terminal", .terminal) { open { workspace.openLocalTerminal() } }
                row("New Connection", .add) { open { workspace.newConnection() } }
            }
            .padding(4)

            Divider()

            HStack(spacing: 8) {
                ChromeIcon.search.view(size: 14).foregroundStyle(colors.muted)
                TextField("Search saved connections...", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onChange(of: query) { _, _ in activeIndex = -1 }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.return) {
                        guard visible.indices.contains(activeIndex) else { return .ignored }
                        open { workspace.connect(visible[activeIndex]) }
                        return .handled
                    }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .padding(8)
            .overlay(alignment: .bottom) { Divider() }

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if searchResults.isEmpty {
                            Text("No matching connections")
                                .font(Typography.Token.body.font)
                                .foregroundStyle(colors.muted)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                        } else {
                            heading("Search Results")
                            ForEach(Array(searchResults.enumerated()), id: \.element.id) { index, record in
                                item(record, index: index)
                            }
                        }
                    } else if all.isEmpty {
                        Text("No saved connections")
                            .font(Typography.Token.body.font)
                            .foregroundStyle(colors.muted)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                    } else {
                        if !recent.isEmpty {
                            HStack(spacing: 6) {
                                ChromeIcon.clock.view(size: 12)
                                Text("Recent Connections")
                            }
                            .font(Typography.Token.secondaryMedium.font)
                            .foregroundStyle(colors.muted)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            ForEach(Array(recent.enumerated()), id: \.element.id) { index, record in
                                item(record, index: index)
                            }
                        }
                        heading("All Connections")
                        ForEach(Array(all.enumerated()), id: \.element.id) { index, record in
                            item(record, index: recent.count + index)
                        }
                    }
                }
                .padding(4)
            }
            .frame(maxHeight: 420)
        }
        .frame(width: 340)
        .onAppear { searchFocused = true }
    }

    private func open(_ action: () -> Void) {
        dismiss()
        action()
    }

    private func move(_ direction: Int) {
        guard !visible.isEmpty else { return }
        if activeIndex < 0 {
            activeIndex = direction > 0 ? 0 : visible.count - 1
        } else {
            activeIndex = (activeIndex + direction + visible.count) % visible.count
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(Typography.Token.secondaryMedium.font)
            .foregroundStyle(colors.muted)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }

    private func item(_ record: ConnectionRecord, index: Int) -> some View {
        Button { open { workspace.connect(record) } } label: {
            HStack(alignment: .top, spacing: 8) {
                ChromeIcon.server.view(size: 14)
                    .foregroundStyle(colors.muted)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(record.name)
                            .font(Typography.Token.body.font)
                            .lineLimit(1)
                        Text(record.protocolName)
                            .font(Typography.Token.secondary.font)
                            .foregroundStyle(colors.muted)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(colors.foreground.opacity(0.08), in: RoundedRectangle(cornerRadius: 3))
                    }
                    Text(subtitle(of: record))
                        .font(Typography.Token.secondary.font)
                        .foregroundStyle(colors.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background {
                RoundedRectangle(cornerRadius: 4)
                    .fill(index == activeIndex ? colors.foreground.opacity(0.13) : SwiftUI.Color.clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func subtitle(of record: ConnectionRecord) -> String {
        let user = record.username.isEmpty ? "" : "\(record.username)@"
        let folder = record.folder.isEmpty || record.folder == ConnectionDefaults.rootFolderPath
            ? "" : " · \(record.folder)"
        return "\(user)\(record.host)\(folder)"
    }

    private func row(_ title: String, _ icon: ChromeIcon, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                icon.view(size: 16).foregroundStyle(colors.muted)
                Text(title)
            }
            .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

@MainActor
struct ChromeButtonStyle: ButtonStyle {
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
            .foregroundStyle(pressed || selected ? colors.foreground
                             : hovering ? colors.foreground.opacity(0.74) : colors.muted)
            .frame(width: box, height: box)
            .background(colors.foreground.opacity(pressed ? 0.12 : selected ? 0.10 : hovering ? 0.04 : 0),
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
