import Foundation
import Observation

@MainActor @Observable
package final class FilePanelHandle {
    package let browser = FileBrowserModel()
    private(set) var focusRequest = 0

    package func getCurrentPath() -> String { browser.currentPath }
    package func getSelectedEntries() -> [RemoteEntry] { browser.selectedEntries }
    package func refresh() async { await browser.refresh() }
    package func selectAll() { browser.selectAll() }
    package func navigateTo(_ path: String) async { await browser.navigate(to: path) }
    package func focus() { focusRequest += 1 }
}

@MainActor @Observable
package final class DualPaneModel {
    package enum Side: String, Hashable { case local, remote }

    let id: String
    let name: String
    let request: ConnectionRequest
    package let local = FilePanelHandle()
    package let remote = FilePanelHandle()
    let ftpQueue = FtpTransferQueue()
    package private(set) var status: TabStatus = .pending
    private(set) var stage: String?
    private(set) var error: String?
    private(set) var fingerprint: String?
    private(set) var expectedFingerprint: String?
    private(set) var keyboardInteractive: KeyboardInteractiveChallenge?
    var activeSide: Side = .local
    var fileDrag: FilePanelDrag?

    private(set) var ssh: NativeSshSession?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var connectionTask: Task<Void, Never>?
    @ObservationIgnored private var options: NativeSshOptions?

    init(id: String, name: String, request: ConnectionRequest) {
        self.id = id
        self.name = name
        self.request = request
        ftpQueue.onCompletion = { [weak self] item in await self?.refreshAfterTransfers([item]) }
    }

    var isFTP: Bool { request.protocolName == "FTP" }
    var stages: [String] {
        if isFTP {
            return ["resolvingDns", "establishingTcp", "ftpGreeting"]
                + (request.ftpsEnabled ? ["tlsHandshake"] : [])
                + ["authenticating", "settingTransferMode", "connected"]
        }
        return ConnectionAttempt.sshStages.filter { $0 != "requestingPty" && $0 != "connected" }
            + ["openingSftp", "connected"]
    }

    package func panel(_ side: Side) -> FilePanelHandle { side == .local ? local : remote }

    func start(options: NativeSshOptions) {
        disconnect()
        self.options = options
        if !isFTP {
            do {
                ssh = try NativeSshSession(knownHostsDirectory: nil)
            } catch {
                fail(error)
                return
            }
        }
        connect(trusting: false)
    }

    func trustHost() {
        guard fingerprint != nil else { return }
        connect(trusting: true)
    }

    func respond(_ responses: [String]) {
        keyboardInteractive = nil
        do {
            try ssh?.respondKeyboardInteractive(responses: responses)
        } catch {
            disconnect()
            fail(error)
        }
    }

    func disconnect() {
        generation += 1
        connectionTask?.cancel()
        connectionTask = nil
        status = .disconnected
        stage = nil
        error = nil
        fingerprint = nil
        expectedFingerprint = nil
        keyboardInteractive = nil
        fileDrag = nil
        ftpQueue.disconnect()
        let transport = ssh
        ssh = nil
        let adapter = remote.browser.reset()
        if transport != nil || adapter != nil {
            Task {
                await transport?.close()
                await adapter?.close()
            }
        }
    }

    private func connect(trusting: Bool) {
        guard let port = UInt16(exactly: request.port), port > 0 else {
            error = "Enter a port between 1 and 65535."
            status = .disconnected
            return
        }
        let generation = self.generation
        let transport = ssh
        let options = self.options
        status = .connecting
        stage = "resolvingDns"
        error = nil
        fingerprint = nil
        expectedFingerprint = nil
        let observer = PaneStageObserver { [weak self] stage in
            Task { @MainActor in
                guard let self, self.generation == generation, self.status == .connecting,
                      stage != "connected" else { return }
                self.stage = stage
            }
        }
        let keyboard = PaneKeyboardInteractiveObserver { [weak self] name, instructions, prompts in
            Task { @MainActor in
                guard let self, self.generation == generation, self.status == .connecting else { return }
                self.keyboardInteractive = KeyboardInteractiveChallenge(name: name, instructions: instructions, prompts: prompts)
            }
        }
        connectionTask = Task {
            if !local.browser.isAttached { await local.browser.attach(LocalSession()) }
            guard self.generation == generation else { return }
            do {
                let adapter: any FileSystemAdapter
                if let transport, let options {
                    if trusting { try await transport.trustHost() }
                    let target = NativeConnection(host: request.host, port: port, username: request.username, password: "")
                    let result = try await transport.connectFilesWithObserver(
                        request: target, options: options, observer: observer, keyboardInteractive: keyboard)
                    guard self.generation == generation else { return }
                    switch result {
                    case .unknownHost(let fingerprint):
                        self.fingerprint = fingerprint
                        return
                    case .hostKeyChanged(let fingerprint, let expected):
                        self.fingerprint = fingerprint
                        expectedFingerprint = expected
                        return
                    case .connected:
                        stage = "openingSftp"
                        adapter = try await SftpSession(connectionId: id, connectionName: name, ssh: transport)
                    }
                } else {
                    let config = NativeFtpConfig(host: request.host, port: port, username: request.username,
                                                 password: request.password, ftpsEnabled: request.ftpsEnabled,
                                                 anonymous: request.authMethod == "anonymous", tlsVerify: true)
                    adapter = try await FtpSession(connectionId: id, config: config, observer: observer)
                }
                guard self.generation == generation else {
                    await (adapter as? any RemoteSession)?.close()
                    return
                }
                if let ftp = adapter as? FtpSession { ftpQueue.bind(ftp) }
                await remote.browser.attach(adapter, path: isFTP ? "/" : nil)
                guard self.generation == generation else { return }
                status = .connected
                stage = "connected"
            } catch {
                guard self.generation == generation else { return }
                fail(error)
                await transport?.close()
            }
        }
    }

    private func fail(_ failure: Error) {
        status = .disconnected
        error = sshMessage(failure)
        keyboardInteractive = nil
    }

    package func transfer(from side: Side, entries: [RemoteEntry]? = nil) async {
        let files = entries ?? panel(side).getSelectedEntries()
        guard status == .connected, !files.isEmpty else { return }
        if files.contains(where: \.isDirectory) {
            presentDirectoryOperation(direction: side == .local ? .upload : .download, targets: files)
            return
        }
        if side == .local {
            await upload(files.map { URL(fileURLWithPath: $0.path) }, source: .browser)
        } else {
            let target = local.getCurrentPath()
            if isFTP {
                ftpQueue.enqueue(files.map { file in
                    input(direction: .download, file: file, destination: RemotePath.join(target, file.name))
                })
            } else {
                await remote.browser.download(files, into: URL(fileURLWithPath: target, isDirectory: true))
            }
        }
    }

    func upload(_ urls: [URL], source: NativeTransferSource) async {
        guard status == .connected else { return }
        let generation = self.generation
        let destination = remote.getCurrentPath()
        let local = LocalSession()
        var files: [RemoteEntry] = []
        for url in urls where url.isFileURL {
            if let entry = try? await local.stat(url.path) { files.append(entry) }
        }
        guard self.generation == generation, status == .connected else { return }
        if files.isEmpty {
            ToastCenter.shared.warning("Select files or folders to transfer.")
        } else if files.contains(where: \.isDirectory) {
            presentDirectoryOperation(direction: .upload, targets: files, remotePath: destination)
        } else if isFTP {
            ftpQueue.enqueue(files.map { file in
                input(direction: .upload, file: file, destination: RemotePath.join(destination, file.name), source: source)
            })
        } else {
            await remote.browser.upload(urls: files.map { URL(fileURLWithPath: $0.path) },
                                        source: source, destination: destination)
        }
    }

    package func synchronizeDirectories() {
        presentDirectoryOperation(direction: .upload, targets: [])
    }

    private func presentDirectoryOperation(direction: NativeDirection, targets: [RemoteEntry],
                                           remotePath: String? = nil) {
        guard status == .connected, let localSession = local.browser.adapter as? LocalSession else { return }
        remote.browser.presentDirectoryOperation(
            local: localSession, localPath: local.getCurrentPath(), remotePath: remotePath ?? remote.getCurrentPath(),
            direction: direction, targets: targets, ftpQueue: isFTP ? ftpQueue : nil,
            connectionName: name, localBrowser: local.browser)
    }

    private func input(direction: NativeDirection, file: RemoteEntry, destination: String,
                       source: NativeTransferSource = .browser) -> NativeTransferInput {
        NativeTransferInput(id: nil, connectionId: id, connectionName: name, fileName: file.name,
                            direction: direction, sourcePath: file.path, destinationPath: destination,
                            totalBytes: file.size, source: source, ownerId: nil)
    }

    func refreshAfterTransfers(_ completed: [NativeTransferItem]) async {
        let matching = completed.filter { $0.connectionId == id }
        for side in [Side.local, .remote] {
            let direction: NativeDirection = side == .local ? .download : .upload
            let target = panel(side)
            if !target.browser.isLoading && matching.contains(where: {
                $0.direction == direction && RemotePath.parent(of: $0.destinationPath) == target.getCurrentPath()
            }) {
                await target.refresh()
            }
        }
    }
}
