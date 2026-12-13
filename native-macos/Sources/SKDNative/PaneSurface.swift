import AppKit
import SwiftTerm
import SwiftUI

@MainActor
final class PaneSurface: NSView {
    let pane: Pane
    override var acceptsFirstResponder: Bool { true }

    init(pane: Pane, appearance: ChromeAppearance, settings: AppSettings, isLocal: Bool,
         name: String, isActiveSplit: @escaping () -> Bool,
         onRetry: @escaping () -> Void, onEdit: @escaping () -> Void) {
        self.pane = pane
        super.init(frame: .zero)
        pane.terminal.rendererSettings = settings
        pane.terminal.findBarProvider = { [weak pane] in
            let bar = TerminalSearchHost(pane: pane, appearance: appearance)
            pane?.searchBar = bar
            return bar
        }
        let hosting = NSHostingView(rootView: PaneContent(pane: pane, appearance: appearance,
                                                          settings: settings, isLocal: isLocal,
                                                          name: name, isActiveSplit: isActiveSplit,
                                                          onRetry: onRetry, onEdit: onEdit))
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor
private extension Pane {
    /// `backgroundAlpha` is 0 when a background image sits under the
    /// terminal (its fill must be fully clear for the image to show), the
    /// opacity slider's fraction over the native material, or 1 normally.
    func applyAppearance(_ theme: ChromeTerminalTheme, settings: AppSettings, backgroundAlpha: CGFloat) {
        terminal.nativeBackgroundColor = theme.background.withAlphaComponent(backgroundAlpha)
        terminal.nativeForegroundColor = theme.foreground
        terminal.caretColor = theme.cursor
        terminal.installColors(theme.ansi.map { color in
            let rgb = color.usingColorSpace(.sRGB) ?? color
            return SwiftTerm.Color(red: UInt16(rgb.redComponent * 255) * 257,
                                   green: UInt16(rgb.greenComponent * 255) * 257,
                                   blue: UInt16(rgb.blueComponent * 255) * 257)
        })
        terminal.collapseBrightColorsToBase = false
        terminal.selectedTextBackgroundColor = theme.selection
        terminal.font = NSFont(name: settings.fontFamily ?? "Menlo", size: settings.fontSize)
            ?? NSFont.monospacedSystemFont(ofSize: settings.fontSize, weight: .regular)  // typography:exempt terminal font is a user setting
        terminal.lineSpacing = CGFloat(settings.lineHeight)
        terminal.changeScrollback(settings.scrollback)
        terminal.setCursorStyle(CursorStyle(settings.cursorStyle, blink: settings.cursorBlink))
    }
}

private extension CursorStyle {
    init(_ style: String, blink: Bool) {
        switch style {
        case "underline": self = blink ? .blinkUnderline : .steadyUnderline
        case "bar": self = blink ? .blinkBar : .steadyBar
        default: self = blink ? .blinkBlock : .steadyBlock
        }
    }
}

@MainActor
struct ExistingView: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

@MainActor
private struct TerminalViewport: NSViewRepresentable {
    let terminal: TerminalContextMenuView
    let showsTerminal: Bool
    let marginColor: NSColor?

    func makeNSView(context: Context) -> TerminalViewportView {
        TerminalViewportView(terminal: terminal)
    }

    func updateNSView(_ view: TerminalViewportView, context: Context) {
        view.marginColor = marginColor
        view.setTerminalVisible(showsTerminal)
    }
}

/// Inset the actual terminal so SwiftTerm sizes the PTY to the text area.
@MainActor
private final class TerminalViewportView: NSView {
    private let terminal: TerminalContextMenuView
    var marginColor: NSColor? {
        didSet { if oldValue != marginColor { needsDisplay = true } }
    }

    init(terminal: TerminalContextMenuView) {
        self.terminal = terminal
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    // Continue sizing the grid while disconnected. Detaching the view also
    // unregisters SwiftTerm's per-window movement monitor on macOS 26.
    func setTerminalVisible(_ visible: Bool) {
        if visible, terminal.superview !== self {
            addSubview(terminal)
            if let window = window as? WorkspaceWindow, let pane = terminal.pane,
               pane.connected, window.workspace?.activePane === pane, window.attachedSheet == nil {
                _ = window.makeFirstResponder(terminal)
            }
        } else if !visible, terminal.superview === self {
            terminal.removeFromSuperview()
        }
    }

    override func layout() {
        super.layout()
        let insetX = min(WorkspaceMetrics.contentInset, bounds.width / 4)
        let insetY = min(12, bounds.height / 4)
        let terminalFrame = bounds.insetBy(dx: insetX, dy: insetY)
        if terminal.frame != terminalFrame {
            terminal.frame = terminalFrame
            if marginColor != nil { needsDisplay = true }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let marginColor else { return }
        // Match the terminal tint over window material without painting it twice.
        let margin = NSBezierPath(rect: bounds)
        margin.appendRect(terminal.frame)
        margin.windingRule = .evenOdd
        marginColor.setFill()
        margin.fill()
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(terminal)
    }

    override func scrollWheel(with event: NSEvent) {
        terminal.scrollWheel(with: event)
    }

    // Finder drops in the margin follow the terminal's existing drop handling.
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { terminal.draggingEntered(sender) }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { terminal.draggingUpdated(sender) }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { terminal.draggingExited(sender) }
    override func draggingEnded(_ sender: (any NSDraggingInfo)?) { terminal.draggingEnded(sender) }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { terminal.prepareForDragOperation(sender) }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { terminal.performDragOperation(sender) }
}

@MainActor
private struct PaneContent: View {
    @Bindable var pane: Pane
    let appearance: ChromeAppearance
    let settings: AppSettings
    let isLocal: Bool
    let name: String
    let isActiveSplit: () -> Bool
    let onRetry: () -> Void
    let onEdit: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// Changes that require reapplying the terminal theme and font.
    /// Background opacity updates independently while previewing settings.
    private struct Snapshot: Equatable {
        let palette: ChromePalette
        let dark: Bool
        let reduceTransparency: Bool
        let increaseContrast: Bool
        let terminalThemeId: String
        let fontFamily: String?
        let fontSize: Double
        let lineHeight: Double
        let cursorStyle: String
        let cursorBlink: Bool
        let scrollback: Int
    }

    private var snapshot: Snapshot {
        Snapshot(palette: appearance.palette, dark: scheme == .dark,
                 reduceTransparency: reduceTransparency, increaseContrast: contrast == .increased,
                 terminalThemeId: appearance.terminalThemeId(settings), fontFamily: settings.fontFamily,
                 fontSize: settings.fontSize, lineHeight: settings.lineHeight,
                 cursorStyle: settings.cursorStyle, cursorBlink: settings.cursorBlink,
                 scrollback: settings.scrollback)
    }

    private var showsProgress: Bool { !pane.connected && (pane.busy || pane.fingerprint != nil) }

    /// A session that ended on its own keeps its terminal; only a connection
    /// that never came up shows the failure view.
    private var showsFailure: Bool {
        !pane.connected && !pane.busy && pane.fingerprint == nil
            && pane.connectStage != "connected" && pane.status != "New SSH connection"
    }

    private var attempt: ConnectionAttempt {
        if pane.fingerprint != nil {
            return ConnectionAttempt(currentStage: pane.connectStage, status: .awaitingHostKey)
        }
        if pane.busy {
            return ConnectionAttempt(currentStage: pane.connectStage, status: .connecting)
        }
        return ConnectionAttempt(currentStage: nil, failedStage: pane.connectStage,
                                 status: .failed, message: pane.status)
    }

    var body: some View {
        let colors = ChromeColors(palette: appearance.palette, dark: scheme == .dark,
                                  reduceTransparency: reduceTransparency,
                                  increaseContrast: contrast == .increased)
        let showsTerminal = pane.connected || isLocal
        let backgroundImage = settings.visibleBackgroundImage
        let opacity = colors.terminalOpacity(settings, appearance: appearance)
        let terminalAlpha = backgroundImage == nil ? opacity : 0
        let theme = colors.terminalTheme(override: appearance.terminalThemeId(settings))
        let backgroundColor = theme.background.withAlphaComponent(opacity)
        let usesTransparentFill = backgroundImage == nil && opacity < 1
        ZStack {
            // Keep the same terminal instance through layout, theme and status updates.
            TerminalViewport(terminal: pane.terminal, showsTerminal: showsTerminal,
                             marginColor: usesTransparentFill ? backgroundColor : nil)
                .allowsHitTesting(showsTerminal)
                .accessibilityHidden(!showsTerminal)
            if colors.graphiteDark && appearance.isKey && isActiveSplit() && !pane.isFileDragOver {
                Rectangle()
                    .strokeBorder(SwiftUI.Color(nsColor: colors.primary).opacity(colors.increaseContrast ? 1 : 0.6), lineWidth: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            if pane.isFileDragOver {
                // `ring-1 ring-inset ring-primary/40` while an OS file drag hovers.
                Rectangle()
                    .strokeBorder(SwiftUI.Color(nsColor: colors.primary).opacity(0.4), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            if !isLocal {
                if showsFailure {
                    ConnectionFailureView(attempt: attempt, colors: colors,
                                          onRetry: onRetry, onEdit: onEdit)
                } else if showsProgress {
                    progress(colors)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Without an image, transparency leaves the container clear so the
        // window material shows through the terminal's own thinned fill. With
        // one, the shared backdrop behind the container paints the theme fill
        // and the image, so the pane must stay clear for it to show.
        .background(usesTransparentFill || backgroundImage != nil
                    ? SwiftUI.Color.clear : SwiftUI.Color(nsColor: backgroundColor))
        .onChange(of: snapshot, initial: true) { _, _ in
            pane.applyAppearance(theme, settings: settings, backgroundAlpha: terminalAlpha)
        }
        .onChange(of: settings.terminalRenderer) { _, _ in
            pane.terminal.applyRenderer()
        }
        // Dragging the opacity slider must not reset the font, cursor or scrollback.
        .onChange(of: terminalAlpha) { _, alpha in
            pane.terminal.backgroundOpacity = alpha
        }
    }

    private func progress(_ colors: ChromeColors) -> some View {
        ZStack {
            SwiftUI.Color(nsColor: colors.background)
            VStack(alignment: .leading, spacing: 12) {
                Text("Connecting to \(name)")
                    .font(Typography.Token.bodyMedium.font)
                ConnectionProgressSegments(attempt: attempt, colors: colors)
            }
            .frame(maxWidth: 576, alignment: .leading)
            .padding(20)
            .background(SwiftUI.Color(nsColor: colors.background))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(SwiftUI.Color(nsColor: colors.border), lineWidth: 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
            .padding(24)
        }
    }
}
