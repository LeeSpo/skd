import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

struct FilePanelDrag: Codable, Transferable {
    let tab: String
    let fromLocal: Bool
    let paths: [String]

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "com.spo.skd.file-panel-selection"))
    }
}

@MainActor
struct FilePanelActions {
    let handle: FilePanelHandle
    let active: Bool
    let inlineTools: Bool
    let transferLabel: String
    let openLocalFiles: Bool
    let onFocus: () -> Void
    let switchPanel: (() -> Void)?
    let onTransfer: (([RemoteEntry]) async -> Void)?
    let onUpload: (([URL], NativeTransferSource) async -> Void)?
    let dragPayload: (RemoteEntry) -> FilePanelDrag
}

@MainActor
struct FilePanel: View {
    let title: String
    let colors: ChromeColors
    let actions: FilePanelActions
    let drop: (FilePanelDrag) -> Bool
    let onOpenRemoteFile: ((RemoteEntry, SftpSession, RemoteFileViewMode) -> Void)?

    var body: some View {
        FileBrowserPanel(model: actions.handle.browser, colors: colors, title: title, filePanel: actions,
                         onOpenRemoteFile: onOpenRemoteFile)
            .simultaneousGesture(TapGesture().onEnded { actions.onFocus() })
            .dropDestination(for: FilePanelDrag.self) { payloads, _ in
                payloads.first.map(drop) ?? false
            }
    }
}

@MainActor
struct DualPanePage: View {
    @Bindable var model: DualPaneModel
    let appearance: ChromeAppearance
    let transferQueue: TransferQueueModel
    let transferSession: (String) -> NativeSshSession?
    let reconnect: () -> Void
    let editConnection: (() -> Void)?
    let onOpenRemoteFile: (RemoteEntry, SftpSession, RemoteFileViewMode) -> Void

