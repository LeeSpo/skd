import Foundation

package enum TabStatus {
    case connected, connecting, disconnected, pending
}

/// One session inside a group, mirroring `TerminalTab` in
/// `src/lib/terminal-group-types.ts`.
@MainActor
package struct WorkspaceTab {
    package let id: String
    package var name: String
    package let isLocal: Bool
    package var host: String
    package var username: String
    private var terminalStatus: TabStatus
    package var status: TabStatus {
        get { filePage?.status ?? terminalStatus }
        set { terminalStatus = newValue }
    }
    fileprivate enum Content {
        case terminal(Pane)
        case files(DualPaneModel)
    }
    fileprivate let content: Content
    package var pane: Pane? {
        if case .terminal(let pane) = content { return pane }
        return nil
    }
    package var filePage: DualPaneModel? {
        if case .files(let model) = content { return model }
        return nil
    }
    /// The saved connection this tab came from, so duplicates share its base id.
    package var originalConnectionId: String?
    /// The request the session started with; reconnect, duplicate and
    /// Save Connection reuse it instead of asking for credentials again.
    package var request: ConnectionRequest?

    package init(id: String, name: String, isLocal: Bool, host: String, username: String,
                 status: TabStatus, pane: Pane,
                 originalConnectionId: String? = nil, request: ConnectionRequest? = nil) {
        self.init(id: id, name: name, isLocal: isLocal, host: host, username: username,
                  status: status, content: .terminal(pane), originalConnectionId: originalConnectionId, request: request)
    }

    fileprivate init(id: String, name: String, isLocal: Bool, host: String, username: String,
                     status: TabStatus, content: Content,
                     originalConnectionId: String? = nil, request: ConnectionRequest? = nil) {
        self.id = id
        self.name = name
        self.isLocal = isLocal
        self.host = host
        self.username = username
        terminalStatus = status
        self.content = content
        self.originalConnectionId = originalConnectionId
        self.request = request
    }

    package var displayName: String { name }
}

extension Workspace {
    func transferSession(for id: String) -> NativeSshSession? {
        guard let tab = groups.values.lazy.flatMap(\.tabs).first(where: { $0.id == id && $0.status == .connected })
        else { return nil }
        return tab.pane?.sshSession ?? tab.filePage?.ssh
    }

    /// `sendToTerminal(connectionId, text, COMPOSE_PANE_SEND_OPTIONS)` in
    /// `src/lib/terminal-input-context.tsx`: the compose draft reaches the active
    /// terminal as raw PTY input.
    package func sendToActiveTerminal(_ text: String) -> Bool {
        guard let pane = activePane, pane.connected else { return false }
        pane.enqueue(Array(ComposePayload.prepare(text).utf8)[...])
        return true
    }

    /// The pane waiting for its host key to be trusted, if any.
    package var paneAwaitingTrust: Pane? {
        for group in groups.values.sorted(by: { (Int($0.id) ?? 0) < (Int($1.id) ?? 0) }) {
            if let tab = group.tabs.first(where: { $0.pane?.fingerprint != nil }) { return tab.pane }
        }
        return nil
    }

    /// The pane waiting for a keyboard-interactive answer, if any.
    package var paneAwaitingKeyboardInteractive: Pane? {
        for group in groups.values.sorted(by: { (Int($0.id) ?? 0) < (Int($1.id) ?? 0) }) {
            if let tab = group.tabs.first(where: { $0.pane?.keyboardInteractive != nil }) { return tab.pane }
        }
        return nil
    }

    package var recentConnections: [WelcomeScreen.RecentConnection] {
        connections.recent(limit: 8).map {
            WelcomeScreen.RecentConnection(id: $0.id, name: $0.name, username: $0.username, host: $0.host)
        }
    }

    /// `openLocalTerminal` in `src/App.tsx`: a folder macOS asked the app to open
    /// starts the shell there and names the tab after it.
    package func openLocalTerminal(initialDirectory: String? = nil) {
        let tab = WorkspaceTab(id: "local-\(UUID().uuidString)",
                               name: initialDirectory.map(Self.folderName) ?? "Local", isLocal: true,
                               host: "localhost", username: "", status: .connecting, pane: Pane())
        addTab(tab)
        startSession(for: tab, initialDirectory: initialDirectory)
    }

    /// `initialDirectory.replace(/\/+$/, '').split('/').pop() || '/'` there.
    private static func folderName(of path: String) -> String {
        let trimmed = path.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        let last = trimmed.split(separator: "/").last.map(String.init) ?? ""
        return last.isEmpty ? "/" : last
    }

    package func newConnection() {
        connectionDialog = PendingConnection(editing: nil)
    }

    package func editConnection(_ record: ConnectionRecord) {
        connectionDialog = PendingConnection(editing: record)
    }

