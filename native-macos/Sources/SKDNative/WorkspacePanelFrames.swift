import AppKit
import SwiftUI

/// Keep the 8pt resize target on the panel side of the line, clear of terminal text.
@MainActor
struct SidebarDivider: View {
    let colors: ChromeColors
    var rightPanel = false
    let isDragging: Bool
    var onDragStart: (() -> Void)? = nil
    let onDrag: (CGFloat) -> Void
    let onEnd: (CGFloat) -> Void
    @State private var isHovering = false

    var body: some View {
        HorizontalResizeHandle(identifier: rightPanel ? "skd-right-panel-divider" : "skd-sidebar-divider",
                               onDragStart: onDragStart, onDrag: onDrag, onEnd: onEnd)
            .frame(width: 8)
            .frame(maxHeight: .infinity)
            .overlay(alignment: rightPanel ? .leading : .trailing) {
                Rectangle()
                    .fill(isHovering || isDragging ? Color(nsColor: colors.primary)
                          : rightPanel ? colors.hairline : Color.clear)
                    .frame(width: 1)
                    .allowsHitTesting(false)
            }
            .animation(.easeOut(duration: 0.15), value: isHovering)
            .onHover { isHovering = $0 }
    }
}

@MainActor
struct HorizontalResizeHandle: NSViewRepresentable {
    let identifier: String
    var onDragStart: (() -> Void)? = nil
    let onDrag: (CGFloat) -> Void
    let onEnd: (CGFloat) -> Void

    func makeNSView(context: Context) -> HorizontalResizeHandleView {
        let view = HorizontalResizeHandleView()
        view.identifier = NSUserInterfaceItemIdentifier(identifier)
        return view
    }

    func updateNSView(_ view: HorizontalResizeHandleView, context: Context) {
        view.onDragStart = onDragStart
        view.onDrag = onDrag
        view.onEnd = onEnd
    }
}

@MainActor
final class HorizontalResizeHandleView: NSView {
    var onDragStart: (() -> Void)?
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
        onDragStart?()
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

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil, startX != nil {
            startX = nil
            onEnd?(0)
        }
    }
}

/// A short underline marks the current tool or the focused side of a transfer tab.
struct PanelTitle: View {
    let title: String
    let active: Bool
    let colors: ChromeColors

    var body: some View {
        Text(title)
            .font(Typography.Token.denseMedium.font)
            .foregroundStyle(active ? colors.foreground : colors.muted)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) {
                if active {
                    Capsule().fill(colors.increaseContrast ? colors.foreground : Color(nsColor: colors.primary))
                        .frame(height: 2)
                }
            }
    }
}

struct PanelTab<Item: Equatable>: View {
    let title: String
    let item: Item
    @Binding var selection: Item
    let colors: ChromeColors

