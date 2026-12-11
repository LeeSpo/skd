import Darwin
import SwiftUI

private struct PortForwardDraft {
    var bookmarkId: String?
    var name = ""
    var localHost = "127.0.0.1"
    var localPort = "8080"
    var remoteHost = "localhost"
    var remotePort = ""
    var autoStart = false

    init() {}

    init(_ bookmark: PortForwardBookmark) {
        bookmarkId = bookmark.id
        name = bookmark.name
        localHost = bookmark.localBindHost
        localPort = String(bookmark.localPort)
        remoteHost = bookmark.remoteHost
        remotePort = String(bookmark.remotePort)
        autoStart = bookmark.autoStart
    }

    func config() throws -> NativeLocalForwardConfig {
        let bind = Self.hostname(localHost)
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        guard inet_pton(AF_INET, bind, &ipv4) == 1 || inet_pton(AF_INET6, bind, &ipv6) == 1 else {
            throw PortForwardError("Enter an IPv4 or IPv6 address for the local listener.")
        }
        guard let localPort = UInt16(localPort.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw PortForwardError("Local port must be between 0 and 65535.")
        }
        let target = Self.hostname(remoteHost)
        guard !target.isEmpty, !target.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            throw PortForwardError("Enter a remote hostname or IP address.")
        }
        guard let remotePort = UInt16(remotePort.trimmingCharacters(in: .whitespacesAndNewlines)),
              remotePort > 0 else {
            throw PortForwardError("Remote port must be between 1 and 65535.")
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return NativeLocalForwardConfig(bookmarkId: bookmarkId, name: name.isEmpty ? nil : name,
                                        localBindHost: bind, localPort: localPort, remoteHost: target,
                                        remotePort: remotePort)
    }

    private static func hostname(_ value: String) -> String {
        let host = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("["), host.hasSuffix("]") { return String(host.dropFirst().dropLast()) }
        return host
    }
}

@MainActor
struct PortForwardDialog: View {
    let session: PortForwardSession
    let store: ConnectionStore
    let colors: ChromeColors
    let onClose: () -> Void

    @State private var draft = PortForwardDraft()
    @State private var error: String?