    // Wrap the two toolbars together so the rows stay level across the divider.
    @State private var wideLocal = false
    @State private var wideRemote = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let colors = ChromeColors(palette: appearance.palette, dark: scheme == .dark,
                                  reduceTransparency: reduceTransparency, increaseContrast: contrast == .increased)
        GeometryReader { geometry in
            VStack(spacing: 0) {
                toolbar(colors)
                HSplitView {
                    panel(.local, colors: colors)
                        .frame(minWidth: 300, idealWidth: geometry.size.width / 2, maxWidth: .infinity)
                        .onGeometryChange(for: Bool.self) { $0.size.width >= 460 } action: { wideLocal = $0 }
                    Group {
                        if model.status == .connected { panel(.remote, colors: colors) }
                        else { remotePlaceholder(colors) }
                    }
                    .frame(minWidth: 300, idealWidth: geometry.size.width / 2, maxWidth: .infinity,
                           maxHeight: .infinity)
                    .onGeometryChange(for: Bool.self) { $0.size.width >= 460 } action: { wideRemote = $0 }
                }
                if model.isFTP {
                    TransferQueueView(model: model.ftpQueue, colors: colors, availableHeight: geometry.size.height,
                                      retry: { model.ftpQueue.retry($0) })
                } else {
                    TransferQueueView(model: transferQueue, colors: colors, availableHeight: geometry.size.height,
                                      retry: { await transferQueue.retry($0.id, on: transferSession($0.connectionId)) })
                }
            }
            .overlay { connectionPrompt(colors) }
        }
        .font(Typography.Token.body.font)
        .foregroundStyle(colors.foreground)
        .background(Color(nsColor: colors.background))
        .sheet(item: Binding(get: { model.remote.browser.directoryOperation },
                             set: { model.remote.browser.directoryOperation = $0 })) { operation in
            DirectoryOperationSheet(operation: operation) { model.remote.browser.directoryOperation = nil }
        }
        .task {
            guard !model.isFTP else { return }
            if model.status == .connected {
                if !model.local.browser.isLoading { await model.local.refresh() }
                if !model.remote.browser.isLoading { await model.remote.refresh() }
            }
            await transferQueue.poll()
        }
        .onChange(of: model.remote.browser.transferSubmissionError) { _, error in
            if let error { transferQueue.report(error) }
        }
        .onChange(of: transferQueue.items.filter { $0.status == .completed }) { previous, items in
            let known = Set(previous.map(\.id))
            let completed = items.filter { !known.contains($0.id) && $0.connectionId == model.id }
            if !completed.isEmpty { Task { await model.refreshAfterTransfers(completed) } }
        }
    }

    private func toolbar(_ colors: ChromeColors) -> some View {
        HStack(spacing: 10) {
            Button {
                Task { await model.transfer(from: .local) }
            } label: { Label("Upload", systemImage: "arrow.right") }
            .disabled(!canTransfer(.local))
            Button {
                Task { await model.transfer(from: .remote) }
            } label: { Label("Download", systemImage: "arrow.left") }
            .disabled(!canTransfer(.remote))
            Button {
                model.synchronizeDirectories()
            } label: { Label("Synchronize Folders", systemImage: "arrow.triangle.2.circlepath") }
            .disabled(model.status != .connected)
            .help("Synchronize Folders (⇧⌘S)")
            Spacer()
            if model.status == .disconnected {
                Button("Reconnect", action: reconnect)
            } else {
                Button(model.status == .connecting ? "Cancel Connection" : "Disconnect") { model.disconnect() }
            }
        }
        .buttonStyle(.borderless)
        .font(Typography.Token.denseMedium.font)
        .padding(.horizontal, 16)
        .frame(height: 40)
        .overlay(alignment: .bottom) { Rectangle().fill(colors.hairline).frame(height: 1) }
    }

    private func canTransfer(_ side: DualPaneModel.Side) -> Bool {
        model.status == .connected && !model.panel(side).getSelectedEntries().isEmpty
    }

    private func panel(_ side: DualPaneModel.Side, colors: ChromeColors) -> some View {
        let local = side == .local
        let handle = model.panel(side)
        let actions = FilePanelActions(
            handle: handle, active: model.activeSide == side, inlineTools: wideLocal && wideRemote,
            transferLabel: local ? "Upload to Remote" : "Download to Local",
            openLocalFiles: local, onFocus: { model.activeSide = side },
            switchPanel: model.status == .connected ? {
                let other: DualPaneModel.Side = local ? .remote : .local
                model.activeSide = other
                model.panel(other).focus()
            } : nil,
            onTransfer: model.status == .connected ? { await model.transfer(from: side, entries: $0) } : nil,
            onUpload: local ? nil : { await model.upload($0, source: $1) },
            dragPayload: { entry in
                let selected = handle.getSelectedEntries()
                let files = selected.contains(entry) ? selected : [entry]
                return FilePanelDrag(tab: model.id, fromLocal: local, paths: files.map(\.path))
            })
        return FilePanel(title: local ? "Local" : "\(model.name) · \(model.request.protocolName)",
                         colors: colors, actions: actions, drop: { payload in
            guard model.status == .connected, payload.tab == model.id, payload.fromLocal != local else { return false }
            let source: DualPaneModel.Side = payload.fromLocal ? .local : .remote
            let paths = Set(payload.paths)
            let entries = model.panel(source).browser.entries.filter { paths.contains($0.path) }
            guard !entries.isEmpty else { return false }
            model.activeSide = side
            Task { await model.transfer(from: source, entries: entries) }
            return true
        }, onOpenRemoteFile: local || model.isFTP ? nil : onOpenRemoteFile)
    }

    @ViewBuilder
    private func remotePlaceholder(_ colors: ChromeColors) -> some View {
        if let error = model.error {
            ConnectionFailureView(attempt: ConnectionAttempt(stages: model.stages, failedStage: model.stage,
                                                             status: .failed, message: error),
                                  colors: colors, onRetry: reconnect, onEdit: editConnection)
        } else if model.status == .connecting {
            VStack(spacing: 12) {
                Text(model.name)
                ConnectionProgressSegments(attempt: ConnectionAttempt(stages: model.stages, currentStage: model.stage,
                                                                      status: model.fingerprint == nil ? .connecting : .awaitingHostKey),
                                           colors: colors)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Text("Disconnected").foregroundStyle(colors.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func connectionPrompt(_ colors: ChromeColors) -> some View {
        if let fingerprint = model.fingerprint {
            HostKeyTrustDialog(host: model.request.host, port: String(model.request.port), fingerprint: fingerprint,
                               expectedFingerprint: model.expectedFingerprint, colors: colors, isTrusting: false,
                               onTrust: { model.trustHost() }, onCancel: { model.disconnect() })
        } else if let challenge = model.keyboardInteractive {
            KeyboardInteractiveDialog(host: model.request.host, challenge: challenge, colors: colors,
                                      onSubmit: { model.respond($0) }, onCancel: { model.disconnect() })
                .id(challenge.id)
        }
    }
}
