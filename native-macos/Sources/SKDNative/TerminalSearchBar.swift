import AppKit
import SwiftUI

/// The overlay of `terminal-search-bar.tsx`: pinned 8pt from the top and the
/// trailing edge, no search as you type, Enter and the chevrons run a find,
/// Escape and the close button close the bar and drop the query.
@MainActor
package struct TerminalSearchBar: View {
    @Binding private var isVisible: Bool
    private let colors: ChromeColors
    private let onFind: (String, Bool, Bool, Bool) -> Void
    private let onClose: () -> Void

    @State private var query = ""
    @State private var caseSensitive = false
    @State private var useRegex = false

    package init(isVisible: Binding<Bool>,
                 colors: ChromeColors,
                 onFind: @escaping (_ query: String, _ caseSensitive: Bool, _ regex: Bool, _ forward: Bool) -> Void,
                 onClose: @escaping () -> Void) {
        _isVisible = isVisible
        self.colors = colors
        self.onFind = onFind
        self.onClose = onClose
    }

    package var body: some View {
        Group {
            if isVisible {
                HStack(spacing: 8) {
                    field
                    HStack(spacing: 4) {
                        toggle("Match Case", glyph: "Aa", isOn: $caseSensitive)
                        toggle("Use Regular Expression", glyph: ".*", isOn: $useRegex)
                    }
                    HStack(spacing: 4) {
                        iconButton("Previous Match (Shift+F3)", .arrowUp) { self.find(forward: false) }
                        iconButton("Next Match (F3)", .arrowDown) { self.find(forward: true) }
                    }
                    .padding(.leading, 8)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(Color(nsColor: colors.border))
                            .frame(width: 1)
                    }
                    iconButton("Close (Esc)", .close) { self.close() }
                }
                .padding(8)
                .background(Color(nsColor: colors.workspaceBackground).opacity(0.95),
                            in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color(nsColor: colors.border), lineWidth: 1))
                .shadow(color: .black.opacity(0.3), radius: 10, x: 0, y: 4)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.top, 8)
                .padding(.trailing, 8)
            }
        }
        .onChange(of: isVisible) { _, visible in
            if !visible { self.query = "" }
        }
    }

    private var field: some View {
        SearchField(text: $query, placeholder: "Find in terminal...",
                    onSubmit: { backward in self.find(forward: !backward) },
                    onEscape: { self.close() })
            .padding(.horizontal, 10)
            .frame(width: 256, height: 32)
            .background(Color(nsColor: colors.card), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Color(nsColor: colors.border), lineWidth: 0.5))
    }

    /// `if (!query) return;` in the web bar.
    private func find(forward: Bool) {
        guard !query.isEmpty else { return }
        onFind(query, caseSensitive, useRegex, forward)
    }

    private func close() {
        query = ""
        isVisible = false
        onClose()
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
            .foregroundStyle(filled ? Color.white : hovering || pressed ? colors.foreground : colors.muted)
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(filled ? Color(nsColor: colors.primary)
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
        // The web bar focuses and selects on the next frame, and again after
        // 100 ms, which is what makes the context menu path work too.
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            field.currentEditor()?.selectAll(nil)
        }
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
                      field.currentEditor() === field.window?.firstResponder else { return event }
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
