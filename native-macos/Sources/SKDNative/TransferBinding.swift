import Foundation
import Observation

// MARK: - Transfers

/// Binds one connection to the shared Rust transfer queue.
///
/// Enqueue and cancel requests are coalesced the way `Pane.scheduleWrites()`
/// coalesces terminal input: a single drain task reads the pending cancels
/// first, then the pending inputs, so a burst of UI actions becomes one
/// `enqueue` call.
@MainActor @Observable
package final class TransferBinding {
    package let connectionId: String
    package let connectionName: String?
    /// The last error a drain hit, so the UI can surface it.
    package private(set) var error: String?
    /// Job state changes from the queue, delivered on the main actor.
    var onEvent: ((NativeTransferItem, NativeTransferOutcome?) -> Void)?

    private let queue: NativeTransferQueue
    @ObservationIgnored private var observer: TransferJobObserver?
    @ObservationIgnored private var pendingInputs: [NativeTransferInput] = []
    @ObservationIgnored private var pendingCancels: Set<String> = []
    @ObservationIgnored private var drainTask: Task<Void, Never>?
    @ObservationIgnored private var closed = false

    package init(connectionId: String, connectionName: String?, session: NativeSshSession,
                 queue: NativeTransferQueue = nativeTransferQueue()) async throws {
        self.connectionId = connectionId
        self.connectionName = connectionName
        self.queue = queue
        try await queue.bind(connectionId: connectionId, session: session)
        observer = TransferJobObserver { [weak self] item, outcome in
            Task { @MainActor in self?.onEvent?(item, outcome) }
        }
    }

    package func enqueue(_ input: NativeTransferInput) {
        guard !closed else { return }
        pendingInputs.append(input)
        schedule()
    }

    package func cancel(_ id: String) {
        guard !closed else { return }
        pendingCancels.insert(id)
        schedule()
    }

    /// Waits for this operation's job independently of the ordinary browser submissions.
    func run(_ input: NativeTransferInput, isCancelled: () -> Bool,
             progress: (NativeTransferItem) -> Void) async throws -> NativeTransferOutcome {
        let (events, continuation) = AsyncStream<(NativeTransferItem, NativeTransferOutcome?)>
            .makeStream()
        let observer = TransferJobObserver { item, outcome in
            continuation.yield((item, outcome))
            if outcome != nil { continuation.finish() }
        }
        let ids = try await queue.enqueue(inputs: [input], events: observer)
        guard let id = ids.first else { throw RemoteSessionError.closed }
        if isCancelled() { _ = queue.cancel(id: id) }
        for await (item, outcome) in events {
            progress(item)
            if let outcome { return outcome }
        }
        throw CancellationError()
    }

    /// Unbinds and cancels the connection's jobs; the queue keeps the history.
    package func close() {
        closed = true
        drainTask?.cancel()
        drainTask = nil
        pendingInputs.removeAll()
        pendingCancels.removeAll()
        observer = nil
        queue.unbind(connectionId: connectionId)
    }

    private func schedule() {
        guard drainTask == nil else { return }
        // Finish submitting accepted UI actions even if the browser detaches.
        drainTask = Task {
            while !closed {
                if !pendingCancels.isEmpty {
                    let ids = pendingCancels
                    pendingCancels.removeAll()
                    for id in ids { _ = queue.cancel(id: id) }
                } else if !pendingInputs.isEmpty {
                    let inputs = pendingInputs
                    pendingInputs.removeAll()
                    do {
                        _ = try await queue.enqueue(inputs: inputs, events: observer)
                    } catch {
                        self.error = sshMessage(error)
                    }
                } else {
                    break
                }
            }
            drainTask = nil
        }
    }
}

/// Bridges queue events to Swift. Callers that update UI route them to the main actor.
final class TransferJobObserver: NativeJobObserver, @unchecked Sendable {
    private let handler: @Sendable (NativeTransferItem, NativeTransferOutcome?) -> Void

    init(_ handler: @escaping @Sendable (NativeTransferItem, NativeTransferOutcome?) -> Void) {
        self.handler = handler
    }

    func event(item: NativeTransferItem, outcome: NativeTransferOutcome?) { handler(item, outcome) }
}
