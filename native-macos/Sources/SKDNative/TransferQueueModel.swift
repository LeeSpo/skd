import Foundation
import Observation

@MainActor @Observable
package final class TransferQueueModel {
    package private(set) var items: [NativeTransferItem] = []
    private(set) var error: String?
    var expanded = false

    private let queue: NativeTransferQueue
    @ObservationIgnored private var revision: UInt64?
    @ObservationIgnored private var settled: [String: NativeTransferStatus] = [:]
    @ObservationIgnored private var samples: [String: SpeedSample] = [:]
    private(set) var retrying: Set<String> = []

    private struct SpeedSample {
        let bytes: UInt64
        let time: TimeInterval
        let speed: UInt64
    }

    package init(queue: NativeTransferQueue = nativeTransferQueue()) {
        self.queue = queue
    }

    var completedUploads: [NativeTransferItem] {
        items.filter { $0.status == .completed && $0.direction == .upload }
    }

    func poll() async {
        while !Task.isCancelled {
            refresh()
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    package func refresh() {
        let snapshot = queue.snapshot()
        if let revision, snapshot.revision <= revision { return }
        revision = snapshot.revision
        let now = ProcessInfo.processInfo.systemUptime
        var currentSamples: [String: SpeedSample] = [:]
        items = snapshot.items.map { item in
            guard item.status == .transferring else { return item }
            let previous = samples[item.id]
            let sample: SpeedSample
            if let previous, previous.bytes == item.bytesTransferred {
                sample = previous
            } else {
                var speed = item.speed
                if let previous, now > previous.time, item.bytesTransferred > previous.bytes {
                    let rate = Double(item.bytesTransferred - previous.bytes) / (now - previous.time)
                    speed = UInt64(min(rate, Double(UInt64.max / 2)))
                }
                sample = SpeedSample(bytes: item.bytesTransferred, time: now, speed: speed)
            }
            currentSamples[item.id] = sample
            var measured = item
            measured.speed = sample.speed
            return measured
        }
        samples = currentSamples
        // `onItemSettled` in `src/App.tsx:120-130`: only the browser's own
        // transfers toast, and only once they reach a final status.
        let current = Dictionary(snapshot.items.map { ($0.id, $0.status) }, uniquingKeysWith: { _, last in last })
        for item in snapshot.items where item.source == .browser {
            guard let previous = settled[item.id], previous != item.status else { continue }
            switch item.status {
            case .failed:
                ToastCenter.shared.error("Transfer failed: \(item.fileName)", description: item.error)
            case .completed:
                ToastCenter.shared.success(item.direction == .upload ? "Uploaded \(item.fileName)"
                                                                    : "Downloaded \(item.fileName)")
            default: break
            }
        }
        settled = current
    }

    package func cancel(_ id: String) {
        _ = queue.cancel(id: id)
        refresh()
    }

    package func retry(_ id: String, on session: NativeSshSession? = nil) async {
        guard let item = items.first(where: { $0.id == id }),
              item.status == .failed || item.status == .cancelled,
              retrying.insert(id).inserted else { return }
        defer { retrying.remove(id) }
        do {
            if let session { try await queue.bind(connectionId: item.connectionId, session: session) }
            _ = try await queue.retry(id: id)
            error = nil
        } catch {
            self.error = sshMessage(error)
        }
        refresh()
    }

    package func clearCompleted() {
        queue.clearCompleted()
        error = nil
        refresh()
    }

    func report(_ message: String?) { error = message }
}
