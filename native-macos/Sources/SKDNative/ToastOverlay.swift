import AppKit
import SwiftUI

@MainActor
private struct ToastCard: View {
    let toast: Toast
    let colors: ChromeColors
    let dismiss: () -> Void
    let pause: (Bool) -> Void

    private var tint: Color {
        switch toast.kind {
        case .success: colors.unexposedPaletteToken("success")
        case .error: Color(nsColor: colors.destructive)
        case .warning: colors.unexposedPaletteToken("warning")
        case .info: Color(nsColor: colors.primary)
        case .loading: colors.muted
        }
    }

    private var icon: ChromeIcon {
        switch toast.kind {
        case .success: .check
        case .error, .warning: .alert
        case .info: .info
        case .loading: .loader
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if toast.kind == .loading {
                    ConnectionProgressSpinner(tint: colors.muted)
                } else {
                    icon.view(size: 16).foregroundStyle(tint)
                }
            }
            .frame(width: 16, height: 16)
            .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                Text(toast.title)
                    .font(Typography.Token.bodyMedium.font)
                    .lineLimit(2)
                if let description = toast.description, !description.isEmpty {
                    Text(description)
                        .font(Typography.Token.dense.font)
                        .foregroundStyle(colors.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(12)
                        .textSelection(.enabled)
                }
                if toast.action != nil || toast.cancel != nil { buttons }
            }

            Spacer(minLength: 0)

            if toast.dismissible {
                Button { dismiss() } label: { ChromeIcon.close.view(size: 12) }
                    .buttonStyle(.plain)
                    .foregroundStyle(colors.muted)
                    .accessibilityLabel("Dismiss")
            }
        }
        .padding(12)
        // Limit tap-to-dismiss to the background so the text and buttons stay interactive.
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(colors.unexposedPaletteToken("popover"))
                .onTapGesture { if toast.dismissible { dismiss() } }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(tint.opacity(0.3), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .onHover { pause($0) }
    }

    @ViewBuilder
    private var buttons: some View {
        HStack(spacing: 8) {
            if let action = toast.action {
                Button(action.label) {
                    action.action()
                    dismiss()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            if let cancel = toast.cancel {
                Button(cancel.label) {
                    cancel.action()
                    dismiss()
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }
        }
        .padding(.top, 4)
    }
}

/// One panel per card keeps the gaps in the stack available to the workspace.
@MainActor
final class ToastPanelController: NSObject {
    private weak var parent: NSWindow?
    private let center: ToastCenter
    private let appearance: ChromeAppearance
    private let inSettings: Bool
    private var panels: [String: NSPanel] = [:]
    private var cards: [Toast] = []

    init(window: NSWindow, workspace: Workspace, inSettings: Bool = false) {
        parent = window
        center = workspace.toasts
        appearance = workspace.appearance
        self.inSettings = inSettings
        super.init()
        let notifications = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification,
                     NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            notifications.addObserver(self, selector: #selector(layout), name: name, object: window)
        }
        notifications.addObserver(self, selector: #selector(close), name: NSWindow.willCloseNotification, object: window)
        observe()
    }

    @objc func close() {
        NotificationCenter.default.removeObserver(self)
        for panel in panels.values { remove(panel) }
        panels.removeAll()
        parent = nil
    }

    private func remove(_ panel: NSPanel) {
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        panel.close()
    }

    private func observe() {
        guard let parent else { return }
        let (enabled, items, theme) = withObservationTracking {
            (center.isEnabled, center.items.filter { $0.inSettings == inSettings }, appearance.theme)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        if !enabled && !center.items.isEmpty { center.dismissAll() }
        cards = enabled ? items : []
        for id in panels.keys where !cards.contains(where: { $0.id == id }) {
            if let panel = panels.removeValue(forKey: id) { remove(panel) }
        }
        for toast in cards {
            let panel = panels[toast.id] ?? makePanel()
            panel.appearance = theme.appearance
            let content = ToastContent(toast: toast, center: center, appearance: appearance)
            if let host = panel.contentView as? NSHostingView<ToastContent> {
                if host.rootView.toast != toast { host.rootView = content }
            } else {
                panel.contentView = NSHostingView(rootView: content)
            }
            panels[toast.id] = panel
        }
        layout()
        for panel in panels.values where panel.parent == nil {
            parent.addChildWindow(panel, ordered: .above)
            // A child panel ordered front also brings its parent window on
            // screen, so checks (which build invisible windows) skip this.
            if !WindowPresentation.suppressesOrdering { panel.orderFront(nil) }
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isExcludedFromWindowsMenu = true
        panel.collectionBehavior = [.fullScreenAuxiliary]
        return panel
    }

    @objc private func layout() {
        guard let parent else { return }
        let frame = parent.convertToScreen(parent.contentLayoutRect)
        var top = inSettings ? frame.maxY - 8 : parent.frame.maxY - WorkspaceMetrics.toolbarHeight - 8
        for toast in cards {
            guard let panel = panels[toast.id], let host = panel.contentView else { continue }
            let height = ceil(host.fittingSize.height)
            let target = NSRect(x: frame.maxX - 372, y: top - height, width: 360, height: height)
            top = target.minY - 8
            guard target != panel.frame else { continue }
            let motion = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && !parent.inLiveResize
            if motion && panel.parent == nil {
                panel.setFrame(target.offsetBy(dx: 0, dy: 12), display: false)
                panel.alphaValue = 0
            }
            if motion {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.22
                    panel.animator().alphaValue = 1
                    panel.animator().setFrame(target, display: true)
                }
            } else {
                panel.alphaValue = 1
                panel.setFrame(target, display: true)
            }
        }
    }
}

private struct ToastContent: View {
    let toast: Toast
    let center: ToastCenter
    let appearance: ChromeAppearance
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let colors = ChromeColors(palette: appearance.palette, dark: scheme == .dark,
                                  reduceTransparency: reduceTransparency, increaseContrast: contrast == .increased)
        ToastCard(toast: toast, colors: colors,
                  dismiss: { center.dismiss(id: toast.id) },
                  pause: { center.setPaused($0, id: toast.id) })
            .foregroundStyle(colors.foreground)
            .frame(width: 360)
            .fixedSize(horizontal: false, vertical: true)
    }
}
