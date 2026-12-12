import Darwin
import Foundation
import Observation

/// Why a file operation was refused.
package enum RemoteSessionError: LocalizedError {
    case closed
    case stale
    case notFound(String)

    package var errorDescription: String? {
        switch self {
        case .closed: "The file session has closed."
        case .stale: "The file session changed while the operation was running."
        case .notFound(let path): "No such file: \(path)."
        }
    }
}

/// A file session that outlives focus changes, unlike `Pane`, which owns a
/// terminal view.
///
/// `generation` is the stale token: every operation captures it before awaiting
/// and refuses a result that came back after a `close()`, the way `Pane`
/// compares `Session.identity` in `isCurrent(_:)`.
@MainActor
package protocol RemoteSession: AnyObject, Sendable {
    var identity: ObjectIdentifier { get }
    var generation: Int { get }
    func close() async
}

extension RemoteSession {
    package var identity: ObjectIdentifier { ObjectIdentifier(self) }
}

/// What an adapter can do, so menus and columns gate on the capability instead
/// of on `isLocal`.
package struct AdapterCapabilities: Equatable, Sendable {
    package var move = false
    package var createFile = false
    package var copy = false
    package var owner = false
    package var permissions = false
    package var transfer = false

    package init(move: Bool = false, createFile: Bool = false, copy: Bool = false,
                 owner: Bool = false, permissions: Bool = false, transfer: Bool = false) {
        self.move = move
        self.createFile = createFile
        self.copy = copy
        self.owner = owner
        self.permissions = permissions
        self.transfer = transfer
    }
}

package struct RemoteEntry: Equatable, Sendable, Identifiable {
    package let path: String
    package let name: String
    package let size: UInt64
    package let modifiedUnix: Int64?
    package let permissions: String?
    package let owner: String?
    package let isDirectory: Bool
    package let isSymlink: Bool

    package var id: String { path }

    package init(path: String, name: String, size: UInt64, modifiedUnix: Int64?,
                 permissions: String?, owner: String?, isDirectory: Bool, isSymlink: Bool) {
        self.path = path
        self.name = name
        self.size = size
        self.modifiedUnix = modifiedUnix
        self.permissions = permissions
        self.owner = owner
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
    }
}

package struct RecursiveEntry: Equatable, Sendable {
    package let relativePath: String
    package let size: UInt64
    package let modifiedUnix: Int64?
    package let isDirectory: Bool

    package init(relativePath: String, size: UInt64, modifiedUnix: Int64?, isDirectory: Bool) {
        self.relativePath = relativePath
        self.size = size
        self.modifiedUnix = modifiedUnix
        self.isDirectory = isDirectory
    }
}

@MainActor
package protocol FileSystemAdapter: AnyObject, Sendable {
    var capabilities: AdapterCapabilities { get }
    func list(_ path: String) async throws -> [RemoteEntry]
    func stat(_ path: String) async throws -> RemoteEntry
    func listRecursive(_ path: String, maxDepth: Int) async throws -> [RecursiveEntry]
    func createDirectory(_ path: String) async throws
    func createFile(_ path: String, data: Data) async throws
    func readFile(_ path: String) async throws -> Data
    func writeFile(_ path: String, data: Data) async throws
    func copy(_ source: String, to destination: String) async throws
    func rename(_ source: String, to destination: String) async throws
    func delete(_ path: String, isDirectory: Bool) async throws
    /// Where the browser starts; `nil` leaves the caller on `/`.
    func homePath() async -> String?
}

extension FileSystemAdapter {
    package func homePath() async -> String? { nil }

    package func createFile(_ path: String, data: Data) async throws {
        try await writeFile(path, data: data)
    }

    /// Adapters without a server-side copy round-trip the bytes through the
    /// client; `LocalSession` overrides this with a real copy.
    package func copy(_ source: String, to destination: String) async throws {
        try await writeFile(destination, data: try await readFile(source))
    }

    /// `sftp_client::list_recursive` semantics: breadth-first, direct children
    /// at depth 1, paths relative to `path`, and nothing at all for a depth of 0.
    package func walk(_ path: String, maxDepth: Int) async throws -> [RecursiveEntry] {
        var results: [RecursiveEntry] = []
        var pending = [(path, 0)]
        while !pending.isEmpty {
            let (current, depth) = pending.removeFirst()
            guard depth < maxDepth else { continue }
            for entry in try await list(current) {
                let full = RemotePath.join(current, entry.name)
                var relative = full.hasPrefix(path) ? String(full.dropFirst(path.count)) : full
                while relative.hasPrefix("/") { relative.removeFirst() }
                results.append(RecursiveEntry(relativePath: relative, size: entry.size,
                                              modifiedUnix: entry.modifiedUnix,
                                              isDirectory: entry.isDirectory))
                if entry.isDirectory { pending.append((full, depth + 1)) }
            }
        }
        return results
    }
}

enum RemotePath {
    static func join(_ directory: String, _ name: String) -> String {
        directory == "/" ? "/\(name)" : "\(directory)/\(name)"
    }

    static func parent(of path: String) -> String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let index = trimmed.lastIndex(of: "/") else { return "/" }
        return index == trimmed.startIndex ? "/" : String(trimmed[trimmed.startIndex..<index])
    }

    static func name(of path: String) -> String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return trimmed.split(separator: "/").last.map(String.init) ?? trimmed
    }
}

extension RemoteEntry {
    init(_ entry: NativeFileEntry, path: String) {
        self.init(path: path, name: entry.name, size: entry.size, modifiedUnix: entry.modifiedUnix,
                  permissions: entry.permissions, owner: nil,
                  isDirectory: entry.isDir, isSymlink: entry.isSymlink)
    }
}
