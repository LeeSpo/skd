import Foundation

package enum MonitorPanel: String, CaseIterable {
    case overview, processes, disk, gpu, network, latency

    var title: String {
        switch self {
        case .overview: "System Overview"
        case .processes: "Processes"
        case .disk: "Disk Usage"
        case .gpu: "GPU"
        case .network: "Network Usage"
        case .latency: "SSH Latency"
        }
    }

    package var interval: Duration {
        switch self {
        case .overview, .gpu, .network: .seconds(5)
        case .processes, .latency: .seconds(10)
        case .disk: .seconds(60)
        }
    }
}

package enum MonitorSeverity: Equatable {
    case normal, warning, critical

    package init(_ value: Double, temperature: Bool = false) {
        switch value {
        case (temperature ? 85 : 90)...: self = .critical
        case (temperature ? 60 : 50)...: self = .warning
        default: self = .normal
        }
    }
}

/// The caller owns one SwiftUI task per panel. A new task invalidates its
/// predecessor even if UniFFI is still waiting for an SSH response.
@MainActor @Observable
package final class MonitorPoll<Value> {
    package private(set) var value: Value
    private(set) var hasSample = false
    package private(set) var error: String?
    @ObservationIgnored private var generation = 0

    package init(_ initial: Value) {
        value = initial
    }

    package func run<Sample>(active: Bool, every interval: Duration,
                             fetch: () async throws -> Sample,
                             apply: (inout Value, Sample) -> Bool) async {
        // SwiftUI can cancel a task before it gets a chance to enter this method.
        guard !Task.isCancelled else { return }
        generation += 1
        let current = generation
        guard active else { return }

        let clock = ContinuousClock()
        while !Task.isCancelled && current == generation {
            let nextSample = clock.now.advanced(by: interval)
            do {
                let sample = try await fetch()
                guard !Task.isCancelled, current == generation else { return }
                let shouldContinue = apply(&value, sample)
                hasSample = true
                error = nil
                if !shouldContinue { return }
            } catch {
                guard !Task.isCancelled, current == generation else { return }
                self.error = error.localizedDescription
            }
            do {
                try await Task.sleep(for: max(.zero, clock.now.duration(to: nextSample)))
            } catch {
                return
            }
        }
    }

    func run(active: Bool, panel: MonitorPanel, fetch: () async throws -> Value) async {
        await run(active: active, every: panel.interval, fetch: fetch) { value, sample in
            value = sample
            return true
        }
    }
}

package struct MonitorHistory<Value> {
    package struct Sample {
        package let time: Date
        package let value: Value
    }

    package private(set) var samples: [Sample] = []

    package init() {}

    package mutating func append(_ value: Value, time: Date = .now) {
        if samples.count == 60 { samples.removeFirst() }
        samples.append(Sample(time: time, value: value))
    }
}
