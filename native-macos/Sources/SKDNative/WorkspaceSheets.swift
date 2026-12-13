import AppKit
import SwiftUI

/// Pending work stays in the session models. Rebuilding this list discards prompts
/// from disconnected sessions without retaining a queue of credential callbacks.
@MainActor
private enum WorkspaceSheet {
    enum ID: Equatable {
        case connection(UUID), trust(ObjectIdentifier, String), challenge(UUID), forwards(UUID), update
    }

    case connection(Workspace.PendingConnection)
    case trust(WorkspaceTab, NativeSshSession, String)
    case challenge(WorkspaceTab, KeyboardInteractiveChallenge)
    case forwards(PortForwardSession)
    case update(AvailableUpdate)

    var id: ID {
        switch self {
        case .connection(let pending): .connection(pending.id)
        case .trust(_, let session, let fingerprint): .trust(ObjectIdentifier(session), fingerprint)
        case .challenge(_, let challenge): .challenge(challenge.id)
        case .forwards(let session): .forwards(session.id)
        case .update: .update
        }
    }

    static func pending(in workspace: Workspace, settings: Bool) -> [Self] {
        var result: [Self] = []
        if !settings {
            if let connection = workspace.connectionDialog { result.append(.connection(connection)) }
            var challenges: [Self] = []
            for group in workspace.groups.values.sorted(by: { (Int($0.id) ?? 0) < (Int($1.id) ?? 0) }) {
                for tab in group.tabs {
                    if let fingerprint = tab.pane?.fingerprint ?? tab.filePage?.fingerprint,
                       let session = tab.pane?.sshSession ?? tab.filePage?.ssh {
                        result.append(.trust(tab, session, fingerprint))
                    } else if let challenge = tab.pane?.keyboardInteractive ?? tab.filePage?.keyboardInteractive {
                        challenges.append(.challenge(tab, challenge))
                    }
                }
            }
            result += challenges
            if let session = workspace.portForwardDialog, session.isOpen, session === workspace.activePortForwards {
                result.append(.forwards(session))
            }
        }
        if let update = workspace.updates.available, workspace.updates.inSettings == settings {
            result.append(.update(update))
        }
        return result
    }
}

@MainActor
final class WorkspaceSheetPresenter: NSObject {
    private weak var parent: NSWindow?
    private weak var workspace: Workspace?
    private let inSettings: Bool
    private var active: (id: WorkspaceSheet.ID, window: NSWindow)?
    private weak var previousFocus: NSView?

    init(window: NSWindow, workspace: Workspace, inSettings: Bool = false) {
        parent = window
        self.workspace = workspace
        self.inSettings = inSettings
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(sheetEnded),
            name: NSWindow.didEndSheetNotification, object: window)
        observe()
    }

    private func observe() {
        guard let workspace else { return }
        let (requests, theme) = withObservationTracking {
            (WorkspaceSheet.pending(in: workspace, settings: inSettings), workspace.appearance.theme)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        active?.window.appearance = theme.appearance
        reconcile(requests)
    }

    // File operations and the background picker may already be using the parent.
    @objc private func sheetEnded() {
        Task { @MainActor [weak self] in
            guard let self, let workspace else { return }
            reconcile(WorkspaceSheet.pending(in: workspace, settings: inSettings))
        }
    }

    private func reconcile(_ requests: [WorkspaceSheet]) {
        // Checks never begin sheets: AppKit orders the parent on screen with it.
        guard !WindowPresentation.suppressesOrdering, let parent, let workspace else { return }
        if let active {
            if !requests.contains(where: { $0.id == active.id }), parent.attachedSheet === active.window {
                parent.endSheet(active.window)
            }
            return
        }
        guard parent.attachedSheet == nil, let request = requests.first else { return }
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.appearance = workspace.appearance.theme.appearance
        let content = SheetContent(workspace: workspace, request: request,
                                   maxHeight: max(400, parent.contentLayoutRect.height - 48),
                                   isCurrent: { [weak self] in
            guard let self, active?.id == request.id else { return false }
            return WorkspaceSheet.pending(in: workspace, settings: inSettings).contains { $0.id == request.id }
        })
        let host = NSHostingView(rootView: content)
        sheet.contentView = host
        sheet.setContentSize(host.fittingSize)
        previousFocus = parent.firstResponder as? NSView
        active = (request.id, sheet)
        parent.beginSheet(sheet) { [weak self, weak parent] _ in
            guard let self, let parent else { return }
            active = nil
            if let previousFocus, previousFocus.window === parent, !previousFocus.isHiddenOrHasHiddenAncestor {
                parent.makeFirstResponder(previousFocus)
            } else if !inSettings {
                workspace.focus(groupId: workspace.activeGroup.id)
            }
            previousFocus = nil
            sheetEnded()
        }
    }
}

private struct SheetContent: View {
    let workspace: Workspace
    let request: WorkspaceSheet
    let maxHeight: CGFloat
    let isCurrent: () -> Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let colors = ChromeColors(palette: workspace.appearance.palette, dark: scheme == .dark,
                                  reduceTransparency: reduceTransparency, increaseContrast: contrast == .increased)
        dialog(colors)
            .font(Typography.Token.body.font)
            .foregroundStyle(colors.foreground)
    }

    @ViewBuilder
    private func dialog(_ colors: ChromeColors) -> some View {
        switch request {
        case .connection(let pending):
            ConnectionDialog(store: workspace.connections, editing: pending.editing,
                             appearance: workspace.appearance, onConnect: { request in
                guard isCurrent() else { return }
                workspace.connectionDialog = nil
                workspace.connect(request)
            }, onCancel: { if isCurrent() { workspace.connectionDialog = nil } })
            .frame(width: 680, height: min(680, maxHeight))

        case .trust(let tab, _, let fingerprint):
            HostKeyTrustDialog(host: tab.host, port: tab.pane?.port ?? String(tab.request?.port ?? 22),
                               fingerprint: fingerprint,
                               expectedFingerprint: tab.pane?.expectedFingerprint ?? tab.filePage?.expectedFingerprint,
                               colors: colors, isTrusting: false, onTrust: {
                guard isCurrent() else { return }
                tab.pane?.start(trusting: true)
                tab.filePage?.trustHost()
            }, onCancel: { cancelAuthentication(tab) })
            .frame(width: 448)

        case .challenge(let tab, let challenge):
            let form = KeyboardInteractiveDialog(host: tab.host, challenge: challenge, colors: colors,
                                                onSubmit: { answers in
                guard isCurrent() else { return }
                tab.pane?.respondKeyboardInteractive(answers)
                tab.filePage?.respond(answers)
            }, onCancel: { cancelAuthentication(tab) })
            ViewThatFits(in: .vertical) {
                form.fixedSize(horizontal: false, vertical: true)
                ScrollView { form }.frame(height: maxHeight)
            }
            .frame(width: 448)
            .frame(maxHeight: maxHeight)

        case .forwards(let session):
            PortForwardDialog(session: session, store: workspace.connections, colors: colors,
                              onClose: { if isCurrent() { workspace.closePortForwarding() } })
                .frame(width: 680, height: min(650, maxHeight))

        case .update(let update):
            UpdateDialog(update: update, colors: colors, onOpen: {
                NSWorkspace.shared.open(update.pageURL)
                workspace.updates.dismiss()
            }, onDismiss: { workspace.updates.dismiss() })
            .frame(width: 448)
        }
    }

    private func cancelAuthentication(_ tab: WorkspaceTab) {
        guard isCurrent() else { return }
        tab.pane?.disconnect()
        tab.filePage?.disconnect()
    }
}
