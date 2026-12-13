import AppKit
import SKDCodeEditor
import SwiftUI

@MainActor
final class RemoteEditorWindows {
    struct Key: Hashable {
        let owner: ObjectIdentifier
        let path: String
        let mode: RemoteFileViewMode
    }

    private var windows: [Key: RemoteEditorWindow] = [:]

    var isSaving: Bool { windows.values.contains { $0.model.isSaving } }
    var hasUnsavedChanges: Bool { windows.values.contains { $0.model.isDirty } }

    func show(key: Key, model: @autoclosure () -> RemoteFileEditorModel, settings: AppSettings) {
        if let existing = windows[key] {
            if !WindowPresentation.suppressesOrdering { existing.makeKeyAndOrderFront(nil) }
            return
        }
        let window = RemoteEditorWindow(model: model(), settings: settings)
        window.onClose = { [weak self] in self?.windows.removeValue(forKey: key) }
        windows[key] = window
        window.center()
        if !WindowPresentation.suppressesOrdering { window.makeKeyAndOrderFront(nil) }
    }

    func closeAll() {
        for window in Array(windows.values) { window.close() }
    }
}

@MainActor
package final class RemoteEditorWindow: NSWindow, NSWindowDelegate {
    package let model: RemoteFileEditorModel
    var onClose: (() -> Void)?
    private var confirming = false

    package init(model: RemoteFileEditorModel, settings: AppSettings) {
        self.model = model
        super.init(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        title = model.entry.name
        subtitle = model.connectionName
        contentMinSize = NSSize(width: 640, height: 420)
        delegate = self
        contentView = NSHostingView(rootView: RemoteFileEditor(model: model, settings: settings,
            onReload: { [weak self] in self?.reload() },
            onDirtyChange: { [weak self] dirty in self?.isDocumentEdited = dirty }))
    }

    func save() { Task { await model.save() } }

    package func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !model.isSaving, !confirming else { return false }
        guard model.isDirty else { return true }

        confirming = true
        let alert = NSAlert()
        alert.messageText = "Save changes to \(model.entry.name)?"
        alert.informativeText = "Closing this window will discard any changes that have not been saved."
        if model.canSave { alert.addButton(withTitle: "Save") }
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Discard Changes")
        let canSave = model.canSave
        alert.beginSheetModal(for: self) { [weak self] choice in
            guard let self else { return }
            self.confirming = false
            if canSave, choice == .alertFirstButtonReturn {
                Task {
                    await self.model.save()
                    if !self.model.isDirty { self.close() }
                }
            } else if choice == (canSave ? .alertThirdButtonReturn : .alertSecondButtonReturn) {
                self.close()
            }
        }
        return false
    }

    package func windowWillClose(_ notification: Notification) {
        model.close()
        onClose?()
    }

    func reload() {
        guard model.isDirty else {
            Task { await model.load() }
            return
        }
        guard !confirming else { return }
        confirming = true
        let alert = NSAlert()
        alert.messageText = "Discard edits and reload?"
        alert.informativeText = "Reloading replaces the draft with the file currently on the server."
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Reload")
        alert.beginSheetModal(for: self) { [weak self] choice in
            guard let self else { return }
            self.confirming = false
            if choice == .alertSecondButtonReturn { Task { await self.model.load(discardChanges: true) } }
        }
    }
}

private extension NativeTextMateCapture {
    var tokenKind: TextMateTokenKind {
        switch self {
        case .include: .include
        case .keyword: .keyword
        case .boolean: .boolean
        case .repeat: .repeat
        case .conditional: .conditional
        case .tag: .tag
        case .comment: .comment
        case .variable: .variable
        case .property: .property
        case .function: .function
        case .number: .number
        case .string: .string
        case .type: .type
        case .parameter: .parameter
        case .typeAlternate: .typeAlternate
        case .variableBuiltin: .variableBuiltin
        case .keywordReturn: .keywordReturn
        case .keywordFunction: .keywordFunction
        }
    }
}