    /// Opens a saved connection. Without stored credentials the dialog opens
    /// pre-filled instead, exactly like `handleOpenSavedConnection`.
    package func connect(_ record: ConnectionRecord) {
        guard hasStoredCredentials(record) else {
            connectionDialog = PendingConnection(editing: record)
            return
        }
        connect(ConnectionRequest(
            record: record, host: record.host, port: record.port, username: record.username,
            authMethod: record.authMethod,
            password: connections.secret(.password, for: record.id) ?? "",
            privateKeySource: record.privateKeySource ?? "path",
            privateKeyPath: record.privateKeyPath ?? "",
            privateKeyContent: connections.secret(.privateKey, for: record.id) ?? "",
            passphrase: connections.secret(.passphrase, for: record.id) ?? "",
            compression: true, keepAlive: true,
            keepAliveInterval: settings.keepAliveInterval, serverAliveCountMax: 3))
    }

    /// Opens a tab for a request built by the connection dialog.
    package func connect(_ request: ConnectionRequest) {
        guard ["SSH", "SFTP", "FTP"].contains(request.protocolName) else {
            if let record = request.record { editConnection(record) }
            return
        }
        let record = request.record
        let existsAnywhere = record.map { record in
            groups.values.flatMap(\.tabs).contains {
                $0.id == record.id || $0.originalConnectionId == record.id
            }
        } ?? false
        let sessionId = record.map { existsAnywhere ? "\($0.id)-dup-\(UUID().uuidString)" : $0.id }
            ?? "\(request.protocolName.lowercased())-\(UUID().uuidString)"
        let name = record?.name.isEmpty == false ? record!.name : request.host
        let content: WorkspaceTab.Content = request.protocolName == "SSH" ? .terminal(Pane())
            : .files(DualPaneModel(id: sessionId, name: name, request: request))
        let tab = WorkspaceTab(id: sessionId, name: name, isLocal: false, host: request.host,
                               username: request.username, status: .connecting, content: content,
                               originalConnectionId: existsAnywhere ? record?.id : nil,
                               request: request)
        addTab(tab)
        if let record { connections.markConnected(record.id) }
        startSession(for: tab)
    }

    /// ⌘S: persists the active remote tab.
    package func saveActiveConnection() {
        guard let tab = activeTab, !tab.isLocal, let request = tab.request else {
            toasts.error("Cannot Save Connection")
            return
        }
        let profileId = tab.originalConnectionId ?? request.record?.id ?? tab.id
        var record = connections.connection(id: profileId) ?? request.record ?? ConnectionRecord(
            id: profileId,
            name: tab.name.isEmpty ? request.host : tab.name,
            host: request.host, port: request.port, username: request.username,
            authMethod: request.authMethod)
        record.host = request.host
        record.port = request.port
        record.username = request.username
        record.protocolName = request.protocolName
        record.ftpsEnabled = request.ftpsEnabled
        record.authMethod = request.authMethod
        record.privateKeySource = request.privateKeySource
        record.privateKeyPath = request.privateKeyPath.isEmpty ? nil : request.privateKeyPath
        // `store` replaces every secret of the connection, so the ones the tab
        // no longer holds have to be read back first.
        var secrets: [ConnectionSecretKind: String] = [:]
        for kind in ConnectionSecretKind.allCases {
            if let value = connections.secret(kind, for: record.id), !value.isEmpty { secrets[kind] = value }
        }
        if !request.password.isEmpty { secrets[.password] = request.password }
        if !request.passphrase.isEmpty { secrets[.passphrase] = request.passphrase }
        if !request.privateKeyContent.isEmpty { secrets[.privateKey] = request.privateKeyContent }
        connections.store(secrets, for: record.id)
        record.hasStoredPassword = secrets[.password] != nil
        record.hasStoredPassphrase = secrets[.passphrase] != nil
        record.hasStoredPrivateKey = secrets[.privateKey] != nil
        record.hasStoredPublicKeyCredentials = secrets[.publicKeyCredentials] != nil
        connections.upsert(record)
        toasts.success("Connection Saved")
    }

    private func hasStoredCredentials(_ record: ConnectionRecord) -> Bool {
        switch record.authMethod {
        case "anonymous", "keyboard-interactive": return true
        case "password": return record.hasStoredPassword
        default:
            return record.hasStoredPrivateKey || record.hasStoredPublicKeyCredentials
                || !(record.privateKeyPath ?? "").isEmpty
        }
    }

