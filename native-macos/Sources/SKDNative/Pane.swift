import AppKit
import Observation
import os
import SwiftTerm
import SwiftUI

/// Wraps the SSH and local PTY sessions so input, resize and output share one path.
private enum Session: Sendable {
    case ssh(NativeSshSession)
    case local(NativeLocalSession)

    var identity: ObjectIdentifier {
        switch self {
        case .ssh(let session): return ObjectIdentifier(session)
        case .local(let session): return ObjectIdentifier(session)
        }
    }

    func read() async -> Data? {
        switch self {
        case .ssh(let session): return await session.read()
        case .local(let session): return await session.read()
        }
    }

    func write(bytes: Data) async throws {
        switch self {
        case .ssh(let session): return try await session.write(bytes: bytes)
        case .local(let session): return try await session.write(bytes: bytes)
        }
    }

    func resize(columns: UInt32, rows: UInt32) async throws {
        switch self {
        case .ssh(let session): return try await session.resize(columns: columns, rows: rows)
        case .local(let session): return try await session.resize(columns: columns, rows: rows)
        }
    }

    func close() async {
        switch self {
        case .ssh(let session): return await session.close()
        case .local(let session): return session.close()
        }
    }
}

@MainActor @Observable
package final class Pane {
    package enum Kind: Equatable { case ssh, local }

    let id = UUID()
    package let terminal = TerminalContextMenuView(frame: .zero, font: NSFont(name: "Menlo", size: 14))
    private(set) var status = "New SSH connection"
    private(set) var connected = false
    private(set) var busy = false
    package var isCommandRunning: Bool { commandState?.withLock { $0 } ?? false }
    @ObservationIgnored private var commandState: OSAllocatedUnfairLock<Bool>?
    @ObservationIgnored private var commandObservation: TerminalOscObservation?
    package private(set) var fingerprint: String?
    /// The fingerprint of the saved key when the server presented a different one.
    private(set) var expectedFingerprint: String?
    /// The keyboard-interactive challenge the bridge is waiting on, if any.
    package private(set) var keyboardInteractive: KeyboardInteractiveChallenge?
    package private(set) var kind: Kind = .ssh
    /// `ConnectStage::as_str()` of the stage the bridge last reported.
    package private(set) var connectStage: String?
    /// The SSH session the terminal authenticated, so the file browser opens an
    /// SFTP channel on it instead of connecting a second time.
    package var sshSession: NativeSshSession? {
        if case .ssh(let session)? = bridge { return session }
        return nil
    }
    package let logMonitor = LogMonitorModel()
    /// The working directory the shell reported through OSC 7 or local shell integration.
    package private(set) var currentDirectory: String?

    /// OSC 7 carries a `file://host/path` URL, though some shells send a bare
    /// path; anything else is not a directory the browser can open.
    func reportCurrentDirectory(_ directory: String?) {
        guard let directory, !directory.isEmpty else {
            currentDirectory = nil
            return
        }
        if directory.hasPrefix("file://") {
            let path = URL(string: directory)?.path
            currentDirectory = path?.hasPrefix("/") == true ? path : nil
        } else {
            currentDirectory = directory.hasPrefix("/") ? directory : nil
        }
    }
    /// The authentication the session was started with, so trusting a host key
    /// and reconnecting reuse it instead of falling back to a password.
    package var auth: NativeAuthMethod?
    var host = ""
    var port = "22"
    var username = ""
    var password = ""
    var formFocusRequest = 0
    var sessionLabel: String {
        switch kind {
        case .local: return "Local"
        case .ssh: return host.isEmpty ? "SSH" : host
        }
    }

    var onConnect: (() -> Void)?
    var onDisconnect: (() -> Void)?
    /// Lets the workspace restart a session whose credentials the pane no longer holds.
    var onReconnect: (() -> Void)?
    private(set) var portForwards: PortForwardSession?
    @ObservationIgnored private var portForwardCleanup: Task<Void, Never>?
    private var bridge: Session?
    /// Invalidates a local start whose session is still being created when the pane is torn down.
    private var startToken: UUID?
    /// The folder a local shell starts in, so a reconnect reopens the same one.
    private var localDirectory: String?

    /// Prefer the live directory, falling back to the startup folder or the
    /// default home directory if the reported path is missing or was deleted.
    var localDirectoryForSplit: String? {
        for directory in [currentDirectory, localDirectory].compactMap({ $0 }) {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue {
                return directory
            }
        }
        return nil
    }
    private var connectionTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?
    /// Whether a session that ends on its own restarts; the workspace copies the
    /// auto-reconnect setting here before the session starts.
    var autoReconnect = true
    /// Retry drops only after the session has connected.
    private var hasEverConnected = false
    /// `autoReconnectAfterDropRef` there; reset by every successful connect.
    private var autoReconnectAttempt = 0
    private var reconnectTask: Task<Void, Never>?
    private static let maxAutoReconnectAttempts = 5
    private var input = Data()
    private var resize: GridSize?
    @ObservationIgnored private var pendingResize: GridSize?
    @ObservationIgnored private var lastSentSize: GridSize?
    @ObservationIgnored private var resizeDebounceTask: Task<Void, Never>?
    private let delegate: PaneTerminalDelegate
    @ObservationIgnored private var clipboardObservation: TerminalOscObservation?

    package init(terminalPasteboard: NSPasteboard = .general) {
        delegate = PaneTerminalDelegate(pasteboard: terminalPasteboard)
        terminal.pane = self
        delegate.pane = self
        terminal.terminalDelegate = delegate
        terminal.linkHighlightMode = .hover
        // SwiftTerm's clipboard delegate receives only decoded bytes. Observe
        // the original OSC 52 parameters so we can honor the target selection.
        clipboardObservation = terminal.observeOscEvents(codes: [52]) { [weak delegate] event in
            let payload = event.payload
            guard let separator = payload.firstIndex(of: UInt8(ascii: ";")),
                  payload[..<separator].allSatisfy({ "cps".utf8.contains($0) }),
                  let bytes = Data(base64Encoded: Data(payload[(separator + 1)...])),
                  let text = String(data: bytes, encoding: .utf8) else { return }
            DispatchQueue.main.async { delegate?.copyTerminalText(text) }
        }
        terminal.changeScrollback(10_000)
    }

    private var gridSize: GridSize {
        let size = terminal.terminalDimensions
        return GridSize(columns: size.cols, rows: size.rows)
    }

    private func isCurrent(_ session: Session) -> Bool { bridge?.identity == session.identity }

    func start(trusting: Bool = false) {
        start(auth: auth ?? .password(password: password), trusting: trusting)
    }

    /// Connects with the authentication material chosen in the connection dialog.
    package func start(auth: NativeAuthMethod, hostKeyVerification: Bool = true,
                       timeoutSeconds: UInt64 = 20, keepAliveSeconds: UInt64 = 60,
                       trusting: Bool = false) {
        guard !busy, !connected else { return }
        guard let port = UInt16(port), port > 0 else {
            status = "Enter a port between 1 and 65535."
            return
        }
        do {
            var pending: NativeSshSession?
            if case .ssh(let existing)? = bridge { pending = existing }
            let native = try trusting ? pending ?? NativeSshSession(knownHostsDirectory: nil) : NativeSshSession(knownHostsDirectory: nil)
            let session = Session.ssh(native)
            bridge = session
            busy = true
            fingerprint = nil
            expectedFingerprint = nil
            keyboardInteractive = nil
            connectStage = nil
            status = "Connecting…"
            let request = NativeConnection(
                host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                port: port, username: username, password: "")
            let options = NativeSshOptions(timeoutSeconds: timeoutSeconds, keepAliveSeconds: keepAliveSeconds,
                                           authMethod: auth, hostKeyVerification: hostKeyVerification)
            let identity = session.identity
            let observer = PaneStageObserver { [weak self] stage in
                Task { @MainActor in
                    guard let self, self.bridge?.identity == identity else { return }
                    self.connectStage = stage
                }
            }
            let interactive = PaneKeyboardInteractiveObserver { [weak self] name, instructions, prompts in
                Task { @MainActor in
                    guard let self, self.bridge?.identity == identity, self.busy else { return }
                    self.keyboardInteractive = KeyboardInteractiveChallenge(
                        name: name, instructions: instructions, prompts: prompts)
                }
            }
            let size = gridSize
            connectionTask = Task { [weak self] in
                do {
                    if trusting { try await native.trustHost() }
                    switch try await native.connectWithObserver(request: request, columns: size.columns,
                                                                rows: size.rows, options: options,
                                                                observer: observer,
                                                                keyboardInteractive: interactive) {
                    case .unknownHost(let hash):
                        guard let self, isCurrent(session) else { return }
                        busy = false
                        fingerprint = hash
                        status = "Verify this server’s SSH host key."
                    case .hostKeyChanged(let hash, let expected):
                        guard let self, isCurrent(session) else { return }
                        busy = false
                        fingerprint = hash
                        expectedFingerprint = expected
                        status = "The SSH host key has changed."
                    case .connected:
                        guard self?.didConnect(session, previousSize: size) == true else {
                            await session.close()
                            return
                        }
                        await self?.pump(session, closed: "SSH session closed.")
                    }
                } catch {
                    self?.finish(session, message: sshMessage(error))
                }
            }
        } catch {
            status = sshMessage(error)
        }
    }

    /// Starts a local PTY. A folder opened through macOS becomes the working directory.
    package func startLocal(initialDirectory: String? = nil) {
        guard !busy, !connected else { return }
        busy = true
        fingerprint = nil
        status = "Connecting…"
        localDirectory = initialDirectory
        let size = gridSize
        let token = UUID()
        startToken = token
        connectionTask = Task { [weak self] in
            do {
                let session = Session.local(
                    try await startNativeLocalSession(columns: size.columns, rows: size.rows,
                                                      initialDirectory: initialDirectory))
                guard let self, startToken == token, !Task.isCancelled else {
                    await session.close()
                    return
                }
                startToken = nil
                bridge = session
                guard didConnect(session, previousSize: size) else {
                    await session.close()
                    return
                }
                await pump(session, closed: "Local shell closed.")
            } catch {
                guard let self, startToken == token else { return }
                startToken = nil
                busy = false
                status = sshMessage(error)
            }
        }
    }

    private func didConnect(_ session: Session, previousSize: GridSize) -> Bool {
        guard isCurrent(session) else { return false }
        observeShellIntegration(in: session)
        busy = false
        connected = true
        hasEverConnected = true
        autoReconnectAttempt = 0
        switch session {
        case .ssh:
            kind = .ssh
            password = ""
        case .local:
            kind = .local
        }
        status = "Connected"
        onConnect?()
        lastSentSize = previousSize
        let size = gridSize
        if size != previousSize { resized(size, immediate: true) }
        return true
    }

    private func observeShellIntegration(in session: Session) {
        // SwiftTerm delivers OSC events in order off the main actor. Each session
        // gets its own state so late events cannot affect a replacement session.
        let state = OSAllocatedUnfairLock(initialState: false)
        commandState = state
        commandObservation = terminal.observeOscEvents(codes: [633]) { [weak self] event in
            let payload = String(decoding: event.payload, as: UTF8.self)
            switch payload {
            case "C": state.withLock { $0 = true }
            case "A", "D": state.withLock { $0 = false }
            case _ where payload.hasPrefix("D;"):
                let status = payload.dropFirst(2)
                if !status.isEmpty, !status.contains(";") { state.withLock { $0 = false } }
            case _ where payload.hasPrefix("P;Cwd="):
                // Local zsh/bash integration reports Cwd using OSC 633, not OSC 7.
                guard case .local = session, let path = Self.decodeShellDirectory(payload.dropFirst(6)) else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, isCurrent(session) else { return }
                    currentDirectory = path
                }
            default: break
            }
        }
    }

    /// OSC 633 escapes literal backslashes and represents escaped bytes as `\xHH`.
    private nonisolated static func decodeShellDirectory(_ value: Substring) -> String? {
        var bytes = value.utf8.makeIterator()
        var path: [UInt8] = []
        while let byte = bytes.next() {
            if byte != UInt8(ascii: "\\") {
                path.append(byte)
                continue
            }
            switch bytes.next() {
            case UInt8(ascii: "\\"): path.append(byte)
            case UInt8(ascii: "x"):
                guard let high = bytes.next(), let low = bytes.next(),
                      let decoded = UInt8(String(decoding: [high, low], as: UTF8.self), radix: 16) else { return nil }
                path.append(decoded)
            default: return nil
            }
        }
        guard path.first == UInt8(ascii: "/"), path.allSatisfy({ $0 >= 32 && $0 != 127 }) else { return nil }
        return String(bytes: path, encoding: .utf8)
    }

    func preparePortForwards(connectionId: String, profileId: String, name: String,
                             autoStart bookmarks: [PortForwardBookmark]) {
        guard connected, let ssh = sshSession, portForwards == nil else { return }
        let forwards = PortForwardSession(connectionId: connectionId, profileId: profileId, name: name,
                                          host: host, ssh: ssh, predecessor: portForwardCleanup)
        portForwards = forwards
        portForwardCleanup = nil
        if !bookmarks.isEmpty { Task { await forwards.autoStart(bookmarks) } }
    }

    /// Feeds session output into the terminal until the session ends or the pane moves on.
    private func pump(_ session: Session, closed message: String) async {
        while let bytes = await session.read() {
            guard isCurrent(session) else { break }
            terminal.feed(byteArray: Array(bytes)[...])
            await Task.yield()
        }
        finish(session, message: message)
    }

    private func finish(_ session: Session, message: String) {
        guard isCurrent(session) else { return }
        scheduleAutoReconnect(message: message)
    }

    /// Retries a dropped live session with exponential backoff when auto-reconnect is enabled.
    private func scheduleAutoReconnect(message: String) {
        let wasConnected = hasEverConnected
        hasEverConnected = false
        disconnect(message: message)
        guard wasConnected else { return }
        guard autoReconnect else {
            writeNotice("Connection lost. Auto-reconnect is off. Use right-click → Reconnect.", code: 31)
            return
        }
        let attempt = autoReconnectAttempt
        guard attempt < Self.maxAutoReconnectAttempts else {
            writeNotice("Connection lost. Reconnection failed after \(Self.maxAutoReconnectAttempts) attempts. Use right-click → Reconnect to retry.", code: 31)
            return
        }
        let delay = min(2 * pow(2, Double(attempt)), 30)
        autoReconnectAttempt = attempt + 1
        writeNotice("Connection lost. Reconnecting in \(Int(delay.rounded()))s (attempt \(attempt + 1)/\(Self.maxAutoReconnectAttempts))…", code: 33)
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            onReconnect?()
        }
    }

    private func writeNotice(_ text: String, code: Int) {
        terminal.feed(byteArray: Array("\r\n\u{1b}[\(code)m[\(text)]\u{1b}[0m\r\n".utf8)[...])
    }

    /// Answers the keyboard-interactive challenge the bridge is waiting on.
    package func respondKeyboardInteractive(_ responses: [String]) {
        keyboardInteractive = nil
        guard case .ssh(let native)? = bridge else { return }
        do {
            try native.respondKeyboardInteractive(responses: responses)
        } catch {
            status = sshMessage(error)
        }
    }

    package func disconnect(message: String = "Disconnected") {
        closeSearch()
        logMonitor.disconnected()
        if let portForwards {
            portForwardCleanup = portForwards.close()
            self.portForwards = nil
        }
        let session = bridge
        bridge = nil
        commandObservation = nil
        commandState = nil
        startToken = nil
        connectionTask?.cancel()
        connectionTask = nil
        sendTask?.cancel()
        sendTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        resizeDebounceTask?.cancel()
        resizeDebounceTask = nil
        input.removeAll()
        resize = nil
        pendingResize = nil
        lastSentSize = nil
        busy = false
        connected = false
        fingerprint = nil
        expectedFingerprint = nil
        keyboardInteractive = nil
        password = ""
        currentDirectory = nil
        status = message
        onDisconnect?()
        if let session { Task { await session.close() } }
    }

    func clearScreen() {
        terminal.feed(byteArray: Array("\u{1b}[2J\u{1b}[H".utf8)[...])
    }

    func copyTerminalLink(_ link: String) {
        if delegate.copyTerminalText(link) {
            ToastCenter.shared.success("Link copied to clipboard", id: "terminal-link-copied")
        }
    }

    // MARK: - OS file drops

    /// Whether an OS file drag hovers the terminal, so the chrome draws the ring.
    package var isFileDragOver = false

    /// Inserts shell-escaped absolute paths at the cursor for a Finder drop.
    package func insertDroppedPaths(_ paths: [String]) {
        guard connected else { return }
        let text = formatPathsForShell(paths)
        guard !text.isEmpty else { return }
        terminal.window?.makeFirstResponder(terminal)
        // `term.paste()` there: the same path as a clipboard paste, so the text
        // is bracketed when the running program asked for it.
        terminal.pasteText(text)
    }

    // MARK: - Search

    @ObservationIgnored weak var searchBar: TerminalSearchHost?
    @ObservationIgnored private(set) var openingSearch = false
    package var searchVisible: Bool { searchBar?.isHidden == false }

    package func showSearch() {
        guard terminal.window != nil else { return }
        if searchVisible {
            searchBar?.focusSearchField()
            return
        }
        openingSearch = true
        defer { openingSearch = false }
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        terminal.performTextFinderAction(item)
    }

    package func closeSearch() {
        if searchVisible { searchBar?.close() }
    }

    /// The term the search addon keeps, so F3 and the context menu repeat it
    /// when the bar passes an empty query.
    @ObservationIgnored private var lastSearchQuery = ""

    package func findNext(query: String, caseSensitive: Bool, regex: Bool) {
        find(query, caseSensitive: caseSensitive, regex: regex, forward: true)
    }

    package func findPrevious(query: String, caseSensitive: Bool, regex: Bool) {
        find(query, caseSensitive: caseSensitive, regex: regex, forward: false)
    }

    /// Drops the highlights and the selection; the last query stays, so F3 with
    /// the bar hidden still repeats it.
    package func clearSearch() {
        terminal.clearSearch()
    }

    private func find(_ query: String, caseSensitive: Bool, regex: Bool, forward: Bool) {
        let term = query.isEmpty ? lastSearchQuery : query
        guard !term.isEmpty else { return }
        lastSearchQuery = term
        let options = SearchOptions(caseSensitive: caseSensitive, regex: regex)
        if forward {
            terminal.findNext(term, options: options)
        } else {
            terminal.findPrevious(term, options: options)
        }
    }

    /// Starts a fresh session in the same tab using the pane’s credentials.
    func reconnect() {
        guard !busy else { return }
        // A local shell restarts here; delegating would bounce straight back
        // through `Workspace.reconnectTab`, which calls this again.
        if kind == .local {
            disconnect(message: "Reconnecting…")
            clearScreen()
            startLocal(initialDirectory: localDirectory)
            return
        }
        if let onReconnect {
            onReconnect()
            return
        }
        let password = self.password
        disconnect(message: "Reconnecting…")
        self.password = password
        clearScreen()
        start()
    }

    func enqueue(_ bytes: ArraySlice<UInt8>) {
        guard connected else { return }
        if pendingResize != nil { flushPendingResize() }
        if bytes.count > 1024 * 1024 - input.count {
            disconnect(message: "Terminal input queue is full. Reconnect to continue.")
            return
        }
        input.append(contentsOf: bytes)
        scheduleWrites()
    }

    /// Coalesces rapid resize notifications during window and divider drags so the
    /// remote or local shell does not redraw and flood output on every pixel step.
    func resized(_ size: GridSize, immediate: Bool = false) {
        guard connected else { return }
        resizeDebounceTask?.cancel()
        resizeDebounceTask = nil
        if size == lastSentSize {
            pendingResize = nil
            return
        }
        pendingResize = size
        if immediate {
            flushPendingResize()
            return
        }
        resizeDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            self?.flushPendingResize()
        }
    }

    func flushPendingResize() {
        resizeDebounceTask?.cancel()
        resizeDebounceTask = nil
        guard connected, let size = pendingResize else { return }
        pendingResize = nil
        guard size != lastSentSize else { return }
        lastSentSize = size
        resize = size
        scheduleWrites()
    }

    private func scheduleWrites() {
        guard sendTask == nil, let session = bridge else { return }
        sendTask = Task { [weak self] in
            while let self, isCurrent(session) {
                do {
                    if let size = resize {
                        resize = nil
                        try await session.resize(columns: size.columns, rows: size.rows)
                    } else if !input.isEmpty {
                        let bytes = input
                        input = Data()
                        try await session.write(bytes: bytes)
                    } else {
                        sendTask = nil
                        return
                    }
                } catch {
                    finish(session, message: sshMessage(error))
                    return
                }
            }
        }
    }
}

