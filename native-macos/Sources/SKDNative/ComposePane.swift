import AppKit
import SwiftUI

/// One draft per connection for the life of the workspace.
@MainActor
package final class ComposeDraftStore {
    private var drafts: [String: String] = [:]

    package func load(_ connectionId: String) -> String { drafts[connectionId] ?? "" }

    package func save(_ connectionId: String, _ text: String) {
        if text.isEmpty { drafts[connectionId] = nil } else { drafts[connectionId] = text }
    }

    package func clear(_ connectionId: String) { drafts[connectionId] = nil }
}

/// Raw PTY input with each line break submitted as Enter (\r).
package enum ComposePayload {
    package static func prepare(_ text: String) -> String {
        var payload = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r")
        if !payload.isEmpty, !payload.hasSuffix("\r") { payload += "\r" }
        return payload
    }
}

@MainActor
struct ComposePane: View {
    let connectionId: String
    let isConnected: Bool
    let focusOnOpen: Bool
    var focusRequest = 0
    let drafts: ComposeDraftStore
    let settings: AppSettings
    let colors: ChromeColors
    let sendToTerminal: (String) -> Bool

    @State private var draft: String
    @State private var sendError: String?

    init(connectionId: String, isConnected: Bool, focusOnOpen: Bool, focusRequest: Int = 0,
         drafts: ComposeDraftStore, settings: AppSettings, colors: ChromeColors,
         sendToTerminal: @escaping (String) -> Bool) {
        self.connectionId = connectionId
        self.isConnected = isConnected
        self.focusOnOpen = focusOnOpen
        self.focusRequest = focusRequest
        self.drafts = drafts
        self.settings = settings
        self.colors = colors
        self.sendToTerminal = sendToTerminal
        _draft = State(initialValue: drafts.load(connectionId))
    }

    var body: some View {
        VStack(spacing: 0) {
            if let sendError { errorRow(sendError) }
            editor
            actions
        }
        .onChange(of: draft) { _, text in drafts.save(connectionId, text) }
    }

    private var editor: some View {
        ComposeTextEditor(text: $draft, isEditable: isConnected, focusOnOpen: focusOnOpen,
                          focusRequest: focusRequest, onSend: { handleSend() })
            .overlay(alignment: .topLeading) {
                if draft.isEmpty {
                    Text(isConnected ? "Type commands or scripts here…" : "Terminal not connected")
                        .font(Typography.Token.bodyMono.font)
                        .foregroundStyle(colors.muted)
                        .padding(12)
                        .allowsHitTesting(false)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Text("Ctrl+Enter to send · Enter for new line")
                .font(Typography.Token.secondary.font)
                .foregroundStyle(colors.muted)
            Spacer(minLength: 0)
            Toggle("", isOn: clearAfterSend)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .accessibilityLabel("Clear after send")
            button("Clear", .eraser, primary: false, disabled: draft.isEmpty) { handleClear() }
            button("Send", .send, primary: true, disabled: !canSend) { handleSend() }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func errorRow(_ text: String) -> some View {
        Text(text)
            .font(Typography.Token.secondary.font)
            .foregroundStyle(SwiftUI.Color(nsColor: colors.destructive))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .overlay(alignment: .bottom) { Rectangle().fill(colors.hairline).frame(height: 1) }
    }

    private func button(_ title: String, _ icon: ChromeIcon, primary: Bool,
                        disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                icon.view(size: 14)
                Text(title)
            }
            .font(Typography.Token.bodyMedium.font)
            .foregroundStyle(primary ? SwiftUI.Color.white : colors.foreground)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(primary ? SwiftUI.Color(nsColor: colors.primary) : SwiftUI.Color.clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
    }

    private var canSend: Bool {
        isConnected && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var clearAfterSend: Binding<Bool> {
        Binding(get: { settings.composeClearAfterSend },
                set: { value in
                    settings.composeClearAfterSend = value
                    settings.save()
                })
    }

    private func handleSend() {
        guard isConnected else {
            let text = "Terminal is not connected"
            sendError = text
            ToastCenter.shared.error(text)
            return
        }
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard sendToTerminal(draft) else {
            let text = "Failed to send commands to terminal"
            sendError = text
            ToastCenter.shared.error(text)
            return
        }
        sendError = nil
        if settings.composeClearAfterSend {
            draft = ""
            drafts.clear(connectionId)
        }
    }

    private func handleClear() {
        draft = ""
        drafts.clear(connectionId)
    }
}

/// The web `Textarea`: a real `NSTextView` keeps ⌃⏎ and ⌘⏎ readable while the
/// field editor owns the keystrokes, which SwiftUI's `TextEditor` hands to the
/// text input system.
@MainActor
private struct ComposeTextEditor: NSViewRepresentable {
    @Binding var text: String
    let isEditable: Bool
    let focusOnOpen: Bool
    let focusRequest: Int
    let onSend: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, onSend: onSend, lastFocusRequest: focusRequest) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let view = ComposeTextView(frame: .zero)
        view.delegate = context.coordinator
        view.onSend = { context.coordinator.onSend() }
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainerInset = NSSize(width: 12, height: 12)
        view.font = Typography.Token.bodyMono.nsFont
        view.textColor = .labelColor
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isGrammarCheckingEnabled = false
        view.string = text
        view.isEditable = isEditable
        view.isSelectable = isEditable
        view.focusOnAttach = focusOnOpen && isEditable
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.text = $text
        context.coordinator.onSend = onSend
        guard let view = scroll.documentView as? ComposeTextView else { return }
        if view.string != text { view.string = text }
        view.isEditable = isEditable
        view.isSelectable = isEditable
        if context.coordinator.lastFocusRequest != focusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            if isEditable {
                if let window = view.window {
                    window.makeFirstResponder(view)
                } else {
                    view.focusOnAttach = true
                }
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var onSend: () -> Void
        var lastFocusRequest: Int

        init(text: Binding<String>, onSend: @escaping () -> Void, lastFocusRequest: Int) {
            self.text = text
            self.onSend = onSend
            self.lastFocusRequest = lastFocusRequest
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.string
        }
    }
}

@MainActor
private final class ComposeTextView: NSTextView {
    var onSend: () -> Void = {}
    var focusOnAttach = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard focusOnAttach, let window else { return }
        focusOnAttach = false
        window.makeFirstResponder(self)
    }

    /// `isComposing` in the web textarea: an IME composition keeps its keystroke.
    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn, !hasMarkedText(),
           event.modifierFlags.contains(.control) || event.modifierFlags.contains(.command) {
            onSend()
            return
        }
        super.keyDown(with: event)
    }
}
