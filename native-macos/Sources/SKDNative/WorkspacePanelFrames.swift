import AppKit
import SwiftUI

/// Shows a 1pt divider line while hovered or dragged.
@MainActor
struct SidebarDivider: View {
    let colors: ChromeColors
    /// The sidebar's trailing edge, where the line sits.
    let edge: CGFloat
    let isDragging: Bool
    let onDrag: (CGFloat) -> Void
    let onEnd: (CGFloat) -> Void
    @State private var isHovering = false

    /// Keep the hit area inside the sidebar so text selection works along the terminal’s left edge.
    private static let hitWidth: CGFloat = 8

    var body: some View {
        HorizontalResizeHandle(identifier: "skd-sidebar-divider", onDrag: onDrag, onEnd: onEnd)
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
struct HorizontalResizeHandle: NSViewRepresentable {
    let identifier: String
    let onDrag: (CGFloat) -> Void
    let onEnd: (CGFloat) -> Void

    func makeNSView(context: Context) -> HorizontalResizeHandleView {
        let view = HorizontalResizeHandleView()
        view.identifier = NSUserInterfaceItemIdentifier(identifier)
        return view
    }

    func updateNSView(_ view: HorizontalResizeHandleView, context: Context) {
        view.onDrag = onDrag
        view.onEnd = onEnd
    }
}

@MainActor
final class HorizontalResizeHandleView: NSView {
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
struct RightPanelFrame: View {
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
                .frame(height: WorkspaceMetrics.toolbarHeight)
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

@MainActor
struct BottomPanelFrame: View {
    @Bindable var workspace: Workspace
    let colors: ChromeColors
    let available: CGSize
    @State private var translation: CGFloat = 0
    @State private var isHoveringHandle = false
    // Switching the focused terminal recreates its draft, but must leave focus in the shell.
    @State private var focusNextEditor = true

    private var pane: Pane? { workspace.activePane }
    private var sizing: BottomPanelSizing {
        BottomPanelSizing(available: available.height, savedSize: workspace.settings.bottomPanelSize)
    }

    /// Changes whenever the browser has to look at another filesystem.
    private var sessionKey: String {
        guard let pane else { return "" }
        return "\(pane.id)|\(pane.connected)|\(pane.kind == .local)"
    }

    /// Centre the hit area on the panel’s top edge without taking layout space.
    private static let hitHeight: CGFloat = 16

    var body: some View {
        let panelHeight = sizing.height(translation: translation)
        let bar = BottomPanelBar(fileTitle: pane?.kind == .local ? "Local Files" : "File Browser",
                                 selection: $workspace.bottomPanelTab, colors: colors,
                                 inlineTools: available.width >= 560,
                                 close: { workspace.bottomPanelVisible = false })
        VStack(spacing: 0) {
            if workspace.bottomPanelTab == .fileBrowser {
                FileBrowserPanel(model: workspace.fileBrowser, transferQueue: workspace.transferQueue,
                                 colors: colors, availableHeight: max(0, panelHeight - BottomPanelBar.height),
                                 title: bar.fileTitle, bottomBar: bar,
                                 transferSession: { workspace.transferSession(for: $0) },
                                 onOpenLog: { workspace.openInLogMonitor($0, from: $1) },
                                 onOpenRemoteFile: { workspace.openRemoteFile($0, from: $1, mode: $2) })
                    .onAppear { focusNextEditor = true }
            } else {
                bar
                if let tab = workspace.activeTab, let pane {
                    ComposePane(connectionId: tab.id, isConnected: pane.connected, focusOnOpen: focusNextEditor,
                                drafts: workspace.composeDrafts, settings: workspace.settings,
                                colors: colors, sendToTerminal: { workspace.sendToActiveTerminal($0) })
                        .id(tab.id)
                        .onAppear { focusNextEditor = false }
                } else {
                    Text("Select a terminal tab to compose commands")
                        .font(.callout)
                        .foregroundStyle(colors.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(height: panelHeight, alignment: .top)
        .background(Color(nsColor: colors.panelSurface))
        .clipped()
        .overlay(alignment: .top) { handle }
        .task(id: sessionKey) { await attach() }
        .onChange(of: pane?.currentDirectory) { _, directory in
            guard let directory else { return }
            Task { await workspace.fileBrowser.follow(directory) }
        }
    }

    private var handle: some View {
        BottomPanelResizeHandle(onDrag: { translation = $0 }, onEnd: finishResize)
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
