import AppKit
import SwiftUI
import SwiftTerm

@MainActor @Observable
private final class SearchDraft {
    var query = ""
    var caseSensitive = false
    var useRegex = false
    @ObservationIgnored weak var field: NSTextField?
}

/// SwiftTerm lays out this view and excludes its frame from its own cursor rects.
@MainActor
final class TerminalSearchHost: NSView, TerminalFindBar {
    weak var findBarDelegate: TerminalFindBarDelegate?
    private let draft = SearchDraft()
    private weak var pane: Pane?

    init(pane: Pane?, appearance: ChromeAppearance) {
        self.pane = pane
        super.init(frame: .zero)
        let host = NSHostingView(rootView: TerminalSearchBar(model: draft, appearance: appearance,
            onFind: { [weak pane] query, sensitive, regex, forward in
                if forward { pane?.findNext(query: query, caseSensitive: sensitive, regex: regex) }
                else { pane?.findPrevious(query: query, caseSensitive: sensitive, regex: regex) }
            }, onClose: { [weak self] in self?.close() }))
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.topAnchor.constraint(equalTo: topAnchor),
            host.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    var searchText: String {
        get { draft.query }
        set {
            // SwiftTerm immediately searches the selection or shared find pasteboard
            // on show. skd starts with an empty field and searches on submit.
            if pane?.openingSearch != true { draft.query = newValue }
        }
    }

    var options: SearchOptions { SearchOptions(caseSensitive: draft.caseSensitive, regex: draft.useRegex) }

    func focusSearchField() {
        layoutSubtreeIfNeeded()
        if let field = draft.field, field.window != nil {
            field.selectText(nil)
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self, !isHiddenOrHasHiddenAncestor else { return }
                draft.field?.selectText(nil)
            }
        }
    }

    func close() {
        draft.query = ""
        draft.caseSensitive = false
        draft.useRegex = false
        pane?.clearSearch()
        findBarDelegate?.findBarClose(self)
    }
}

private struct TerminalSearchBar: View {
    @Bindable var model: SearchDraft
    let appearance: ChromeAppearance
    let onFind: (String, Bool, Bool, Bool) -> Void
    let onClose: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var colors: ChromeColors {
        ChromeColors(palette: appearance.palette, dark: scheme == .dark,
                     reduceTransparency: reduceTransparency, increaseContrast: contrast == .increased)
    }

    var body: some View {
        HStack(spacing: 8) {
            field
            HStack(spacing: 4) {
                toggle("Match Case", glyph: "Aa", isOn: $model.caseSensitive)
                toggle("Use Regular Expression", glyph: ".*", isOn: $model.useRegex)
            }
            HStack(spacing: 4) {
                iconButton("Previous Match (Shift+F3)", .arrowUp) { self.find(forward: false) }
                iconButton("Next Match (F3)", .arrowDown) { self.find(forward: true) }
            }
            .padding(.leading, 8)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(SwiftUI.Color(nsColor: colors.border))
                    .frame(width: 1)
            }
            iconButton("Close (Esc)", .close) { onClose() }
        }
        .padding(8)
        .background(SwiftUI.Color(nsColor: colors.workspaceBackground).opacity(0.95),
                    in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6)
            .strokeBorder(SwiftUI.Color(nsColor: colors.border), lineWidth: 1))
        .shadow(color: .black.opacity(0.3), radius: 10, x: 0, y: 4)
        .foregroundStyle(colors.foreground)
    }

    private var field: some View {
        SearchField(model: model, text: $model.query, placeholder: "Find in terminal...",
                    onSubmit: { backward in self.find(forward: !backward) },
                    onEscape: { onClose() })
            .padding(.horizontal, 10)
            .frame(width: 256, height: 32)
            .background(SwiftUI.Color(nsColor: colors.card), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6)
                .strokeBorder(SwiftUI.Color(nsColor: colors.border), lineWidth: 0.5))
    }

    private func find(forward: Bool) {
        guard !model.query.isEmpty else { return }
        onFind(model.query, model.caseSensitive, model.useRegex, forward)
    }

    private func toggle(_ help: String, glyph: String, isOn: Binding<Bool>) -> some View {
        Button { isOn.wrappedValue.toggle() } label: {
            Text(glyph).font(Typography.Token.bodyMedium.font)
        }
        .buttonStyle(SearchBarButtonStyle(colors: colors, filled: isOn.wrappedValue))
        .help(help)
        .accessibilityLabel(help)
    }

    private func iconButton(_ help: String, _ icon: ChromeIcon, action: @escaping () -> Void) -> some View {
        Button(action: action) { icon.view(size: 16) }
            .buttonStyle(SearchBarButtonStyle(colors: colors, filled: false))
            .help(help)
            .accessibilityLabel(help)
    }
}

/// `h-8 w-8`, `rounded-md`, and the `default` variant's fill while a toggle is on.
@MainActor
private struct SearchBarButtonStyle: ButtonStyle {
    let colors: ChromeColors
    let filled: Bool

    func makeBody(configuration: Configuration) -> some View {
        SearchBarButtonBody(label: configuration.label, colors: colors,
                            filled: filled, pressed: configuration.isPressed)
    }
}

@MainActor
private struct SearchBarButtonBody<Label: View>: View {
    let label: Label
    let colors: ChromeColors
    let filled: Bool
    let pressed: Bool
    @State private var hovering = false

    var body: some View {
        label
            .frame(width: 32, height: 32)
            .foregroundStyle(filled ? SwiftUI.Color.white : hovering || pressed ? colors.foreground : colors.muted)
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(filled ? SwiftUI.Color(nsColor: colors.primary)
                                 : colors.foreground.opacity(pressed ? 0.14 : hovering ? 0.08 : 0))
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

/// The `Input` of the web bar. A real `NSTextField` keeps Enter, ⇧Enter, Escape
/// and F3 readable while the field editor owns the keystrokes, which the
/// SwiftUI `TextField` hands to the text input system.
@MainActor
private struct SearchField: NSViewRepresentable {
    let model: SearchDraft
    @Binding var text: String
    let placeholder: String
    let onSubmit: (_ backward: Bool) -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.placeholderString = placeholder
        field.stringValue = text
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Typography.Token.body.nsFont
        field.textColor = .labelColor
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        context.coordinator.attach(field, onSubmit: onSubmit, onEscape: onEscape)
        model.field = field
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.onSubmit = onSubmit
        context.coordinator.onEscape = onEscape
        if field.stringValue != text { field.stringValue = text }
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var onSubmit: (Bool) -> Void = { _ in }
        var onEscape: () -> Void = {}
        private weak var field: NSTextField?
        private var monitor: Any?

        init(text: Binding<String>) {
            self.text = text
            super.init()
        }

        func attach(_ field: NSTextField, onSubmit: @escaping (Bool) -> Void, onEscape: @escaping () -> Void) {
            self.field = field
            self.onSubmit = onSubmit
            self.onEscape = onEscape
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let field = self.field,
                      let window = field.window, window.isKeyWindow, event.window === window,
                      let editor = field.currentEditor(), editor === window.firstResponder else { return event }
                switch event.keyCode {
                case 36, 76, 99:   // return, keypad return, F3
                    self.onSubmit(event.modifierFlags.contains(.shift))
                    return nil
                case 53:           // escape
                    self.onEscape()
                    return nil
                default:
                    return event
                }
            }
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            field = nil
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            text.wrappedValue = field.stringValue
        }

        /// `onFocus={(e) => e.target.select()}`.
        func controlTextDidBeginEditing(_ notification: Notification) {
            (notification.object as? NSTextField)?.currentEditor()?.selectAll(nil)
        }
    }
}
