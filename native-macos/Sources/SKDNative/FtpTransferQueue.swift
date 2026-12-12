import Darwin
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
    @ObservationIgnored private var waiters: [String: CheckedContinuation<NativeTransferOutcome, Never>] = [:]

    func bind(_ session: FtpSession) { self.session = session }

    func disconnect() {
        session = nil
        drainTask?.cancel()
        drainTask = nil
        for index in items.indices where items[index].status == .queued || items[index].status == .transferring {
            items[index].status = .cancelled
            settle(items[index])
        }
    }

    func enqueue(_ inputs: [NativeTransferInput]) {
        guard let session, !inputs.isEmpty else { return }
        items += inputs.map { input in
            NativeTransferItem(id: input.id ?? UUID().uuidString, connectionId: input.connectionId,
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

    func run(_ input: NativeTransferInput) async throws -> NativeTransferOutcome {
        guard session != nil, let id = input.id else { throw RemoteSessionError.closed }
        return await withCheckedContinuation { continuation in
            waiters[id] = continuation
            enqueue([input])
        }
    }

    func cancel(_ id: String) {
        guard let index = items.firstIndex(where: { $0.id == id && $0.status == .queued }) else { return }
        items[index].status = .cancelled
        settle(items[index])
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
                if item.source == .sync || item.source == .directory ||
                    (item.source == .finder && item.direction == .download) {
                    bytes = try await stage(item, on: bound)
                } else if item.direction == .upload {
                    bytes = try await bound.upload(localPath: item.sourcePath, remotePath: item.destinationPath)
                } else {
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
            settle(item)
            if item.status == .completed { await onCompletion?(item) }
        }
        if session === bound { drainTask = nil }
    }

    private func stage(_ item: NativeTransferItem, on bound: FtpSession) async throws -> UInt64 {
        let target = item.destinationPath
        let temporary = RemotePath.join(RemotePath.parent(of: target), ".skd-transfer-\(UUID().uuidString)")
        if item.direction == .upload {
            do {
                let bytes = try await bound.upload(localPath: item.sourcePath, remotePath: temporary)
                guard session === bound else { throw RemoteSessionError.closed }
                try await bound.rename(temporary, to: target)
                return bytes
            } catch {
                try? await bound.delete(temporary, isDirectory: false)
                throw error
            }
        }
        let manager = FileManager.default
        guard manager.createFile(atPath: temporary, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? manager.removeItem(atPath: temporary) }
        let modified = try await bound.stat(item.sourcePath).modifiedUnix
        let bytes = try await bound.download(remotePath: item.sourcePath, localPath: temporary)
        guard session === bound else { throw RemoteSessionError.closed }
        var attributes: [FileAttributeKey: Any] = [:]
        if let previous = try? manager.attributesOfItem(atPath: target) {
            guard previous[.type] as? FileAttributeType == .typeRegular else {
                throw DirectoryOperationError.conflict(target)
            }
            attributes[.posixPermissions] = previous[.posixPermissions]
        }
        if let modified { attributes[.modificationDate] = Date(timeIntervalSince1970: Double(modified)) }
        try manager.setAttributes(attributes, ofItemAtPath: temporary)
        guard rename(temporary, target) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return bytes
    }

    private func settle(_ item: NativeTransferItem) {
        waiters.removeValue(forKey: item.id)?.resume(returning: NativeTransferOutcome(
            status: item.status, bytesTransferred: item.status == .completed ? item.bytesTransferred : nil,
            error: item.error))
        guard item.source == .browser else { return }
        switch item.status {
        case .failed:
            ToastCenter.shared.error("Transfer failed: \(item.fileName)", description: item.error)
        case .completed:
            ToastCenter.shared.success(item.direction == .upload ? "Uploaded \(item.fileName)"
                                                                : "Downloaded \(item.fileName)")
        default: break
        }
    }
}
