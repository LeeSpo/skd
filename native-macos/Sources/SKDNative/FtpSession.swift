import Foundation
import Observation

// MARK: - FTP

/// An FTP connection of its own; the protocol has no channel to share with a
/// terminal, so this session owns the whole client.
@MainActor @Observable
package final class FtpSession: RemoteSession, FileSystemAdapter {
    package let connectionId: String
    package private(set) var generation = 0
    /// FTP uses a separate serial queue backed by the file-to-file methods below.
    package let capabilities = AdapterCapabilities(move: true, createFile: true, copy: true,
                                                  permissions: true)
    @ObservationIgnored private var ftp: NativeFtp?

    package init(connectionId: String, config: NativeFtpConfig,
                 observer: NativeConnectObserver? = nil) async throws {
        self.connectionId = connectionId
        self.ftp = try await nativeFtpConnect(config: config, observer: observer)
    }

    package func close() async {
        generation += 1
        let client = ftp
        ftp = nil
        try? await client?.disconnect()
    }

    package func list(_ path: String) async throws -> [RemoteEntry] {
        try await current { ftp in
            try await ftp.listDir(path: path).map { RemoteEntry($0, path: RemotePath.join(path, $0.name)) }
        }
    }

    /// FTP has no metadata request, so the parent listing is the only source.
    package func stat(_ path: String) async throws -> RemoteEntry {
        let name = RemotePath.name(of: path)
        guard let entry = try await list(RemotePath.parent(of: path)).first(where: { $0.name == name })
        else { throw RemoteSessionError.notFound(path) }
        return RemoteEntry(path: path, name: name, size: entry.size, modifiedUnix: entry.modifiedUnix,
                           permissions: entry.permissions, owner: nil,
                           isDirectory: entry.isDirectory, isSymlink: entry.isSymlink)
    }

    package func listRecursive(_ path: String, maxDepth: Int) async throws -> [RecursiveEntry] {
        try await walk(path, maxDepth: maxDepth)
    }

    package func createDirectory(_ path: String) async throws {
        try await current { try await $0.createDir(path: path) }
    }

    func upload(localPath: String, remotePath: String) async throws -> UInt64 {
        try await current { try await $0.uploadFile(localPath: localPath, remotePath: remotePath) }
    }

    func download(remotePath: String, localPath: String) async throws -> UInt64 {
        try await current { try await $0.downloadFile(remotePath: remotePath, localPath: localPath) }
    }

    package func readFile(_ path: String) async throws -> Data {
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await current { _ = try await $0.downloadFile(remotePath: path, localPath: temporary.path) }
        return try Data(contentsOf: temporary)
    }

    package func writeFile(_ path: String, data: Data) async throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary)
        try await current { _ = try await $0.uploadFile(localPath: temporary.path, remotePath: path) }
    }

    package func rename(_ source: String, to destination: String) async throws {
        try await current { try await $0.rename(oldPath: source, newPath: destination) }
    }

    package func delete(_ path: String, isDirectory: Bool) async throws {
        try await current {
            if isDirectory {
                try await $0.deleteDir(path: path)
            } else {
                try await $0.deleteFile(path: path)
            }
        }
    }

    private func current<T>(_ work: (NativeFtp) async throws -> T) async throws -> T {
        guard let ftp else { throw RemoteSessionError.closed }
        let generation = self.generation
        let value = try await work(ftp)
        guard generation == self.generation else { throw RemoteSessionError.stale }
        return value
    }
}
