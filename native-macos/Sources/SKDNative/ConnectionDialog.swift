// Native twin of `src/components/connection-dialog.tsx`.
//
// The dialog only collects and validates input; the actual session is started by
// the caller through `onConnect`, so host-key trust and connection progress stay
// where they already live.

import AppKit
import SwiftUI

package struct ConnectionRequest: Sendable {
    /// The saved record when the dialog persisted one.
    package let record: ConnectionRecord?
    package let host: String
    package let port: Int
    package let username: String
    package let protocolName: String
    package let ftpsEnabled: Bool
    /// "password" | "publickey"
    package let authMethod: String
    package let password: String
    /// "path" | "paste"
    package let privateKeySource: String
    package let privateKeyPath: String
    package let privateKeyContent: String
    package let passphrase: String
    package let compression: Bool
    package let keepAlive: Bool
    package let keepAliveInterval: Int
    package let serverAliveCountMax: Int

    package init(record: ConnectionRecord? = nil,
                 host: String,
                 port: Int,
                 username: String,
                 authMethod: String,
                 password: String,
                 privateKeySource: String,
                 privateKeyPath: String,
                 privateKeyContent: String,
                 passphrase: String,
                 compression: Bool,
                 keepAlive: Bool,
                 keepAliveInterval: Int,
                 serverAliveCountMax: Int,
                 protocolName: String? = nil,
                 ftpsEnabled: Bool? = nil) {
        self.record = record
        self.host = host
        self.port = port
        self.username = username
        self.protocolName = (protocolName ?? record?.protocolName ?? ConnectionDefaults.defaultProtocol).uppercased()
        self.ftpsEnabled = ftpsEnabled ?? record?.ftpsEnabled ?? false
        self.authMethod = authMethod
        self.password = password
        self.privateKeySource = privateKeySource
        self.privateKeyPath = privateKeyPath
        self.privateKeyContent = privateKeyContent
        self.passphrase = passphrase
        self.compression = compression
        self.keepAlive = keepAlive
        self.keepAliveInterval = keepAliveInterval
        self.serverAliveCountMax = serverAliveCountMax
    }
}

