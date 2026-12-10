import Foundation
import Observation

@MainActor @Observable
final class FtpTransferQueue: TransferQueueDisplaying {
    private(set) var items: [NativeTransferItem] = []
    private(set) var error: String?
    var expanded = false
    let retrying: Set<String> = []
    let supportsLiveTransfers = false
    var onCompletion: ((NativeTransferItem) async -> Void)?

    @ObservationIgnored private var session: FtpSession?
    @ObservationIgnored private var drainTask: Task<Void, Never>?

    func bind(_ session: FtpSession) { self.session = session }

    func disconnect() {
        session = nil
        drainTask?.cancel()
        drainTask = nil
        for index in items.indices where items[index].status == .queued || items[index].status == .transferring {
            items[index].status = .cancelled
        }
    }

    func enqueue(_ inputs: [NativeTransferInput]) {
        guard let session, !inputs.isEmpty else { return }
        items += inputs.map { input in
            NativeTransferItem(id: UUID().uuidString, connectionId: input.connectionId,
                               connectionName: input.connectionName, fileName: input.fileName,
                               direction: input.direction, sourcePath: input.sourcePath,
                               destinationPath: input.destinationPath, source: input.source,
                               ownerId: input.ownerId, status: .queued, bytesTransferred: 0,
                               totalBytes: input.totalBytes, progress: 0, speed: 0, error: nil,
                               startedAt: nil, completedAt: nil)
        }
        guard drainTask == nil else { return }
        drainTask = Task { await drain(session) }
    }

    func cancel(_ id: String) {
        guard let index = items.firstIndex(where: { $0.id == id && $0.status == .queued }) else { return }
        items[index].status = .cancelled
    }

    func retry(_ item: NativeTransferItem) {
        guard session != nil else {
            error = "Reconnect to FTP before retrying."
            return
        }
        guard items.contains(where: { $0.id == item.id && ($0.status == .failed || $0.status == .cancelled) }) else { return }
        error = nil
        enqueue([NativeTransferInput(id: nil, connectionId: item.connectionId, connectionName: item.connectionName,
                                     fileName: item.fileName, direction: item.direction, sourcePath: item.sourcePath,
                                     destinationPath: item.destinationPath, totalBytes: item.totalBytes,
                                     source: item.source, ownerId: item.ownerId)])
    }

    func clearCompleted() {
        items.removeAll { $0.status != .queued && $0.status != .transferring }
        error = nil
    }

    func report(_ message: String?) { error = message }

    private func drain(_ bound: FtpSession) async {
        while session === bound, let index = items.firstIndex(where: { $0.status == .queued }) {
            var item = items[index]
            item.status = .transferring
            items[index] = item
            do {
                let bytes: UInt64
                switch item.direction {
                case .upload:
                    bytes = try await bound.upload(localPath: item.sourcePath, remotePath: item.destinationPath)
                case .download:
                    bytes = try await bound.download(remotePath: item.sourcePath, localPath: item.destinationPath)
                }
                item.status = .completed
                item.bytesTransferred = bytes
                item.totalBytes = bytes
                item.progress = 100
            } catch {
                item.status = .failed
                item.error = sshMessage(error)
            }
            guard session === bound else { return }
            if let index = items.firstIndex(where: { $0.id == item.id }) {
                items[index] = item
            }
            if item.status == .completed { await onCompletion?(item) }
        }
        if session === bound { drainTask = nil }
    }
}