    private var canSave: Bool { store.connection(id: session.profileId) != nil }
    private var bookmarks: [PortForwardBookmark] {
        store.portForwardBookmarks.filter { $0.connectionProfileId == session.profileId }
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.opacity(0.2).onTapGesture(perform: onClose)
                VStack(spacing: 0) {
                    header
                    Divider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            notices
                            bookmarkList
                            form
                            activeForwards
                        }
                        .padding(18)
                    }
                    .defaultScrollAnchor(.top)
                }
                .frame(width: min(680, geometry.size.width - 32), height: min(650, geometry.size.height - 48))
                .background(colors.unexposedPaletteToken("popover"), in: RoundedRectangle(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: colors.border), lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.28), radius: 20, y: 8)
            }
        }
        .task { await session.poll() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            ChromeIcon.portForwarding.view(size: 19)
                .foregroundStyle(Color(nsColor: colors.primary))
            VStack(alignment: .leading, spacing: 3) {
                Text("Port Forwarding").font(Typography.Token.sheetTitle.font)
                Text(session.name == session.host ? session.host : "\(session.name) · \(session.host)")
                    .font(Typography.Token.dense.font)
                    .foregroundStyle(colors.muted)
                    .lineLimit(1)
            }
            Spacer()
            Button("Done", action: onClose)
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var notices: some View {
        if let error {
            Label(error, systemImage: "exclamationmark.circle")
                .foregroundStyle(Color(nsColor: colors.destructive))
                .fixedSize(horizontal: false, vertical: true)
        }
        ForEach(Array(session.autoStartIssues.enumerated()), id: \.offset) { _, issue in
            Label("Auto-start · \(issue)", systemImage: "exclamationmark.triangle")
                .foregroundStyle(Color(nsColor: colors.destructive))
        }
    }

    @ViewBuilder
    private var bookmarkList: some View {
        if canSave {
            VStack(alignment: .leading, spacing: 8) {
                Text("Bookmarks").font(Typography.Token.bodySemibold.font)
                if bookmarks.isEmpty {
                    Text("No bookmarks for this connection.").foregroundStyle(colors.muted)
                }
                ForEach(bookmarks) { bookmark in
                    let active = session.forwards.contains { $0.bookmarkId == bookmark.id }
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(bookmark.name).font(Typography.Token.bodyMedium.font)
                                if bookmark.autoStart {
                                    Text("Auto-start").foregroundStyle(colors.muted).font(Typography.Token.secondary.font)
                                }
                            }
                            let port = bookmark.localPort == 0 ? "Auto" : String(bookmark.localPort)
                            Text("\(endpoint(bookmark.localBindHost, port)) → \(endpoint(bookmark.remoteHost, String(bookmark.remotePort)))")
                                .font(Typography.Token.secondaryMono.font)
                                .foregroundStyle(colors.muted)
                        }
                        .lineLimit(1)
                        Spacer()
                        Button("Edit") {
                            draft = PortForwardDraft(bookmark)
                            error = nil
                        }
                        Button("Delete", role: .destructive) { delete(bookmark) }
                        Button(active ? "Active" : "Start") { Task { await start(bookmark.config) } }
                            .disabled(active || session.startingBookmarks.contains(bookmark.id))
                    }
                    .buttonStyle(.borderless)
                    .padding(8)
                    .background(colors.selectedRow, in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(draft.bookmarkId == nil ? "New Local Forward" : "Edit Bookmark")
                .font(Typography.Token.bodySemibold.font)
            field("Name", placeholder: "Optional for temporary forwards", value: $draft.name)
            HStack(alignment: .top, spacing: 12) {
                field("Local bind address", placeholder: "127.0.0.1", value: $draft.localHost)
                field("Local port", placeholder: "0 for an automatic port", value: $draft.localPort)
            }
            HStack(alignment: .top, spacing: 12) {
                field("Remote host", placeholder: "localhost", value: $draft.remoteHost)
                field("Remote port", placeholder: "Required", value: $draft.remotePort)
            }
            HStack {
                if canSave {
                    Toggle("Start automatically on connect", isOn: $draft.autoStart)
                } else {
                    Text("Save this SSH connection to keep bookmarks.")
                        .font(Typography.Token.secondary.font).foregroundStyle(colors.muted)
                }
                Spacer()
                if draft.bookmarkId != nil {
                    Button("Cancel Edit") {
                        draft = PortForwardDraft()
                        error = nil
                    }
                }
                if canSave {
                    Button(draft.bookmarkId == nil ? "Save Bookmark" : "Update Bookmark", action: save)
                }
                if draft.bookmarkId == nil {
                    Button("Start", action: startFromForm)
                        .buttonStyle(.borderedProminent)
                        .tint(Color(nsColor: colors.primary))
                        .disabled(session.startingManual)
                }
            }
            .padding(.top, 3)
        }
    }

    private func field(_ title: String, placeholder: String, value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(Typography.Token.secondary.font).foregroundStyle(colors.muted)
            TextField(placeholder, text: value)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(title)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var activeForwards: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Active Forwards").font(Typography.Token.bodySemibold.font)
                Spacer()
                Button("Refresh") { Task { await session.refresh() } }.buttonStyle(.borderless)
            }
            if session.forwards.isEmpty {
                Text("No active local forwards.").foregroundStyle(colors.muted)
            }
            ForEach(session.forwards, id: \.id) { forward in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        if let name = forward.name {
                            Text(name).font(Typography.Token.bodyMedium.font).lineLimit(1)
                        }
                        Text("\(endpoint(forward.localBindHost, String(forward.localPort))) → \(endpoint(forward.remoteHost, String(forward.remotePort)))")
                            .font(Typography.Token.secondaryMono.font)
                            .lineLimit(1)
                            .textSelection(.enabled)
                        Spacer()
                        Button("Test") { Task { await test(forward) } }
                        Button("Stop", role: .destructive) { Task { await stop(forward) } }
                    }
                    .buttonStyle(.borderless)
                    .disabled(session.testingForwards.contains(forward.id) || session.stoppingForwards.contains(forward.id))
                    HStack(spacing: 8) {
                        Text(forward.localStatus == "listening" ? "Listening" : "Listener error")
                        Text(session.testingForwards.contains(forward.id) ? "Checking target…" : targetStatus(forward.targetStatus))
                    }
                    .font(Typography.Token.secondaryMedium.font)
                    .foregroundStyle(colors.muted)
                    if let lastError = forward.lastError {
                        Text(lastError).font(Typography.Token.secondary.font).foregroundStyle(Color(nsColor: colors.destructive))
                    }
                }
                .padding(8)
                .background(colors.selectedRow, in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    private func endpoint(_ host: String, _ port: String) -> String {
        host.contains(":") && !host.hasPrefix("[") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    private func targetStatus(_ status: String) -> String {
        switch status {
        case "checking": "Checking target…"
        case "reachable": "Target reachable"
        case "unreachable": "Target unreachable"
        case "ssh_disconnected": "SSH disconnected"
        default: "Target not checked"
        }
    }

    private func save() {
        do {
            let config = try draft.config()
            guard let name = config.name else { throw PortForwardError("Enter a name for the bookmark.") }
            let bookmark = PortForwardBookmark(id: config.bookmarkId ?? UUID().uuidString,
                                               connectionProfileId: session.profileId, name: name,
                                               localBindHost: config.localBindHost, localPort: config.localPort,
                                               remoteHost: config.remoteHost, remotePort: config.remotePort,
                                               autoStart: draft.autoStart)
            try store.savePortForwardBookmark(bookmark)
            draft = PortForwardDraft()
            error = nil
        } catch {
            self.error = sshMessage(error)
        }
    }

    private func delete(_ bookmark: PortForwardBookmark) {
        do {
            try store.deletePortForwardBookmark(id: bookmark.id)
            if draft.bookmarkId == bookmark.id { draft = PortForwardDraft() }
            error = nil
        } catch {
            self.error = sshMessage(error)
        }
    }

    private func startFromForm() {
        do {
            let config = try draft.config()
            Task { await start(config) }
        } catch {
            self.error = sshMessage(error)
        }
    }

    private func start(_ config: NativeLocalForwardConfig) async {
        error = nil
        do { _ = try await session.start(config) }
        catch { self.error = sshMessage(error) }
    }

    private func test(_ forward: NativeLocalForwardInfo) async {
        error = nil
        do { _ = try await session.test(forward.id) }
        catch { self.error = sshMessage(error) }
    }

    private func stop(_ forward: NativeLocalForwardInfo) async {
        error = nil
        do { try await session.stop(forward.id) }
        catch { self.error = sshMessage(error) }
    }
}
