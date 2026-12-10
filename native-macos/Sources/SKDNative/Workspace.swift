import AppKit
import Observation
import SwiftTerm
import SwiftUI

@MainActor @Observable
package final class Workspace {
    package let container = NSView()
    package let appearance = ChromeAppearance()
    package private(set) var active: Pane
    private(set) var panes: [Pane] = []
    @ObservationIgnored private var root: NSView
    @ObservationIgnored private var rootConstraints: [NSLayoutConstraint] = []

    package init() {
        let surface = PaneSurface(appearance: appearance)
        active = surface.pane
        root = surface
        attach(surface)
        replaceRoot(with: surface)
        panes = [surface.pane]
    }

    private func attach(_ surface: PaneSurface) {
        surface.pane.onConnect = { [weak self, weak surface] in
            Task { @MainActor in
                guard let self, let surface, self.active === surface.pane, surface.pane.connected else { return }
                self.focus(surface)
            }
        }
    }

    package func split(right: Bool) {
        addPane(right: right, inheritConnection: true)
    }

    func newConnection() {
        if active.connected {
            addPane(right: true, inheritConnection: false)
        } else {
            focus(active)
        }
    }

    func focus(_ pane: Pane) {
        if let surface = surfaces(in: root).first(where: { $0.pane === pane }) { focus(surface) }
    }

    private func addPane(right: Bool, inheritConnection: Bool) {
        container.layoutSubtreeIfNeeded()
        guard let current = surfaces(in: root).first(where: { $0.pane === active }) else { return }
        let next = PaneSurface(appearance: appearance)
        attach(next)
        if inheritConnection {
            next.pane.host = current.pane.host
            next.pane.port = current.pane.port
            next.pane.username = current.pane.username
        }
        let split = NSSplitView(frame: current.frame)
        split.isVertical = right
        split.dividerStyle = .thin
        replace(current, with: split)
        let bounds = split.bounds
        let length = right ? bounds.width : bounds.height
        let half = max(0, (length - split.dividerThickness) / 2)
        let firstEdge: CGRectEdge = right ? .minXEdge : (split.isFlipped ? .minYEdge : .maxYEdge)
        let (firstFrame, remainder) = bounds.divided(atDistance: half, from: firstEdge)
        let (_, secondFrame) = remainder.divided(atDistance: split.dividerThickness, from: firstEdge)
        current.translatesAutoresizingMaskIntoConstraints = true
        current.autoresizingMask = []
        next.autoresizingMask = []
        current.frame = firstFrame
        next.frame = secondFrame
        split.addArrangedSubview(current)
        split.addArrangedSubview(next)
        split.adjustSubviews()
        panes = surfaces(in: root).map(\.pane)
        focus(next)
    }

    package func closeActive() {
        guard let current = surfaces(in: root).first(where: { $0.pane === active }) else { return }
        current.pane.disconnect()
        guard let split = current.superview as? NSSplitView,
              let sibling = split.arrangedSubviews.first(where: { $0 !== current })
        else {
            let next = PaneSurface(appearance: appearance)
            attach(next)
            replaceRoot(with: next)
            panes = [next.pane]
            focus(next)
            return
        }
        split.removeArrangedSubview(sibling)
        sibling.removeFromSuperview()
        sibling.isHidden = false
        replace(split, with: sibling)
        panes = surfaces(in: root).map(\.pane)
        if let next = surfaces(in: sibling).first { focus(next) }
    }

    package func focus(index: Int) {
        let panes = surfaces(in: root)
        guard panes.indices.contains(index) else { return }
        focus(panes[index])
    }

    func closeAll() {
        for surface in surfaces(in: root) { surface.pane.disconnect() }
    }

    func activate(responder: NSResponder?) {
        guard let view = responder as? NSView else { return }
        var ancestor: NSView? = view
        while let next = ancestor {
            if let surface = next as? PaneSurface {
                active = surface.pane
                return
            }
            ancestor = next.superview
        }
    }

    private func focus(_ surface: PaneSurface) {
        active = surface.pane
        if surface.pane.connected {
            surface.window?.makeFirstResponder(surface.pane.terminal)
        } else {
            surface.window?.makeFirstResponder(surface)
            surface.pane.formFocusRequest += 1
        }
    }

    private func surfaces(in view: NSView) -> [PaneSurface] {
        if let surface = view as? PaneSurface { return [surface] }
        return (view as? NSSplitView)?.arrangedSubviews.flatMap { surfaces(in: $0) } ?? []
    }

    private func replace(_ view: NSView, with replacement: NSView) {
        if let parent = view.superview as? NSSplitView,
           let index = parent.arrangedSubviews.firstIndex(of: view) {
            let frame = view.frame
            parent.removeArrangedSubview(view)
            view.removeFromSuperview()
            replacement.translatesAutoresizingMaskIntoConstraints = true
            replacement.frame = frame
            parent.insertArrangedSubview(replacement, at: index)
            parent.adjustSubviews()
        } else {
            replaceRoot(with: replacement)
        }
    }

    private func replaceRoot(with view: NSView) {
        NSLayoutConstraint.deactivate(rootConstraints)
        root.removeFromSuperview()
        root = view
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        rootConstraints = [
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ]
        NSLayoutConstraint.activate(rootConstraints)
        container.layoutSubtreeIfNeeded()
    }
}

