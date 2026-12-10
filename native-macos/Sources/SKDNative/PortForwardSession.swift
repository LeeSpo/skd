import Foundation
import Observation

package struct PortForwardBookmark: Identifiable, Codable, Equatable, Sendable {
    package let id: String
    package let connectionProfileId: String
    package let name: String
    package let localBindHost: String
    package let localPort: UInt16
    package let remoteHost: String
    package let remotePort: UInt16
    package let autoStart: Bool

    package init(id: String = UUID().uuidString, connectionProfileId: String, name: String,
                 localBindHost: String, localPort: UInt16, remoteHost: String, remotePort: UInt16,
                 autoStart: Bool) {
        self.id = id
        self.connectionProfileId = connectionProfileId
        self.name = name
        self.localBindHost = localBindHost
        self.localPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.autoStart = autoStart
    }

    var config: NativeLocalForwardConfig {
        NativeLocalForwardConfig(bookmarkId: id, name: name, localBindHost: localBindHost,
                                 localPort: localPort, remoteHost: remoteHost, remotePort: remotePort)
    }
}

struct PortForwardError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// One instance per authenticated SSH transport. A reconnect waits for the
/// previous instance to release its local listeners before binding fixed ports.
@MainActor @Observable
package final class PortForwardSession: Identifiable {
    package let id = UUID()
    let profileId: String
    let name: String
    let host: String
    package private(set) var forwards: [NativeLocalForwardInfo] = []
    private(set) var autoStartIssues: [String] = []
    private(set) var startingManual = false
    private(set) var startingBookmarks: Set<String> = []
    private(set) var testingForwards: Set<String> = []
    private(set) var stoppingForwards: Set<String> = []
    private(set) var isOpen = true

    private let connectionId: String
    private let ssh: NativeSshSession
    private let manager = NativePortForwards()
    private let predecessor: Task<Void, Never>?
    @ObservationIgnored private var pendingStarts: [UUID: Task<NativeLocalForwardInfo, Error>] = [:]
    @ObservationIgnored private var cleanup: Task<Void, Never>?
    @ObservationIgnored private var refreshGeneration = 0

    init(connectionId: String, profileId: String, name: String, host: String,
         ssh: NativeSshSession, predecessor: Task<Void, Never>?) {
        self.connectionId = connectionId
        self.profileId = profileId
        self.name = name
        self.host = host
        self.ssh = ssh
        self.predecessor = predecessor
    }

    func poll() async {
        while isOpen && !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    package func refresh() async {
        guard isOpen else { return }
        refreshGeneration += 1
        let generation = refreshGeneration
        let snapshot = await manager.list(connectionId: connectionId)
        guard isOpen, generation == refreshGeneration else { return }
        forwards = snapshot.sorted { ($0.localPort, $0.localBindHost, $0.id) < ($1.localPort, $1.localBindHost, $1.id) }
    }

    package func start(_ config: NativeLocalForwardConfig) async throws -> NativeLocalForwardInfo? {
        guard isOpen else { return nil }
        if let bookmark = config.bookmarkId {
            if let active = forwards.first(where: { $0.bookmarkId == bookmark }) { return active }
            guard startingBookmarks.insert(bookmark).inserted else { return nil }
        } else {
            guard !startingManual else { return nil }
            startingManual = true
        }
        let key = UUID()
        let task = Task { [manager, ssh, connectionId, predecessor] in
            await predecessor?.value
            try Task.checkCancellation()
            return try await manager.start(session: ssh, connectionId: connectionId, config: config)
        }
        pendingStarts[key] = task
        defer {
            pendingStarts[key] = nil
            if let bookmark = config.bookmarkId { startingBookmarks.remove(bookmark) }
            else { startingManual = false }
        }
        do {
            let forward = try await task.value
            guard isOpen else { return nil }
            await refresh()
            return isOpen ? forward : nil
        } catch {
            guard isOpen else { return nil }
            throw error
        }
    }

    func autoStart(_ bookmarks: [PortForwardBookmark]) async {
        for bookmark in bookmarks where bookmark.autoStart && bookmark.connectionProfileId == profileId {
            guard isOpen else { return }
            do {
                if let forward = try await start(bookmark.config), forward.targetStatus != "reachable" {
                    let details = forward.lastError ?? "The target did not respond."
                    autoStartIssues.append("\(bookmark.name): \(details)")
                }
            } catch {
                if isOpen { autoStartIssues.append("\(bookmark.name): \(sshMessage(error))") }
            }
        }
    }

    package func test(_ id: String) async throws -> NativeLocalForwardInfo? {
        guard isOpen, !stoppingForwards.contains(id), testingForwards.insert(id).inserted else { return nil }
        defer { testingForwards.remove(id) }
        let result = try await manager.test(connectionId: connectionId, forwardId: id)
        await refresh()
        return isOpen ? result : nil
    }

    package func stop(_ id: String) async throws {
        guard isOpen, !testingForwards.contains(id), stoppingForwards.insert(id).inserted else { return }
        defer { stoppingForwards.remove(id) }
        try await manager.stop(connectionId: connectionId, forwardId: id)
        await refresh()
    }

    func close() -> Task<Void, Never> {
        if let cleanup { return cleanup }
        isOpen = false
        forwards = []
        let starts = Array(pendingStarts.values)
        for task in starts { task.cancel() }
        let cleanup = Task { [manager, connectionId, predecessor] in
            await manager.stopAll(connectionId: connectionId)
            // A start already across UniFFI can still insert after the first stopAll.
            for task in starts { _ = await task.result }
            await manager.stopAll(connectionId: connectionId)
            await predecessor?.value
        }
        self.cleanup = cleanup
        return cleanup
    }
}
