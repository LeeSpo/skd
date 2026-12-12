import Foundation
import Observation

// MARK: - SFTP

/// An SFTP channel on the SSH connection a terminal tab already authenticated.
/// Closing it releases only the channel, never the shared connection.
@MainActor @Observable
package final class SftpSession: RemoteSession, FileSystemAdapter {
    package let connectionId: String
    package let connectionName: String?
    package private(set) var generation = 0
    package let capabilities = AdapterCapabilities(move: true, createFile: true, copy: true,
                                                  permissions: true, transfer: true)
    /// The connection the terminal owns; port forwarding and transfers reuse it.
    package let ssh: NativeSshSession
    @ObservationIgnored private var sftp: NativeSftp?

    package init(connectionId: String, connectionName: String? = nil, ssh: NativeSshSession) async throws {
        self.connectionId = connectionId
        self.connectionName = connectionName
        self.ssh = ssh
        self.sftp = try await ssh.sftp()
    }

    package func close() async {
        generation += 1
        sftp = nil
    }

    /// Resolves the login directory through SFTP, including servers without shell access.
    package func homePath() async -> String? {
        guard let path = try? await current({ try await $0.homePath() }) else { return nil }
        return path.hasPrefix("/") ? path : nil
    }

    package func list(_ path: String) async throws -> [RemoteEntry] {
        try await current { sftp in
            try await sftp.listDir(path: path).map { RemoteEntry($0, path: RemotePath.join(path, $0.name)) }
        }
    }

    package func stat(_ path: String) async throws -> RemoteEntry {
        try await current { RemoteEntry(try await $0.stat(path: path), path: path) }
    }

    func entryIfPresent(_ path: String) async throws -> RemoteEntry? {
        try await current { try await $0.lstat(path: path).map { RemoteEntry($0, path: path) } }
    }

    package func listRecursive(_ path: String, maxDepth: Int) async throws -> [RecursiveEntry] {
        try await current { sftp in
            try await sftp.listRecursive(path: path, maxDepth: UInt32(clamping: max(0, maxDepth)))
                .map { RecursiveEntry(relativePath: $0.relativePath, size: $0.size,
                                      modifiedUnix: $0.mtimeUnix, isDirectory: $0.isDir) }
        }
    }

    package func createDirectory(_ path: String) async throws {
        try await current { try await $0.createDir(path: path) }
    }

    package func readFile(_ path: String) async throws -> Data {
        try await current { try await $0.readFile(path: path) }
    }

    package func writeFile(_ path: String, data: Data) async throws {
        try await current { _ = try await $0.writeFile(path: path, data: data) }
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

    private func current<T>(_ work: (NativeSftp) async throws -> T) async throws -> T {
        guard let sftp else { throw RemoteSessionError.closed }
        let generation = self.generation
        let value = try await work(sftp)
        guard generation == self.generation else { throw RemoteSessionError.stale }
        return value
    }
}
