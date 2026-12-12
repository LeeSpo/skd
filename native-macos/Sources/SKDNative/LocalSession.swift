import Darwin
import Foundation
import Observation

// MARK: - Local

/// The local filesystem, for the local half of a dual-pane view.
@MainActor @Observable
package final class LocalSession: RemoteSession, FileSystemAdapter {
    package private(set) var generation = 0
    package let capabilities = AdapterCapabilities(move: true, createFile: true, copy: true,
                                                  owner: true, permissions: true)

    package init() {}

    package func close() async { generation += 1 }

    package func homePath() async -> String? {
        FileManager.default.homeDirectoryForCurrentUser.path
    }

    package func list(_ path: String) async throws -> [RemoteEntry] {
        try await detached { try Self.entries(of: path) }
    }

    package func stat(_ path: String) async throws -> RemoteEntry {
        try await detached { try Self.entry(of: path, name: RemotePath.name(of: path)) }
    }

    func removeEmptyDirectory(_ path: String) async throws {
        try await detached {
            guard rmdir(path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    package func listRecursive(_ path: String, maxDepth: Int) async throws -> [RecursiveEntry] {
        try await walk(path, maxDepth: maxDepth)
    }

    package func createDirectory(_ path: String) async throws {
        try await detached {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        }
    }

    package func createFile(_ path: String, data: Data) async throws {
        try await detached {
            guard FileManager.default.createFile(atPath: path, contents: data) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }

    package func readFile(_ path: String) async throws -> Data {
        try await detached { try Data(contentsOf: URL(fileURLWithPath: path)) }
    }

    package func writeFile(_ path: String, data: Data) async throws {
        try await detached { try data.write(to: URL(fileURLWithPath: path)) }
    }

    package func copy(_ source: String, to destination: String) async throws {
        try await detached { try FileManager.default.copyItem(atPath: source, toPath: destination) }
    }

    package func rename(_ source: String, to destination: String) async throws {
        try await detached { try FileManager.default.moveItem(atPath: source, toPath: destination) }
    }

    /// Permanent, for directory operations; the browser's Delete trashes instead.
    package func delete(_ path: String, isDirectory: Bool) async throws {
        try await detached { try FileManager.default.removeItem(atPath: path) }
    }

    /// The browser's Delete: recoverable from Finder, and a volume without a Trash throws.
    package func moveToTrash(_ path: String) async throws {
        try await detached {
            try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
        }
    }

    /// Keeps the blocking `FileManager` calls off the main actor, so a slow
    /// directory does not freeze the window.
    private func detached<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let generation = self.generation
        let value = try await Task.detached { try work() }.value
        guard generation == self.generation else { throw RemoteSessionError.stale }
        return value
    }

    nonisolated private static func entry(of path: String, name: String?) throws -> RemoteEntry {
        // Foundation also fetches extended attributes, which can stall a whole
        // listing on a single item. lstat supplies the columns without following links.
        var info = Darwin.stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { throw RemoteSessionError.notFound(path) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let type = info.st_mode & S_IFMT
        return RemoteEntry(
            path: path,
            name: name ?? RemotePath.name(of: path),
            size: UInt64(clamping: info.st_size),
            modifiedUnix: Int64(info.st_mtimespec.tv_sec),
            permissions: Self.permissions(info.st_mode),
            owner: ownerName(info.st_uid),
            isDirectory: type == S_IFDIR,
            isSymlink: type == S_IFLNK)
    }

    nonisolated private static func ownerName(_ uid: uid_t) -> String? {
        if uid == getuid() { return NSUserName() }
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: max(4096, sysconf(_SC_GETPW_R_SIZE_MAX)))
        return buffer.withUnsafeMutableBufferPointer { bytes in
            guard getpwuid_r(uid, &entry, bytes.baseAddress, bytes.count, &result) == 0,
                  let name = result?.pointee.pw_name else { return nil }
            return String(validatingCString: name)
        }
    }

    nonisolated private static func entries(of path: String) throws -> [RemoteEntry] {
        try FileManager.default.contentsOfDirectory(atPath: path).map { name in
            let full = (path as NSString).appendingPathComponent(name)
            return try entry(of: full, name: name)
        }
    }

    /// The same nine characters `sftp_client::format_permissions` produces.
    nonisolated private static func permissions(_ mode: UInt16) -> String {
        let flags: [(UInt16, Character)] = [
            (0o400, "r"), (0o200, "w"), (0o100, "x"),
            (0o040, "r"), (0o020, "w"), (0o010, "x"),
            (0o004, "r"), (0o002, "w"), (0o001, "x"),
        ]
        return String(flags.map { mode & $0.0 != 0 ? $0.1 : "-" })
    }
}
