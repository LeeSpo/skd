import AppKit
import Observation
import SwiftTerm
import SwiftUI

@MainActor @Observable
package final class Pane {
    let id = UUID()
    package let terminal = TerminalView(frame: .zero, font: NSFont(name: "Menlo", size: 14))
    private(set) var status = "New SSH connection"
    private(set) var connected = false
    private(set) var busy = false
    private(set) var fingerprint: String?
    var host = ""
    var port = "22"
    var username = ""
    var password = ""
    var formFocusRequest = 0
    var sessionLabel: String { host.isEmpty ? "SSH" : host }

    var onConnect: (() -> Void)?
    private var bridge: NativeSshSession?
    private var connectionTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?
    private var input = Data()
    private var resize: GridSize?
    private let delegate = PaneTerminalDelegate()

    init() {
        delegate.pane = self
        terminal.terminalDelegate = delegate
        terminal.changeScrollback(10_000)
    }

    private var gridSize: GridSize {
        let size = terminal.terminalDimensions
        return GridSize(columns: size.cols, rows: size.rows)
    }

    func start(trusting: Bool = false) {
        guard !busy, !connected else { return }
        guard let port = UInt16(port), port > 0 else {
            status = "Enter a port between 1 and 65535."
            return
        }
        do {
            let session = try trusting ? bridge ?? NativeSshSession(knownHostsDirectory: nil) : NativeSshSession(knownHostsDirectory: nil)
            bridge = session
            busy = true
            fingerprint = nil
            status = "Connecting…"
            let request = NativeConnection(
                host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                port: port, username: username, password: password)
            let size = gridSize
            connectionTask = Task { [weak self] in
                do {
                    if trusting { try await session.trustHost() }
                    switch try await session.connect(request: request, columns: size.columns, rows: size.rows) {
                    case .unknownHost(let hash):
                        guard let self, bridge === session else { return }
                        busy = false
                        fingerprint = hash
                        status = "Verify this server’s SSH host key."
                    case .connected:
                        guard self?.didConnect(session, previousSize: size) == true else {
                            await session.close()
                            return
                        }
                        while let bytes = await session.read() {
                            guard let self, bridge === session else { break }
                            terminal.feed(byteArray: Array(bytes)[...])
                            await Task.yield()
                        }
                        self?.finish(session, message: "SSH session closed.")
                    }
                } catch {
                    self?.finish(session, message: sshMessage(error))
                }
            }
        } catch {
            status = sshMessage(error)
        }
    }

    private func didConnect(_ session: NativeSshSession, previousSize: GridSize) -> Bool {
        guard bridge === session else { return false }
        busy = false
        connected = true
        password = ""
        status = "Connected"
        onConnect?()
        let size = gridSize
        if size != previousSize { resized(size) }
        return true
    }

    private func finish(_ session: NativeSshSession, message: String) {
        guard bridge === session else { return }
        disconnect(message: message)
    }

    func disconnect(message: String = "Disconnected") {
        let session = bridge
        bridge = nil
        connectionTask?.cancel()
        connectionTask = nil
        sendTask?.cancel()
        sendTask = nil
        input.removeAll()
        resize = nil
        busy = false
        connected = false
        fingerprint = nil
        password = ""
        status = message
        if let session { Task { await session.close() } }
    }

    func enqueue(_ bytes: ArraySlice<UInt8>) {
        guard connected else { return }
        if bytes.count > 1024 * 1024 - input.count {
            disconnect(message: "Terminal input queue is full. Reconnect to continue.")
            return
        }
        input.append(contentsOf: bytes)
        scheduleWrites()
    }

    func resized(_ size: GridSize) {
        guard connected else { return }
        resize = size
        scheduleWrites()
    }

    private func scheduleWrites() {
        guard sendTask == nil, let session = bridge else { return }
        sendTask = Task { [weak self] in
            while let self, bridge === session {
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

@MainActor
private final class PaneTerminalDelegate: TerminalViewDelegate {
    weak var pane: Pane?

    func send(source: TerminalView, data: ArraySlice<UInt8>) { pane?.enqueue(data) }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        pane?.resized(GridSize(columns: newCols, rows: newRows))
    }
    func setTerminalTitle(source: TerminalView, title: String) {}
    func scrolled(source: TerminalView, position: Double) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func clipboardCopy(source: TerminalView, content: Data) {}
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {}
}