    var body: some View {
        let active = selection == item
        Button { selection = item } label: {
            PanelTitle(title: title, active: active, colors: colors)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// Compact native menus for values in the right panel's headings and toolbar.
struct PanelValueMenu<Content: View>: View {
    let label: String
    let value: String
    let colors: ChromeColors
    @ViewBuilder var content: Content

    var body: some View {
        Menu {
            content
        } label: {
            HStack(spacing: 4) {
                Text(value).lineLimit(1).truncationMode(.middle)
                    .font(Typography.Token.secondaryMedium.font)
                    .monospacedDigit()
                ChromeIcon.down.view(size: 9)
            }
            .foregroundStyle(colors.muted)
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .accessibilityLabel(label)
        .accessibilityValue(value)
        .help(label)
    }
}

struct RightPanelPlaceholder: View {
    let symbol: String
    let text: String
    let colors: ChromeColors

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(Typography.Token.pageTitle.font)
                .accessibilityHidden(true)
            Text(text)
                .font(Typography.Token.dense.font)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 200)
        }
        .foregroundStyle(colors.muted)
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
struct SidebarFrame: View {
    let workspace: Workspace
    let colors: ChromeColors
    let tint: Color
    let defaultWidth: Double
    @State private var translation: CGFloat = 0

    private var restingWidth: Double { width(workspace.settings.sidebarWidth ?? defaultWidth) }

    private func width(_ proposed: Double) -> Double {
        let range = AppSettingsDefaults.sidebarWidthRange
        return min(range.upperBound, max(range.lowerBound, proposed))
    }

    var body: some View {
        ConnectionSidebar(store: workspace.connections, colors: colors,
                          appearance: workspace.appearance,
                          activeConnectionId: workspace.activeConnectionId,
                          onConnect: { workspace.connect($0) },
                          onEdit: { workspace.editConnection($0) },
                          onNewConnection: { workspace.newConnection() },
                          onNewLocalTerminal: { workspace.openLocalTerminal() },
                          onToggleSidebar: { workspace.sidebarVisible = false })
            .padding(WorkspaceMetrics.sidebarInset)
            .frame(width: width(restingWidth + translation))
            .background { sidebarBackdrop }
            .overlay(alignment: .trailing) {
                SidebarDivider(colors: colors, isDragging: translation != 0,
                               onDragStart: { workspace.beginInteractiveResize() },
                               onDrag: { translation = $0 },
                               onEnd: finishResize)
            }
    }

    @ViewBuilder
    private var sidebarBackdrop: some View {
        // Continue the toolbar tint around the card, keeping Graphite glass clear underneath.
        if colors.graphiteDark && colors.usesMaterial {
            tint.overlay {
                ConnectionSidebar.shape
                    .padding(WorkspaceMetrics.sidebarInset)
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
        } else {
            tint
        }
    }

    private func finishResize(_ translation: CGFloat) {
        defer {
            self.translation = 0
            workspace.endInteractiveResize()
        }
        let resized = width(restingWidth + translation)
        guard resized != restingWidth else { return }
        workspace.settings.sidebarWidth = resized
        workspace.settings.save()
    }
}

@MainActor
struct RightPanelFrame: View {
    @Bindable var workspace: Workspace
    let colors: ChromeColors
    let defaultWidth: Double
    @State private var translation: CGFloat = 0

    private var restingWidth: Double { width(workspace.settings.rightPanelWidth ?? defaultWidth) }

    private func width(_ proposed: Double) -> Double {
        let range = AppSettingsDefaults.rightPanelWidthRange
        return min(range.upperBound, max(range.lowerBound, proposed))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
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
                let monitor = workspace.rightPanelTab == .monitor
                RightPanelPlaceholder(symbol: monitor ? "waveform.path.ecg" : "doc.text",
                                      text: monitor ? "Connect to an SSH host to view system metrics."
                                                    : "Connect to an SSH host to view logs.",
                                      colors: colors)
            }
        }
        .frame(width: width(restingWidth - translation))
        .frame(maxHeight: .infinity)
        .background(Color(nsColor: colors.panelSurface))
        .overlay(alignment: .leading) {
            SidebarDivider(colors: colors, rightPanel: true, isDragging: translation != 0,
                           onDragStart: { workspace.beginInteractiveResize() },
                           onDrag: { translation = $0 }, onEnd: finishResize)
        }
    }

    private var header: some View {
        HStack(spacing: 4) {
            HStack(spacing: 16) {
                ForEach(Workspace.RightPanelTab.allCases, id: \.self) { tab in
                    PanelTab(title: tab.rawValue, item: tab, selection: $workspace.rightPanelTab, colors: colors)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            if workspace.rightPanelTab == .monitor, workspace.activeMonitorSSH != nil {
                MonitorPanelPicker(settings: workspace.settings, colors: colors)
            }
            Button { workspace.rightPanelVisible = false } label: {
                ChromeIcon.chevronRight.view(size: 11)
            }
            .buttonStyle(ChromeButtonStyle(colors: colors, box: 26, selected: false))
            .accessibilityLabel("Close Right Panel")
            .help("Close Right Panel")
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .frame(height: WorkspaceMetrics.toolbarHeight)
        .background(alignment: .bottom) { Rectangle().fill(colors.hairline).frame(height: 1) }
    }

    private func finishResize(_ translation: CGFloat) {
        defer {
            self.translation = 0
            workspace.endInteractiveResize()
        }
        let resized = width(restingWidth - translation)
        guard resized != restingWidth else { return }
        workspace.settings.rightPanelWidth = resized
        workspace.settings.save()
    }
}

@MainActor
struct BottomPanelFrame: View {
    let workspace: Workspace
    let colors: ChromeColors
    let tint: Color
    let layout: BottomPanelBarLayout
    let sizing: BottomPanelSizing
    let openProgress: CGFloat
    let toggle: () -> Void
    @State private var translation: CGFloat = 0
    @State private var isHoveringHandle = false
    // Switching the focused terminal recreates its draft, but must leave focus in the shell.
    @State private var focusNextEditor = true
    @State private var composeFocusRequest = 0
    @State private var fileListFocusRequest = 0

    private var pane: Pane? { workspace.activePane }
    private var fileTitle: String { pane?.kind == .local ? "Local Files" : "Files" }

    /// Changes whenever the browser has to look at another filesystem while expanded.
    private var sessionKey: String {
        guard workspace.showsBottomPanel, let pane else { return "" }
        return "\(pane.id)|\(pane.connected)|\(pane.kind == .local)"
    }

    /// Centre the hit area on the panel’s top edge without taking layout space.
    private static let hitHeight: CGFloat = 16

    var body: some View {
        let progress = min(1, max(0, openProgress))
        let restingHeight = sizing.height(translation: translation)
        let collapsedHeight = BottomPanelBarLayout.height
        let drawerHeight = collapsedHeight + (restingHeight - collapsedHeight) * progress
        let bodyTargetHeight = max(0, restingHeight - collapsedHeight)
        let showsBody = workspace.showsBottomPanel || progress > 0.001

        VStack(spacing: 0) {
            headerBar(progress: progress)
            if showsBody {
                panelBody(availableHeight: bodyTargetHeight)
                    .frame(height: bodyTargetHeight, alignment: .top)
                    .opacity(min(1, progress * 1.5))
                    .allowsHitTesting(workspace.showsBottomPanel)
            }
        }
        .frame(height: drawerHeight, alignment: .top)
        .background {
            ZStack {
                tint
                Color(nsColor: colors.panelSurface)
                    .opacity(progress)
            }
        }
        .clipped()
        .overlay(alignment: .top) {
            if workspace.showsBottomPanel {
                handle.opacity(progress)
            } else if progress > 0.001 {
                Rectangle()
                    .fill(colors.hairline)
                    .frame(height: 1)
                    .opacity(progress)
                    .allowsHitTesting(false)
            }
        }
        .task(id: sessionKey) { await attach() }
        .onChange(of: workspace.showsBottomPanel) { _, isOpen in
            if !isOpen {
                focusNextEditor = true
            } else if workspace.bottomPanelTab == .compose {
                composeFocusRequest += 1
            }
        }
        .onChange(of: pane?.currentDirectory) { _, directory in
            guard workspace.showsBottomPanel, let directory else { return }
            Task { await workspace.fileBrowser.follow(directory) }
        }
    }

    private func headerBar(progress: CGFloat) -> some View {
        let directoryOpacity = max(0, 1 - progress * 2)
        let inlineToolsOpacity = max(0, min(1, (progress - 0.25) / 0.75))
        return BottomPanelBar(workspace: workspace, colors: colors, layout: layout,
                              openProgress: progress, toggle: toggle) {
            if !workspace.showsBottomPanel {
                // Only read the shell's path here. Opening a listing or SFTP is the drawer's job.
                if layout.showsDirectory, directoryOpacity > 0.01,
                   let pane = workspace.activePane, let path = pane.currentDirectory {
                    BottomPanelDirectoryBreadcrumb(path: path, local: pane.kind == .local, colors: colors)
                        .padding(.leading, 4)
                        .opacity(directoryOpacity)
                }
                Spacer(minLength: 0)
            } else if workspace.bottomPanelTab == .fileBrowser {
                if workspace.fileBrowser.isAttached && layout.inlineTools {
                    FileBrowserToolbar(model: workspace.fileBrowser, colors: colors, inlineTools: true,
                                       onRestoreListFocus: { fileListFocusRequest += 1 })
                        .opacity(inlineToolsOpacity)
                } else {
                    Spacer(minLength: 0)
                }
                if workspace.fileBrowser.isLoading {
                    ProgressView().controlSize(.small)
                        .opacity(inlineToolsOpacity)
                }
            } else {
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private func panelBody(availableHeight: CGFloat) -> some View {
        if workspace.bottomPanelTab == .fileBrowser {
            FileBrowserPanel(model: workspace.fileBrowser, transferQueue: workspace.transferQueue,
                             colors: colors, availableHeight: availableHeight,
                             title: fileTitle, showsHeader: false,
                             externalInlineTools: layout.inlineTools,
                             externalFocusRequest: fileListFocusRequest,
                             transferSession: { workspace.transferSession(for: $0) },
                             onOpenLog: { workspace.openInLogMonitor($0, from: $1) },
                             onOpenRemoteFile: { workspace.openRemoteFile($0, from: $1, mode: $2) })
                .onAppear { focusNextEditor = true }
        } else if let tab = workspace.activeTab, let pane {
            ComposePane(connectionId: tab.id, isConnected: pane.connected, focusOnOpen: focusNextEditor,
                        focusRequest: composeFocusRequest, drafts: workspace.composeDrafts,
                        settings: workspace.settings, colors: colors,
                        sendToTerminal: { workspace.sendToActiveTerminal($0) })
                .id(tab.id)
                .onAppear { focusNextEditor = false }
        } else {
            Text("Select a terminal tab to compose commands")
                .font(.callout)
                .foregroundStyle(colors.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var handle: some View {
        BottomPanelResizeHandle(onDragStart: { workspace.beginInteractiveResize() },
                                onDrag: { translation = $0 }, onEnd: finishResize)
            .frame(maxWidth: .infinity)
            .frame(height: Self.hitHeight)
            .overlay {
                Rectangle()
                    .fill(isHoveringHandle || translation != 0 ? Color(nsColor: colors.primary)
                          : colors.hairline)
                    .frame(height: 1)
                    .allowsHitTesting(false)
            }
            .onHover { isHoveringHandle = $0 }
            .padding(.top, -Self.hitHeight / 2)
    }

    private func finishResize(_ translation: CGFloat) {
        defer {
            self.translation = 0
            workspace.endInteractiveResize()
        }
        guard let percent = sizing.resizedPercent(translation: translation) else { return }
        if percent == 0 {
            workspace.bottomPanelVisible = false
            return
        }
        workspace.settings.bottomPanelSize = percent
        workspace.settings.save()
    }

    private func attach() async {
        guard workspace.showsBottomPanel else { return }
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
    var onDragStart: (() -> Void)? = nil
    let onDrag: (CGFloat) -> Void
    let onEnd: (CGFloat) -> Void

    func makeNSView(context: Context) -> BottomPanelResizeHandleView {
        let view = BottomPanelResizeHandleView()
        view.identifier = NSUserInterfaceItemIdentifier("skd-bottom-panel-divider")
        return view
    }

    func updateNSView(_ view: BottomPanelResizeHandleView, context: Context) {
        view.onDragStart = onDragStart
        view.onDrag = onDrag
        view.onEnd = onEnd
    }
}

@MainActor
private final class BottomPanelResizeHandleView: NSView {
    var onDragStart: (() -> Void)?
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
        onDragStart?()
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

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil, startY != nil {
            startY = nil
            onEnd?(0)
        }
    }
}