struct GridSize: Equatable {
    let columns: UInt32
    let rows: UInt32

    init(columns: Int, rows: Int) {
        self.columns = UInt32(clamping: max(1, columns))
        self.rows = UInt32(clamping: max(1, rows))
    }
}

package func sshMessage(_ error: Error) -> String {
    switch error {
    case NativeSshError.Failed(let message): message
    case NativeSshError.Closed: "The SSH session has closed."
    default: error.localizedDescription
    }
}

/// Forwards the bridge's connection stages onto the main actor.
final class PaneStageObserver: NativeConnectObserver, @unchecked Sendable {
    private let handler: @Sendable (String) -> Void

    init(_ handler: @escaping @Sendable (String) -> Void) {
        self.handler = handler
    }

    func stage(stage: String) { handler(stage) }
}

/// One keyboard-interactive round the server asked for.
package struct KeyboardInteractiveChallenge: Identifiable {
    package let id = UUID()
    package let name: String
    package let instructions: String
    package let prompts: [NativeKeyboardInteractivePrompt]
}

/// Forwards keyboard-interactive challenges onto the main actor. The answers go
/// back through `Pane.respondKeyboardInteractive`.
final class PaneKeyboardInteractiveObserver: NativeKeyboardInteractiveObserver,
                                                     @unchecked Sendable {
    private let handler: @Sendable (String, String, [NativeKeyboardInteractivePrompt]) -> Void

    init(_ handler: @escaping @Sendable (String, String, [NativeKeyboardInteractivePrompt]) -> Void) {
        self.handler = handler
    }

    func challenge(name: String, instructions: String, prompts: [NativeKeyboardInteractivePrompt]) {
        handler(name, instructions, prompts)
    }
}

@MainActor
private final class PaneTerminalDelegate: TerminalViewDelegate {
    weak var pane: Pane?
    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard) {
        self.pasteboard = pasteboard
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) { pane?.enqueue(data) }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        pane?.resized(GridSize(columns: newCols, rows: newRows))
    }
    func setTerminalTitle(source: TerminalView, title: String) {}
    func scrolled(source: TerminalView, position: Double) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        pane?.reportCurrentDirectory(directory)
    }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    /// Keep local clipboard contents private when handling OSC 52 queries.
    func clipboardRead(source: TerminalView) -> Data? { nil }

    @discardableResult
    func copyTerminalText(_ text: String) -> Bool {
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            ToastCenter.shared.error("Failed to copy to clipboard", id: "terminal-clipboard-write")
            return false
        }
        return true
    }

    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        guard isTerminalWebLink(request.link) else { return }
        request.openDefault()
    }
}

func isTerminalWebLink(_ link: String) -> Bool {
    guard let scheme = URL(string: link)?.scheme?.lowercased() else { return false }
    return scheme == "http" || scheme == "https"
}