@MainActor
package struct ConnectionDialog: View {
    private enum Tab: String { case connection, advanced }

    private struct PickerOption {
        let value: String
        let label: String
    }

    /// Every editable field of the form; `init` seeds it from the edited record.
    private struct Draft {
        var tab: Tab = .connection
        var name = ""
        var protocolName = ConnectionDefaults.defaultProtocol
        var ftpsEnabled = false
        var host = ""
        var portText = String(ConnectionDefaults.defaultPort)
        var username = "root"
        var authMethod = ConnectionDefaults.defaultAuthMethod
        var password = ""
        var privateKeySource = "path"
        var privateKeyPath = ""
        var privateKeyContent = ""
        var passphrase = ""
        var compression = true
        var keepAlive = true
        var keepAliveIntervalText = "60"
        var serverAliveCountMaxText = "3"
        var saveAsConnection = true
        var rememberPassword = true
        var folder = ConnectionDefaults.rootFolderPath
        var nameManuallyEdited = false
        var errorMessage: String?

        @MainActor
        init(editing: ConnectionRecord?, store: ConnectionStore) {
            guard let editing else { return }
            name = editing.name
            protocolName = editing.protocolName.uppercased()
            ftpsEnabled = editing.ftpsEnabled
            host = editing.host
            portText = String(editing.port)
            username = editing.username
            authMethod = editing.authMethod
            // Secrets are never rehydrated into the form.
            password = ""
            passphrase = ""
            privateKeyContent = ""
            privateKeySource = editing.privateKeySource
                ?? ((editing.privateKeyPath?.isEmpty == false) ? "path" : "paste")
            privateKeyPath = editing.privateKeyPath ?? ""
            folder = editing.folder.isEmpty ? ConnectionDefaults.rootFolderPath : editing.folder
            saveAsConnection = false
            nameManuallyEdited = true
            let stored = store.connection(id: editing.id) ?? editing
            rememberPassword = stored.hasStoredPassword
                || stored.hasStoredPassphrase
                || stored.hasStoredPrivateKey
                || stored.hasStoredPublicKeyCredentials
        }
    }

    private let store: ConnectionStore
    private let editing: ConnectionRecord?
    private let appearance: ChromeAppearance
    private let onConnect: (ConnectionRequest) -> Void
    private let onCancel: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var draft: Draft

    package init(store: ConnectionStore,
                 editing: ConnectionRecord?,
                 onConnect: @escaping (ConnectionRequest) -> Void,
                 onCancel: @escaping () -> Void) {
        self.init(store: store, editing: editing, appearance: ChromeAppearance(),
                  onConnect: onConnect, onCancel: onCancel)
    }

    /// Same dialog, coloured with the workspace palette instead of the default one.
    package init(store: ConnectionStore,
                 editing: ConnectionRecord?,
                 appearance: ChromeAppearance,
                 onConnect: @escaping (ConnectionRequest) -> Void,
                 onCancel: @escaping () -> Void) {
        self.store = store
        self.editing = editing
        self.appearance = appearance
        self.onConnect = onConnect
        self.onCancel = onCancel
        _draft = State(initialValue: Draft(editing: editing, store: store))
    }

    package var body: some View {
        let colors = ChromeColors(palette: appearance.palette, dark: scheme == .dark,
                                  reduceTransparency: reduceTransparency,
                                  increaseContrast: contrast == .increased)
        GeometryReader { geometry in
            let width = min(680, geometry.size.width)
            let height = min(680, geometry.size.height * 0.85)
            VStack(spacing: 0) {
                header(colors)
                tabBar(colors)
                content(colors, width: width - 40)
                footer(colors)
            }
            .frame(width: width, height: height)
            .background(Color(nsColor: colors.card))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color(nsColor: colors.border), lineWidth: 1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .font(Typography.Token.body.font)
        .foregroundStyle(colors.foreground)
        .onChange(of: editing?.id) { _, _ in
            draft = Draft(editing: editing, store: store)
        }
    }

    // MARK: - Chrome

    private func header(_ colors: ChromeColors) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ChromeIcon.server.view(size: 16).foregroundStyle(colors.muted)
                Text(editing == nil ? "New Connection" : "Edit Connection")
                    .font(Typography.Token.dialogTitle.font)
            }
            Text("Configure connection settings and authentication options")
                .font(Typography.Token.dense.font)
                .foregroundStyle(colors.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 20)
        .padding(.trailing, 48)
        .padding(.vertical, 16)
        .overlay(alignment: .topTrailing) {
            Button(action: onCancel) {
                ChromeIcon.close.view(size: 14)
            }
            .buttonStyle(.plain)
            .foregroundStyle(colors.muted)
            .frame(width: 28, height: 28)
            .contentShape(Circle())
            .padding(.top, 12)
            .padding(.trailing, 12)
            .accessibilityLabel("Close")
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color(nsColor: colors.panelBorder)).frame(height: 1)
        }
    }

    private func tabBar(_ colors: ChromeColors) -> some View {
        HStack(spacing: 0) {
            tabTrigger(.connection, title: "Connection", icon: .server, colors: colors)
            tabTrigger(.advanced, title: "Advanced", icon: .terminal, colors: colors)
        }
        .padding(4)
        .frame(height: 32)
        .background(colors.foreground.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func tabTrigger(_ value: Tab, title: String, icon: ChromeIcon,
                            colors: ChromeColors) -> some View {
        let selected = draft.tab == value
        return Button {
            draft.tab = value
        } label: {
            HStack(spacing: 6) {
                icon.view(size: 14)
                Text(title).font(Typography.Token.denseMedium.font)
            }
            .padding(.horizontal, 12)
            .frame(height: 24)
            .foregroundStyle(selected ? colors.foreground : colors.muted)
            .background(selected ? colors.tabFill : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func content(_ colors: ChromeColors, width: CGFloat) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if draft.tab == .connection {
                    connectionTab(colors, width: width)
                } else {
                    advancedTab(colors, width: width)
                }
            }
            .frame(width: width, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .frame(maxHeight: .infinity)
    }

    private func footer(_ colors: ChromeColors) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                toggle(isOn: $draft.saveAsConnection)
                Text("Save as persistent connection").font(Typography.Token.body.font)
                Spacer(minLength: 0)
                if draft.saveAsConnection {
                    folderPicker(colors)
                }
            }

            if let message = draft.errorMessage {
                Text(message)
                    .font(Typography.Token.dense.font)
                    .foregroundStyle(Color(nsColor: colors.destructive))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }

            HStack(spacing: 8) {
                Spacer(minLength: 0)
                dialogButton("Cancel", primary: false, minWidth: 0, colors: colors, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                dialogButton(editing == nil ? "Connect" : "Update & Connect", primary: true,
                             minWidth: 140, colors: colors, action: connect)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(colors.toolbarTint)
        .overlay(alignment: .top) {
            Rectangle().fill(Color(nsColor: colors.panelBorder)).frame(height: 1)
        }
    }

    // MARK: - Connection tab

    @ViewBuilder
    private func connectionTab(_ colors: ChromeColors, width: CGFloat) -> some View {
        let column = max(120, (width - 32) / 3)

        sectionTitle("Basic Connection Settings",
                     description: "Configure the basic connection parameters for your connection.",
                     icon: .server, colors: colors)

        HStack(alignment: .top, spacing: 16) {
            field("Connection Name", colors: colors) {
                input(TextField("My Server", text: nameBinding).textFieldStyle(.plain), colors: colors)
            }
            .frame(maxWidth: .infinity)
            field("Protocol", colors: colors) {
                menuPicker(options: [PickerOption(value: "SSH", label: "SSH"),
                                     PickerOption(value: "SFTP", label: "SFTP"),
                                     PickerOption(value: "FTP", label: "FTP")],
                           selection: Binding(get: { draft.protocolName },
                                              set: { selectProtocol($0) }),
                           colors: colors)
            }
            .frame(width: column)
        }

        HStack(alignment: .top, spacing: 16) {
            field("Host", colors: colors) {
                input(TextField("192.168.1.100 or example.com", text: hostBinding)
                    .textFieldStyle(.plain), colors: colors)
            }
            .frame(maxWidth: .infinity)
            field("Port", colors: colors) {
                input(TextField("Port", text: $draft.portText).textFieldStyle(.plain), colors: colors)
            }
            .frame(width: column)
        }

        Text(draft.protocolName == "FTP"
             ? "Use your server's FTP port (usually 21). For file transfers over SSH, select SFTP and use the SSH port."
             : "SSH and SFTP use your server's SSH port (usually 22).")
            .font(Typography.Token.dense.font)
            .foregroundStyle(colors.muted)
        if draft.protocolName == "FTP" {
            Toggle("Use explicit TLS (FTPS)", isOn: $draft.ftpsEnabled)
        }

        HStack(alignment: .top, spacing: 16) {
            field("Username", colors: colors) {
                input(TextField("root", text: $draft.username).textFieldStyle(.plain), colors: colors)
            }
            .frame(maxWidth: .infinity)
            field("Auth Method", colors: colors) {
                menuPicker(options: Self.authMethods(for: draft.protocolName).map {
                    PickerOption(value: $0, label: Self.authMethodLabel($0))
                }, selection: $draft.authMethod, colors: colors)
            }
            .frame(width: column)
        }

        if draft.authMethod == "password" {
            field("Password", colors: colors) {
                input(SecureField("Enter password", text: $draft.password).textFieldStyle(.plain),
                      colors: colors)
            }
        }

        if draft.authMethod == "publickey" {
            VStack(alignment: .leading, spacing: 16) {
                keySourceSwitch(colors)

                if draft.privateKeySource == "path" {
                    field("Private Key File", colors: colors) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                input(TextField("~/.ssh/id_rsa or ~/.ssh/id_ed25519",
                                                text: $draft.privateKeyPath)
                                    .textFieldStyle(.plain), colors: colors)
                                browseButton(colors)
                            }
                            Text("The key file will be copied to Keychain when saved")
                                .font(Typography.Token.dense.font)
                                .foregroundStyle(colors.muted)
                        }
                    }
                } else {
                    field("Paste Key", colors: colors) {
                        ZStack(alignment: .topLeading) {
                            if draft.privateKeyContent.isEmpty {
                                Text("Paste your PEM or OpenSSH private key here")
                                    .font(Typography.Token.dense.font)
                                    .foregroundStyle(colors.muted)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 6)
                                    .allowsHitTesting(false)
                            }
                            TextEditor(text: $draft.privateKeyContent)
                                .font(Typography.Token.denseMono.font)
                                .scrollContentBackground(.hidden)
                                .frame(minHeight: 120)
                        }
                        .padding(4)
                        .background(Color(nsColor: colors.workspaceBackground),
                                    in: RoundedRectangle(cornerRadius: 6))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(Color(nsColor: colors.border), lineWidth: 1)
                        }
                    }
                }

                field("Passphrase (optional)", colors: colors) {
                    input(SecureField("Enter passphrase if key is encrypted", text: $draft.passphrase)
                        .textFieldStyle(.plain), colors: colors)
                }
            }
        }

        if showsRememberPassword {
            HStack(spacing: 8) {
                toggle(isOn: $draft.rememberPassword)
                Text("Remember Password").font(Typography.Token.body.font)
            }
        }
    }

    private var showsRememberPassword: Bool {
        (editing != nil || draft.saveAsConnection)
            && (draft.authMethod == "password" || draft.authMethod == "publickey")
    }

    private func keySourceSwitch(_ colors: ChromeColors) -> some View {
        HStack(spacing: 0) {
            keySourceSegment("path", title: "File Path", colors: colors)
            keySourceSegment("paste", title: "Paste Key", colors: colors)
        }
        .padding(3)
        .frame(height: 32)
        .background(colors.foreground.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func keySourceSegment(_ value: String, title: String, colors: ChromeColors) -> some View {
        let selected = draft.privateKeySource == value
        return Button {
            draft.privateKeySource = value
        } label: {
            Text(title)
                .font(Typography.Token.bodyMedium.font)
                .foregroundStyle(selected ? colors.foreground : colors.muted)
                .frame(maxWidth: .infinity)
                .frame(height: 26)
                .background(selected ? colors.tabFill : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func browseButton(_ colors: ChromeColors) -> some View {
        Button {
            browseForPrivateKey()
        } label: {
            HStack(spacing: 4) {
                ChromeIcon.folder.view(size: 14)
                Text("Browse…")
            }
            .font(Typography.Token.bodyMedium.font)
            .foregroundStyle(colors.foreground)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(Color(nsColor: colors.workspaceBackground),
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color(nsColor: colors.border), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Advanced tab

    @ViewBuilder
    private func advancedTab(_ colors: ChromeColors, width: CGFloat) -> some View {
        if draft.protocolName == "SSH" {
            sectionTitle("Advanced SSH Options",
                         description: "Fine-tune SSH connection behavior and performance.",
                         icon: .terminal, colors: colors)

            switchRow("Enable Compression",
                      description: "Compress data to improve performance over slow connections",
                      isOn: $draft.compression, colors: colors)

            Rectangle().fill(Color(nsColor: colors.border)).frame(height: 1)

            switchRow("Keep Alive",
                      description: "Send keep-alive messages to prevent connection timeout",
                      isOn: $draft.keepAlive, colors: colors)

            if draft.keepAlive {
                HStack(alignment: .top, spacing: 16) {
                    field("Interval (seconds)", colors: colors) {
                        input(TextField("", text: $draft.keepAliveIntervalText)
                            .textFieldStyle(.plain), colors: colors)
                    }
                    field("Max Count", colors: colors) {
                        input(TextField("", text: $draft.serverAliveCountMaxText)
                            .textFieldStyle(.plain), colors: colors)
                    }
                }
                .padding(.leading, 16)
            }
        } else {
            sectionTitle("Advanced Options",
                         description: "No advanced options are available for \(draft.protocolName) connections.",
                         icon: .terminal, colors: colors)
        }
    }

    // MARK: - Building blocks

    private func sectionTitle(_ title: String, description: String, icon: ChromeIcon,
                              colors: ChromeColors) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                icon.view(size: 16)
                Text(title).font(Typography.Token.subheadSemibold.font)
            }
            Text(description)
                .font(Typography.Token.dense.font)
                .foregroundStyle(colors.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func field<Content: View>(_ title: String, colors: ChromeColors,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(Typography.Token.bodyMedium.font)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func input<Content: View>(_ content: Content, colors: ChromeColors) -> some View {
        content
            .font(Typography.Token.body.font)
            .foregroundStyle(colors.foreground)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Color(nsColor: colors.workspaceBackground),
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color(nsColor: colors.border), lineWidth: 1)
            }
    }

    private func menuPicker(options: [PickerOption],
                            selection: Binding<String>,
                            colors: ChromeColors) -> some View {
        Menu {
            ForEach(options, id: \.value) { option in
                Button {
                    selection.wrappedValue = option.value
                } label: {
                    HStack {
                        Text(option.label)
                        if option.value == selection.wrappedValue {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(options.first { $0.value == selection.wrappedValue }?.label
                     ?? selection.wrappedValue)
                    .font(Typography.Token.body.font)
                    .foregroundStyle(colors.foreground)
                    .lineLimit(1)
                Spacer(minLength: 0)
                ChromeIcon.down.view(size: 12).foregroundStyle(colors.muted)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .background(Color(nsColor: colors.workspaceBackground),
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color(nsColor: colors.border), lineWidth: 1)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
    }

    private func switchRow(_ title: String, description: String, isOn: Binding<Bool>,
                           colors: ChromeColors) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Typography.Token.bodyMedium.font)
                Text(description)
                    .font(Typography.Token.dense.font)
                    .foregroundStyle(colors.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            toggle(isOn: isOn)
        }
    }

    private func toggle(isOn: Binding<Bool>) -> some View {
        Toggle("", isOn: isOn)
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
    }

    private func folderPicker(_ colors: ChromeColors) -> some View {
        let paths = store.folderPaths()
        let options = (paths.isEmpty ? [ConnectionDefaults.rootFolderPath] : paths)
            .map { PickerOption(value: $0, label: $0) }
        return menuPicker(options: options, selection: $draft.folder, colors: colors)
            .frame(width: 200)
    }

    private func dialogButton(_ title: String, primary: Bool, minWidth: CGFloat,
                              colors: ChromeColors, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(Typography.Token.bodyMedium.font)
                .frame(minWidth: minWidth)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .foregroundStyle(primary ? Color.white : colors.foreground)
                .background(primary ? Color(nsColor: colors.primary)
                            : Color(nsColor: colors.workspaceBackground),
                            in: RoundedRectangle(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(primary ? Color.clear : Color(nsColor: colors.border), lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Behaviour

    private var nameBinding: Binding<String> {
        Binding(get: { draft.name }, set: { value in
            draft.name = value
            draft.nameManuallyEdited = true
        })
    }

    private var hostBinding: Binding<String> {
        Binding(get: { draft.host }, set: { value in
            draft.host = value
            if editing == nil && !draft.nameManuallyEdited { draft.name = value }
        })
    }

    private func selectProtocol(_ value: String) {
        draft.protocolName = value
        draft.portText = String(Self.defaultPort(for: value))
        let methods = Self.authMethods(for: value)
        if !methods.contains(draft.authMethod), let first = methods.first {
            draft.authMethod = first
        }
    }

    private func browseForPrivateKey() {
        let panel = NSOpenPanel()
        panel.title = "Private Key File"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.showsHiddenFiles = true
        let ssh = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh", isDirectory: true)
        if FileManager.default.fileExists(atPath: ssh.path) { panel.directoryURL = ssh }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        draft.privateKeyPath = url.path
        draft.privateKeySource = "path"
    }

    private static func defaultPort(for protocolName: String) -> Int {
        protocolName == "FTP" ? 21 : 22
    }

    private static func authMethods(for protocolName: String) -> [String] {
        protocolName == "FTP"
            ? ["password", "anonymous"]
            : ["password", "publickey", "keyboard-interactive"]
    }

    private static func authMethodLabel(_ method: String) -> String {
        switch method {
        case "password": "Password"
        case "publickey": "Public Key"
        case "anonymous": "Anonymous"
        case "keyboard-interactive": "Keyboard Interactive"
        default: method
        }
    }

    /// `^(?:[^:]+|\[[^\]]+\]):\d+$` — a bracketed IPv6 literal stays valid.
    private static func hostEmbedsPort(_ host: String) -> Bool {
        guard let colon = host.lastIndex(of: ":") else { return false }
        let digits = host[host.index(after: colon)...]
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        let head = host[host.startIndex..<colon]
        guard !head.isEmpty else { return false }
        if head.hasPrefix("["), head.hasSuffix("]") {
            let inner = head.dropFirst().dropLast()
            return !inner.isEmpty && !inner.contains(where: { $0 == "]" })
        }
        return !head.contains(where: { $0 == ":" })
    }

    private static func isValidPrivateKeyPem(_ content: String) -> Bool {
        let markers = ["BEGIN OPENSSH", "BEGIN RSA", "BEGIN EC", "BEGIN PRIVATE KEY"]
        return markers.contains { marker in content.range(of: marker) != nil }
    }

    private func fail(_ title: String, _ detail: String) {
        draft.errorMessage = "\(title): \(detail)"
    }

    private func connect() {
        draft.errorMessage = nil

        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = draft.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyPath = draft.privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let pastedKey = draft.privateKeyContent.trimmingCharacters(in: .whitespacesAndNewlines)

        if Self.hostEmbedsPort(host) {
            fail("Enter the port separately",
                 "Host must contain only a hostname or IP address. Move the port number to the Port field.")
            return
        }

        let requiresUsername = draft.authMethod != "anonymous"
        if name.isEmpty || host.isEmpty || (requiresUsername && username.isEmpty) {
            fail("Missing Required Fields",
                 requiresUsername
                 ? "Please fill in all required fields: Connection Name, Host, and Username."
                 : "Please fill in all required fields: Connection Name and Host.")
            return
        }

        let existing = editing.flatMap { store.connection(id: $0.id) } ?? editing
        let stored = storedSecrets(for: existing)

        let password = draft.password.isEmpty ? (stored.password ?? "") : draft.password
        if draft.authMethod == "password", password.isEmpty {
            fail("Password Required", "Please enter a password for password authentication.")
            return
        }

        var keyContent: String?
        if draft.authMethod == "publickey" {
            if draft.privateKeySource == "path" {
                guard !keyPath.isEmpty else {
                    fail("Private Key Required",
                         "Please provide a private key file path or paste your key content.")
                    return
                }
                let expanded = (keyPath as NSString).expandingTildeInPath
                guard let data = FileManager.default.contents(atPath: expanded) else {
                    fail("Private Key File Invalid", "The private key file could not be read.")
                    return
                }
                keyContent = String(decoding: data, as: UTF8.self)
            } else {
                if pastedKey.isEmpty {
                    let hasStoredKey = existing?.hasStoredPrivateKey == true
                        || existing?.hasStoredPublicKeyCredentials == true
                        || !(stored.privateKey ?? "").isEmpty
                    guard hasStoredKey, let storedKey = stored.privateKey, !storedKey.isEmpty else {
                        fail("Private Key Required",
                             "Please provide a private key file path or paste your key content.")
                        return
                    }
                    keyContent = storedKey
                } else {
                    guard Self.isValidPrivateKeyPem(pastedKey) else {
                        fail("Invalid Private Key",
                             "The pasted content does not look like a valid SSH private key.")
                        return
                    }
                    keyContent = pastedKey
                }
            }
        }

        let passphrase = draft.passphrase.isEmpty ? (stored.passphrase ?? "") : draft.passphrase
        let port = Int(draft.portText.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0 > 0 ? $0 : nil } ?? Self.defaultPort(for: draft.protocolName)
        let interval = Int(draft.keepAliveIntervalText.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0 > 0 ? $0 : nil } ?? 60
        let maxCount = Int(draft.serverAliveCountMaxText.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0 > 0 ? $0 : nil } ?? 3

        let id = existing?.id ?? "connection-\(Int64(Date().timeIntervalSince1970 * 1000))"
        var persisted: ConnectionRecord?

        if draft.saveAsConnection {
            var record = existing ?? ConnectionRecord(id: id)
            record.name = name
            record.host = host
            record.port = port
            record.username = username
            record.protocolName = draft.protocolName
            record.ftpsEnabled = draft.protocolName == "FTP" && draft.ftpsEnabled
            record.folder = draft.folder.isEmpty ? ConnectionDefaults.rootFolderPath : draft.folder
            record.authMethod = draft.authMethod
            record.privateKeySource = draft.privateKeySource
            record.privateKeyPath = draft.privateKeySource == "path" ? keyPath : nil

            var secrets: [ConnectionSecretKind: String] = [:]
            if draft.rememberPassword {
                if draft.authMethod == "password", !password.isEmpty {
                    secrets[.password] = password
                }
                if draft.authMethod == "publickey" {
                    // `{"version":1,"privateKey":…,"passphrase":…}`, like serializePublicKeyCredentials.
                    var payload: [String: Any] = ["version": 1]
                    if let key = keyContent, !key.isEmpty { payload["privateKey"] = key }
                    if !passphrase.isEmpty { payload["passphrase"] = passphrase }
                    if payload.count > 1,
                       let data = try? JSONSerialization.data(withJSONObject: payload),
                       let json = String(data: data, encoding: .utf8) {
                        secrets[.publicKeyCredentials] = json
                    }
                }
            }
            store.store(secrets, for: id)

            record.hasStoredPassword = secrets[.password] != nil
            record.hasStoredPublicKeyCredentials = secrets[.publicKeyCredentials] != nil
            record.hasStoredPrivateKey = draft.authMethod == "publickey"
                && record.hasStoredPublicKeyCredentials && !(keyContent ?? "").isEmpty
            record.hasStoredPassphrase = draft.authMethod == "publickey"
                && record.hasStoredPublicKeyCredentials && !passphrase.isEmpty

            store.upsert(record)
            persisted = record
        } else {
            store.deleteSecrets(for: id)
            if var record = existing,
               record.hasStoredPassword || record.hasStoredPassphrase
                || record.hasStoredPrivateKey || record.hasStoredPublicKeyCredentials {
                record.hasStoredPassword = false
                record.hasStoredPassphrase = false
                record.hasStoredPrivateKey = false
                record.hasStoredPublicKeyCredentials = false
                store.upsert(record)
            }
        }

        onConnect(ConnectionRequest(
            record: persisted,
            host: host,
            port: port,
            username: username,
            authMethod: draft.authMethod,
            password: password,
            privateKeySource: draft.privateKeySource,
            privateKeyPath: draft.privateKeySource == "path" ? keyPath : "",
            privateKeyContent: keyContent ?? "",
            passphrase: passphrase,
            compression: draft.compression,
            keepAlive: draft.keepAlive,
            keepAliveInterval: interval,
            serverAliveCountMax: maxCount,
            protocolName: draft.protocolName,
            ftpsEnabled: draft.protocolName == "FTP" && draft.ftpsEnabled))
    }

    /// Reads the Keychain entries of a saved record, including the legacy
    /// `private_key` / `passphrase` kinds and the `public_key_credentials` JSON.
    private func storedSecrets(for record: ConnectionRecord?)
        -> (password: String?, privateKey: String?, passphrase: String?) {
        guard let record else { return (nil, nil, nil) }
        let password = store.secret(.password, for: record.id)
        var privateKey: String?
        var passphrase: String?
        if let raw = store.secret(.publicKeyCredentials, for: record.id),
           let data = raw.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data),
           let object = parsed as? [String: Any] {
            privateKey = object["privateKey"] as? String
            passphrase = object["passphrase"] as? String
        }
        if privateKey?.isEmpty != false { privateKey = store.secret(.privateKey, for: record.id) }
        if passphrase?.isEmpty != false { passphrase = store.secret(.passphrase, for: record.id) }
        return (password, privateKey, passphrase)
    }
}