@MainActor
final class PaneSurface: NSView {
    let pane = Pane()
    override var acceptsFirstResponder: Bool { true }
    init(appearance: ChromeAppearance) {
        super.init(frame: .zero)
        let hosting = NSHostingView(rootView: PaneContent(pane: pane, appearance: appearance))
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor
private extension Pane {
    func applyAppearance(_ colors: ChromeColors) {
        let dark = colors.dark
        terminal.nativeBackgroundColor = colors.terminalBackground
        terminal.nativeForegroundColor = shade(dark ? 0xd4d4d4 : 0x1e1e1e)
        terminal.caretColor = shade(dark ? 0xaeafad : 0x333333)
        let palette = dark
            ? [0x000000, 0xcd3131, 0x0dbc79, 0xe5e510, 0x2472c8, 0xbc3fbc, 0x11a8cd, 0xe5e5e5,
               0x666666, 0xf14c4c, 0x23d18b, 0xf5f543, 0x3b8eea, 0xd670d6, 0x29b8db, 0xe5e5e5]
            : [0x000000, 0xcd3131, 0x00bc00, 0x949800, 0x0451a5, 0xbc05bc, 0x0598bc, 0x555555,
               0x666666, 0xcd3131, 0x14ce14, 0xb5ba00, 0x0451a5, 0xbc05bc, 0x0598bc, 0xa5a5a5]
        terminal.installColors(palette.map { hex in
            SwiftTerm.Color(red: UInt16((hex >> 16) & 255) * 257,
                            green: UInt16((hex >> 8) & 255) * 257,
                            blue: UInt16(hex & 255) * 257)
        })
        terminal.collapseBrightColorsToBase = false
        terminal.selectedTextBackgroundColor = dark
            ? NSColor.white.withAlphaComponent(0.30) : shade(0x005ac8).withAlphaComponent(0.30)
    }
}

@MainActor
struct ExistingView: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

@MainActor
private struct PaneContent: View {
    @Bindable var pane: Pane
    let appearance: ChromeAppearance
    @Environment(\.colorScheme) private var scheme
    @FocusState private var hostFocused: Bool

    var body: some View {
        let colors = ChromeColors(palette: appearance.palette, dark: scheme == .dark)
        ZStack {
            // Keep the same terminal instance through layout, theme and status updates.
            ExistingView(view: pane.terminal)
                .opacity(pane.connected ? 1 : 0)
                .allowsHitTesting(pane.connected)
                .accessibilityHidden(!pane.connected)
            if !pane.connected {
                Form {
                    Text("SSH").font(.headline)
                    Group {
                        TextField("Host", text: $pane.host)
                            .focused($hostFocused)
                            .accessibilityIdentifier("ssh-host")
                        TextField("Port", text: $pane.port)
                        TextField("Username", text: $pane.username)
                        SecureField("Password", text: $pane.password)
                    }
                    .disabled(pane.busy || pane.fingerprint != nil)
                    Text(pane.status).font(.callout).foregroundStyle(.secondary)
                    if let fingerprint = pane.fingerprint {
                        Text(fingerprint).font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        HStack {
                            Button("Cancel") { pane.disconnect() }
                            Button("Trust and Connect") { pane.start(trusting: true) }
                        }
                    } else if pane.busy {
                        Button("Cancel") { pane.disconnect() }
                    } else {
                        Button("Connect") { pane.start() }
                    }
                }
                .onSubmit {
                    if pane.fingerprint == nil { pane.start() }
                }
                .onChange(of: pane.formFocusRequest) { _, _ in
                    hostFocused = true
                }
                .frame(maxWidth: 330)
                .padding(24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SwiftUI.Color(nsColor: colors.terminalBackground))
        .onChange(of: colors, initial: true) { _, colors in pane.applyAppearance(colors) }
    }
}

nonisolated func shade(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}