    private func authMethod(for request: ConnectionRequest) -> NativeAuthMethod {
        switch request.authMethod {
        case "publickey":
            let passphrase = request.passphrase.isEmpty ? nil : request.passphrase
            if request.privateKeySource == "paste", !request.privateKeyContent.isEmpty {
                return .publicKeyContent(content: request.privateKeyContent, passphrase: passphrase)
            }
            return .publicKeyFile(path: request.privateKeyPath, passphrase: passphrase)
        case "keyboard-interactive":
            return .keyboardInteractive
        default:
            return .password(password: request.password)
        }
    }

    /// Starts the session a tab was created for, with the app's connection settings.
    func startSession(for tab: WorkspaceTab, initialDirectory: String? = nil) {
        if tab.isLocal {
            tab.pane?.startLocal(initialDirectory: initialDirectory)
            return
        }
        guard let request = tab.request else { return }
        let auth = authMethod(for: request)
        let timeout = UInt64(settings.connectionTimeout)
        let keepAlive = UInt64(request.keepAlive ? request.keepAliveInterval : settings.keepAliveInterval)
        if let files = tab.filePage {
            files.start(options: NativeSshOptions(timeoutSeconds: timeout, keepAliveSeconds: keepAlive,
                                                  authMethod: auth, hostKeyVerification: settings.hostKeyVerification))
            return
        }
        guard let pane = tab.pane else { return }
        pane.host = request.host
        pane.port = String(request.port)
        pane.username = request.username
        pane.password = request.password
        pane.auth = auth
        pane.start(auth: auth,
                   hostKeyVerification: settings.hostKeyVerification,
                   timeoutSeconds: timeout, keepAliveSeconds: keepAlive)
    }

    /// A new, independent session for the same target: another local shell, or
    /// a connection that reuses the request the source tab started with.
    func makeDuplicate(of tab: WorkspaceTab) -> WorkspaceTab? {
        if tab.isLocal {
            return WorkspaceTab(id: "local-\(UUID().uuidString)", name: tab.name, isLocal: true,
                                host: tab.host, username: tab.username, status: .connecting, pane: Pane())
        }
        guard let request = tab.request else { return nil }
        // The duplicate shares the source's base id so the group numbers it.
        let base = tab.originalConnectionId ?? tab.id
        let id = "\(base)-dup-\(UUID().uuidString)"
        let content: WorkspaceTab.Content = tab.filePage == nil ? .terminal(Pane())
            : .files(DualPaneModel(id: id, name: tab.name, request: request))
        return WorkspaceTab(id: id,
                            name: tab.name, isLocal: false, host: tab.host, username: tab.username,
                            status: .connecting, content: content,
                            originalConnectionId: base, request: request)
    }

    package func reconnectTab(id: String) {
        guard let tab = groups.values.flatMap(\.tabs).first(where: { $0.id == id }) else {
            toasts.error("Cannot Reconnect")
            return
        }
        if tab.filePage != nil {
            startSession(for: tab)
            return
        }
        guard let pane = tab.pane else { return }
        guard !tab.isLocal, tab.request != nil else {
            pane.reconnect()
            return
        }
        pane.disconnect(message: "Reconnecting…")
        pane.clearScreen()
        startSession(for: tab)
    }

    package func closeAll() {
        for group in groups.values {
            for tab in group.tabs {
                tab.pane?.disconnect()
                tab.filePage?.disconnect()
            }
        }
    }

    func observe(_ tab: WorkspaceTab) {
        guard let pane = tab.pane else { return }
        let id = tab.id
        pane.autoReconnect = settings.autoReconnect
        pane.onConnect = { [weak self] in self?.updateStatus(of: id, to: .connected) }
        pane.onDisconnect = { [weak self] in self?.updateStatus(of: id, to: .disconnected) }
        pane.onReconnect = { [weak self] in self?.reconnectTab(id: id) }
    }

    private func updateStatus(of tabId: String, to status: TabStatus) {
        guard let group = groups.values.first(where: { $0.tabs.contains { $0.id == tabId } }),
              let index = group.tabs.firstIndex(where: { $0.id == tabId }) else { return }
        group.tabs[index].status = status
        if status == .connected, let pane = group.tabs[index].pane {
            group.tabs[index].host = pane.host
            group.tabs[index].username = pane.username
            let tab = group.tabs[index]
            let profileId = tab.originalConnectionId ?? tab.request?.record?.id ?? tab.id
            let bookmarks = tab.originalConnectionId == nil
                ? connections.portForwardBookmarks.filter { $0.connectionProfileId == profileId && $0.autoStart }
                : []
            pane.preparePortForwards(connectionId: tab.id, profileId: profileId,
                                     name: group.displayName(of: tab), autoStart: bookmarks)
        }
        if portForwardDialog?.isOpen == false { closePortForwarding() }
        refresh(group)
        if status == .connected && activeTab?.id == tabId { focus(groupId: group.id) }
    }
}