package final class RemoteTextMateSession: TextMateDocumentSession, @unchecked Sendable {
    private let document: NativeTextMateDocument

    package init(filename: String, text: String = "") {
        self.document = NativeTextMateDocument(filename: filename, text: text)
    }

    package var syntaxName: String { document.syntaxName() }

    package func setText(_ text: String) {
        document.setText(text: text)
    }

    package func applyEdit(location: Int, oldLength: Int, newText: String) -> NSRange {
        let range = document.applyEdit(
            location: UInt64(max(0, location)),
            oldLength: UInt64(max(0, oldLength)),
            newText: newText
        )
        return NSRange(location: Int(range.location), length: Int(range.length))
    }

    package func queryHighlights(location: Int, length: Int) -> [TextMateHighlightToken] {
        document.queryHighlights(
            location: UInt64(max(0, location)),
            length: UInt64(max(0, length))
        ).map {
            TextMateHighlightToken(
                location: Int($0.location),
                length: Int($0.length),
                kind: $0.capture.tokenKind
            )
        }
    }
}

@MainActor
private struct RemoteFileEditor: View {
    @Bindable var model: RemoteFileEditorModel
    let settings: AppSettings
    let onReload: () -> Void
    let onDirtyChange: (Bool) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(model.entry.path)
                    .font(Typography.Token.secondaryMono.font)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.entry.path)
                Spacer(minLength: 8)
                if model.isDirty {
                    Text("Modified").foregroundStyle(.orange)
                } else if model.mode == .preview, model.kind == .text {
                    Text("Read Only").foregroundStyle(.secondary)
                }
                if model.kind != .binary {
                    Button(action: onReload) { Label("Reload", systemImage: "arrow.clockwise") }
                        .disabled(!model.isConnected || model.isLoading || model.isSaving)
                }
                if model.kind == .text && model.mode == .edit {
                    Button {
                        Task { await model.save() }
                    } label: { Label("Save", systemImage: "square.and.arrow.down") }
                        .disabled(!model.canSave)
                }
            }
            .font(.callout)
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(.bar)
            Divider()

            if !model.isConnected {
                status("The SSH connection is unavailable.", symbol: "network.slash", isError: true)
            }
            if let error = model.error {
                status(error, symbol: "exclamationmark.circle", isError: true)
            } else if model.isSaving {
                status("Saving…", symbol: "arrow.up.circle")
            } else if let message = model.message {
                status(message, symbol: "checkmark.circle")
            }
            content
        }
        .environment(\.colorScheme, settings.editorOptions.theme == .oneDark ? .dark : .light)
        .task(id: model.sessionIdentity) { await model.connectionChanged() }
        .onChange(of: model.isDirty, initial: true) { _, dirty in onDirtyChange(dirty) }
    }

    @ViewBuilder
    private var content: some View {
        if model.kind == .text && model.hasText {
            let filename = model.entry.name
            CodeEditor(text: $model.text, filename: filename, options: settings.editorOptions,
                       editable: model.mode == .edit && !model.isLoading, findVisible: $model.findVisible,
                       makeTextMateSession: { RemoteTextMateSession(filename: filename) })
                .id(model.loadRevision)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.isLoading {
            ProgressView("Loading \(model.entry.name)…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.kind != .text || model.error != nil {
            VStack(spacing: 16) {
                if model.kind == .image, let image = model.image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .accessibilityLabel(model.entry.name)
                } else {
                    Image(systemName: model.kind == .image ? "photo" : "doc")
                        .font(Typography.Token.glyphHero.font)
                        .foregroundStyle(.secondary)
                    if model.kind == .binary { Text("Open this file with its default app.") }
                }
                Button {
                    Task {
                        if let url = await model.downloadForLocalOpening(), !model.isClosed,
                           !NSWorkspace.shared.open(url) { model.reportOpenFailure() }
                    }
                } label: {
                    Label(model.isDownloading ? "Downloading…" : "Download and Open",
                          systemImage: "arrow.down.app")
                }
                .disabled(!model.isConnected || model.isDownloading)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func status(_ text: String, symbol: String, isError: Bool = false) -> some View {
        Label(text, systemImage: symbol)
            .foregroundStyle(isError ? Color(nsColor: .labelColor) : .secondary)
            .font(.callout)
            .textSelection(.enabled)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isError ? Color.orange.opacity(0.16) : .clear)
    }
}
