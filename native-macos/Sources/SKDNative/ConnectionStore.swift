// `connections.json` / `folders.json` never contain a secret, only the
// `hasStored*` presence flags, while the secrets themselves live in the shared
// macOS Keychain (service `com.spo.skd`, account `connection/{id}/{kind}`)
// through UniFFI. The service and account names match the previous release.

import Foundation
import Observation
import SQLite3

/// Shared, non-isolated defaults. They live outside `ConnectionStore` so the
/// `Codable` types below can use them without touching the main actor.
package enum ConnectionDefaults {
    package static let rootFolderPath = "All Connections"
    package static let defaultPort = 22
    package static let defaultProtocol = "SSH"
    package static let defaultAuthMethod = "password"

    /// `new Date().toISOString()` shape, so timestamps stay comparable with the
    /// records copied from the installed app.
    package static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: Date())
    }

    package static func date(from value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }
}

package struct ConnectionRecord: Codable, Identifiable, Equatable, Sendable {
    package var id: String
    package var name: String
    package var host: String
    package var port: Int
    package var username: String
    /// "SSH" | "SFTP" | "FTP"
    package var protocolName: String
    package var ftpsEnabled: Bool
    /// Defaults to "All Connections"
    package var folder: String
    /// "password" | "publickey" | "keyboard-interactive" | "anonymous"
    package var authMethod: String
    /// "path" | "paste"
    package var privateKeySource: String?
    package var privateKeyPath: String?
    package var hasStoredPassword: Bool
    package var hasStoredPassphrase: Bool
    package var hasStoredPrivateKey: Bool
    package var hasStoredPublicKeyCredentials: Bool
    /// ISO-8601
    package var createdAt: String
    package var lastConnected: String?

    package init(id: String = UUID().uuidString,
                 name: String = "",
                 host: String = "",
                 port: Int = ConnectionDefaults.defaultPort,
                 username: String = "",
                 protocolName: String = ConnectionDefaults.defaultProtocol,
                 ftpsEnabled: Bool = false,
                 folder: String = ConnectionDefaults.rootFolderPath,
                 authMethod: String = ConnectionDefaults.defaultAuthMethod,
                 privateKeySource: String? = nil,
                 privateKeyPath: String? = nil,
                 hasStoredPassword: Bool = false,
                 hasStoredPassphrase: Bool = false,
                 hasStoredPrivateKey: Bool = false,
                 hasStoredPublicKeyCredentials: Bool = false,
                 createdAt: String = ConnectionDefaults.timestamp(),
                 lastConnected: String? = nil) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.protocolName = protocolName
        self.ftpsEnabled = ftpsEnabled
        self.folder = folder
        self.authMethod = authMethod
        self.privateKeySource = privateKeySource
        self.privateKeyPath = privateKeyPath
        self.hasStoredPassword = hasStoredPassword
        self.hasStoredPassphrase = hasStoredPassphrase
        self.hasStoredPrivateKey = hasStoredPrivateKey
        self.hasStoredPublicKeyCredentials = hasStoredPublicKeyCredentials
        self.createdAt = createdAt
        self.lastConnected = lastConnected
    }

    /// Keep the `protocol` key used by saved and imported profiles.
    private enum CodingKeys: String, CodingKey {
        case id, name, host, port, username, ftpsEnabled
        case protocolName = "protocol"
        case folder, authMethod, privateKeySource, privateKeyPath
        case hasStoredPassword, hasStoredPassphrase
        case hasStoredPrivateKey, hasStoredPublicKeyCredentials
        case createdAt, lastConnected
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try container.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try container.decodeIfPresent(Int.self, forKey: .port) ?? ConnectionDefaults.defaultPort
        username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
        protocolName = try container.decodeIfPresent(String.self, forKey: .protocolName)
            ?? ConnectionDefaults.defaultProtocol
        ftpsEnabled = try container.decodeIfPresent(Bool.self, forKey: .ftpsEnabled) ?? false
        folder = try container.decodeIfPresent(String.self, forKey: .folder)
            ?? ConnectionDefaults.rootFolderPath
        authMethod = try container.decodeIfPresent(String.self, forKey: .authMethod)
            ?? ConnectionDefaults.defaultAuthMethod
        privateKeySource = try container.decodeIfPresent(String.self, forKey: .privateKeySource)
        privateKeyPath = try container.decodeIfPresent(String.self, forKey: .privateKeyPath)
        hasStoredPassword = try container.decodeIfPresent(Bool.self, forKey: .hasStoredPassword) ?? false
        hasStoredPassphrase = try container.decodeIfPresent(Bool.self, forKey: .hasStoredPassphrase) ?? false
        hasStoredPrivateKey = try container.decodeIfPresent(Bool.self, forKey: .hasStoredPrivateKey) ?? false
        hasStoredPublicKeyCredentials =
            try container.decodeIfPresent(Bool.self, forKey: .hasStoredPublicKeyCredentials) ?? false
        createdAt = try container.decodeIfPresent(String.self, forKey: .createdAt)
            ?? ConnectionDefaults.timestamp()
        lastConnected = try container.decodeIfPresent(String.self, forKey: .lastConnected)
    }
}

package struct ConnectionFolder: Codable, Identifiable, Equatable, Sendable {
    package var id: String
    package var name: String
    /// e.g. "All Connections/Work"
    package var path: String
    package var parentPath: String?
    package var createdAt: String

    package init(id: String = UUID().uuidString,
                 name: String,
                 path: String,
                 parentPath: String? = nil,
                 createdAt: String = ConnectionDefaults.timestamp()) {
        self.id = id
        self.name = name
        self.path = path
        self.parentPath = parentPath
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, path, parentPath, createdAt
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        path = try container.decodeIfPresent(String.self, forKey: .path) ?? name
        parentPath = try container.decodeIfPresent(String.self, forKey: .parentPath)
        createdAt = try container.decodeIfPresent(String.self, forKey: .createdAt)
            ?? ConnectionDefaults.timestamp()
    }
}

package enum ConnectionSecretKind: String, CaseIterable, Sendable {
    case password = "password"
    case publicKeyCredentials = "public_key_credentials"
    case passphrase = "passphrase"
    case privateKey = "private_key"
}

/// The insertion edge when reordering within a group.
package enum ConnectionDropPlacement: String, Sendable {
    case before, after
}

@MainActor @Observable
package final class ConnectionStore {
    package private(set) var connections: [ConnectionRecord] = []
    package private(set) var folders: [ConnectionFolder] = []
    package private(set) var portForwardBookmarks: [PortForwardBookmark] = []
    /// Directory holding `connections.json` and `folders.json`.
    package let directory: URL

    package init(directory: URL? = nil) {
        self.directory = directory ?? Self.defaultDirectory()
        reload()
    }

    // MARK: - Loading and persistence

    package func reload() {
        connections = Self.decode([ConnectionRecord].self, from: connectionsFileURL) ?? []
        folders = Self.decode([ConnectionFolder].self, from: foldersFileURL) ?? []
        portForwardBookmarks = Self.decode([PortForwardBookmark].self, from: portForwardBookmarksFileURL) ?? []
        ensureRootFolder()
    }

    package func connection(id: String) -> ConnectionRecord? {
        connections.first { $0.id == id }
    }

    package func upsert(_ record: ConnectionRecord) {
        if let index = connections.firstIndex(where: { $0.id == record.id }) {
            connections[index] = record
        } else {
            connections.append(record)
        }
        persistConnections()
    }

    /// Removes the record and every Keychain secret stored for it.
    package func delete(id: String) {
        if connections.contains(where: { $0.id == id }) {
            connections.removeAll { $0.id == id }
            persistConnections()
            removePortForwardBookmarks(for: [id])
        }
        deleteSecrets(for: id)
    }

    package func savePortForwardBookmark(_ bookmark: PortForwardBookmark) throws {
        guard connection(id: bookmark.connectionProfileId) != nil else {
            throw PortForwardError("Save the SSH connection before saving a bookmark.")
        }
        var updated = portForwardBookmarks
        if let index = updated.firstIndex(where: { $0.id == bookmark.id }) {
            updated[index] = bookmark
        } else {
            updated.append(bookmark)
        }
        try replacePortForwardBookmarks(updated)
    }

    package func deletePortForwardBookmark(id: String) throws {
        try replacePortForwardBookmarks(portForwardBookmarks.filter { $0.id != id })
    }

    private func removePortForwardBookmarks(for profiles: Set<String>) {
        let remaining = portForwardBookmarks.filter { !profiles.contains($0.connectionProfileId) }
        if remaining.count != portForwardBookmarks.count {
            try? replacePortForwardBookmarks(remaining)
        }
    }

    private func replacePortForwardBookmarks(_ updated: [PortForwardBookmark]) throws {
        try write(updated, to: portForwardBookmarksFileURL)
        portForwardBookmarks = updated
    }

    /// `duplicateConnectionWithCredentials`: a new id, a fresh `createdAt` and a
    /// copy of every stored secret, so the duplicate is usable on its own.
    package func duplicate(id: String) -> ConnectionRecord? {
        guard let source = connection(id: id) else { return nil }
        var copy = source
        copy.id = UUID().uuidString
        copy.name = "\(source.name) (Copy)"
        copy.createdAt = ConnectionDefaults.timestamp()
        copy.lastConnected = nil

        var secrets: [ConnectionSecretKind: String] = [:]
        for kind in ConnectionSecretKind.allCases {
            if let value = secret(kind, for: id), !value.isEmpty { secrets[kind] = value }
        }
        store(secrets, for: copy.id)
        copy.hasStoredPassword = secrets[.password] != nil
        copy.hasStoredPassphrase = secrets[.passphrase] != nil
        copy.hasStoredPrivateKey = secrets[.privateKey] != nil
        copy.hasStoredPublicKeyCredentials = secrets[.publicKeyCredentials] != nil

        upsert(copy)
        return copy
    }

    // MARK: - Folders

    /// Sorted paths of the folders reachable from the root, like the dialog's
    /// `getValidFolders()` picker.
    package func folderPaths() -> [String] {
        var valid = Set<String>()
        func collect(_ parentPath: String?) {
            for folder in folders where folder.parentPath == parentPath {
                guard valid.insert(folder.path).inserted else { continue }
                collect(folder.path)
            }
        }
        collect(nil)
        return folders.filter { valid.contains($0.path) }.map(\.path).sorted()
    }

    @discardableResult
    package func createFolder(name: String, parentPath: String?) -> ConnectionFolder {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = parentPath.map { "\($0)/\(trimmed)" } ?? trimmed
        if let existing = folders.first(where: { $0.path == path }) { return existing }

        let folder = ConnectionFolder(name: trimmed, path: path, parentPath: parentPath)
        folders.append(folder)
        persistFolders()
        return folder
    }

    /// Renames a folder and moves its subtree and connections along with it. The
    /// root folder keeps its name so the tree always has an anchor.
    package func renameFolder(id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = folders.firstIndex(where: { $0.id == id }) else { return }
        let folder = folders[index]
        guard folder.path != ConnectionDefaults.rootFolderPath, let parent = folder.parentPath else { return }

        let newPath = "\(parent)/\(trimmed)"
        guard !folders.contains(where: { $0.path == newPath }) else { return }

        let oldPath = folder.path
        let prefix = oldPath + "/"
        folders[index].name = trimmed
        folders[index].path = newPath
        for position in folders.indices where folders[position].path.hasPrefix(prefix) {
            folders[position].path = newPath + folders[position].path.dropFirst(oldPath.count)
            if let parentPath = folders[position].parentPath,
               parentPath == oldPath || parentPath.hasPrefix(prefix) {
                folders[position].parentPath = parentPath == oldPath
                    ? newPath
                    : newPath + parentPath.dropFirst(oldPath.count)
            }
        }
        for position in connections.indices {
            let path = connections[position].folder
            if path == oldPath {
                connections[position].folder = newPath
            } else if path.hasPrefix(prefix) {
                connections[position].folder = newPath + path.dropFirst(oldPath.count)
            }
        }
        persistFolders()
        persistConnections()
    }

    /// Deletes the folder, its subfolders and their connections, Keychain secrets
    /// included. The root folder is never removed, matching `deleteFolder`.
    package func deleteFolder(id: String) {
        guard let folder = folders.first(where: { $0.id == id }),
              folder.path != ConnectionDefaults.rootFolderPath else { return }
        let prefix = folder.path + "/"
        let removed = connections.filter { $0.folder == folder.path || $0.folder.hasPrefix(prefix) }
        connections.removeAll { $0.folder == folder.path || $0.folder.hasPrefix(prefix) }
        folders.removeAll { $0.id == folder.id || $0.path == folder.path || $0.path.hasPrefix(prefix) }
        persistFolders()
        persistConnections()
        for record in removed { deleteSecrets(for: record.id) }
        removePortForwardBookmarks(for: Set(removed.map(\.id)))
    }

    // MARK: - Ordering

    /// `reorderConnections`: places the connection before or after `targetId` inside
    /// `targetFolder`, moving it into that folder when it lives elsewhere. Returns
    /// false when the target is missing or the order would not change.
    @discardableResult
    package func reorderConnection(id: String, targetFolder: String, targetId: String,
                                   placement: ConnectionDropPlacement) -> Bool {
        guard id != targetId,
              let movingIndex = connections.firstIndex(where: { $0.id == id }),
              connections.contains(where: { $0.id == targetId }) else { return false }

        let sourceFolder = connections[movingIndex].folder
        var moving = connections[movingIndex]
        moving.folder = targetFolder
        let without = connections.filter { $0.id != id }
        var folderItems = without.filter { $0.folder == targetFolder }
        guard let targetIndex = folderItems.firstIndex(where: { $0.id == targetId }) else { return false }
        folderItems.insert(moving, at: placement == .before ? targetIndex : targetIndex + 1)

        let rebuilt = Self.spliceGroup(without, group: folderItems) { $0.folder == targetFolder }
        if sourceFolder == targetFolder {
            let before = connections.filter { $0.folder == targetFolder }.map(\.id)
            let after = rebuilt.filter { $0.folder == targetFolder }.map(\.id)
            guard before != after else { return false }
        }
        connections = rebuilt
        persistConnections()
        return true
    }

    /// `moveConnectionToFolder`: appends the connection to `folder`. Returns false
    /// when it already lives there.
    @discardableResult
    package func moveConnection(id: String, toFolder folder: String) -> Bool {
        guard let movingIndex = connections.firstIndex(where: { $0.id == id }) else { return false }
        guard connections[movingIndex].folder != folder else { return false }

        var moving = connections[movingIndex]
        moving.folder = folder
        let without = connections.filter { $0.id != id }
        var folderItems = without.filter { $0.folder == folder }
        folderItems.append(moving)

        connections = Self.spliceGroup(without, group: folderItems) { $0.folder == folder }
        persistConnections()
        return true
    }

    /// `reorderSiblingFolders`: only folders sharing a parent can be reordered, and
    /// only when the order really changes.
    @discardableResult
    package func reorderFolder(id: String, targetId: String,
                               placement: ConnectionDropPlacement) -> Bool {
        guard id != targetId,
              let movingIndex = folders.firstIndex(where: { $0.id == id }),
              let target = folders.first(where: { $0.id == targetId }) else { return false }
        let parent = folders[movingIndex].parentPath ?? ""
        guard parent == (target.parentPath ?? "") else { return false }

        let moving = folders[movingIndex]
        let without = folders.filter { $0.id != id }
        var siblings = without.filter { ($0.parentPath ?? "") == parent }
        guard let targetIndex = siblings.firstIndex(where: { $0.id == targetId }) else { return false }
        siblings.insert(moving, at: placement == .before ? targetIndex : targetIndex + 1)

        let rebuilt = Self.spliceGroup(without, group: siblings) { ($0.parentPath ?? "") == parent }
        let before = folders.filter { ($0.parentPath ?? "") == parent }.map(\.id)
        let after = rebuilt.filter { ($0.parentPath ?? "") == parent }.map(\.id)
        guard before != after else { return false }

        folders = rebuilt
        persistFolders()
        return true
    }

    /// `moveFolder`: relocates a whole subtree under `parentPath` without recreating
    /// folders or touching credentials, and keeps every connection path in sync.
    @discardableResult
    package func moveFolder(id: String, toParentPath parentPath: String) -> Bool {
        guard let sourceIndex = folders.firstIndex(where: { $0.id == id }) else { return false }
        let source = folders[sourceIndex]
        guard source.path != ConnectionDefaults.rootFolderPath,
              source.parentPath != parentPath,
              parentPath != source.path,
              !parentPath.hasPrefix(source.path + "/") else { return false }

        let valid = Set(folderPaths())
        guard valid.contains(source.path), valid.contains(parentPath) else { return false }

        let newPath = "\(parentPath)/\(source.name)"
        let subtreePrefix = source.path + "/"
        func inSubtree(_ path: String) -> Bool { path == source.path || path.hasPrefix(subtreePrefix) }
        func relocate(_ path: String) -> String { newPath + String(path.dropFirst(source.path.count)) }

        guard !folders.contains(where: { !inSubtree($0.path)
            && ($0.path == newPath || $0.path.hasPrefix(newPath + "/")) }) else { return false }

        var relocated = folders
        for position in relocated.indices where inSubtree(relocated[position].path) {
            relocated[position].path = relocate(relocated[position].path)
            if relocated[position].id == source.id {
                relocated[position].parentPath = parentPath
            } else if let parent = relocated[position].parentPath, inSubtree(parent) {
                relocated[position].parentPath = relocate(parent)
            }
        }

        let moving = relocated[sourceIndex]
        var ordered = relocated.filter { $0.id != id }
        if let lastSibling = ordered.indices.last(where: { ordered[$0].parentPath == parentPath }) {
            ordered.insert(moving, at: lastSibling + 1)
        } else {
            ordered.append(moving)
        }

        let movedConnections = connections.map { record -> ConnectionRecord in
            guard inSubtree(record.folder) else { return record }
            var copy = record
            copy.folder = relocate(record.folder)
            return copy
        }

        folders = ordered
        connections = movedConnections
        persistFolders()
        persistConnections()
        return true
    }

    // MARK: - Secrets

    package func secret(_ kind: ConnectionSecretKind, for connectionId: String) -> String? {
        guard let value = try? nativeGetConnectionSecret(connectionId: connectionId,
                                                         secretType: kind.rawValue) else { return nil }
        return value
    }

    /// Full replace, like `storeConnectionSecrets`: the existing entries are
    /// deleted first so a reused id cannot leave orphan secret types behind.
    package func store(_ secrets: [ConnectionSecretKind: String], for connectionId: String) {
        deleteSecrets(for: connectionId)
        for kind in ConnectionSecretKind.allCases {
            guard let value = secrets[kind], !value.isEmpty else { continue }
            do {
                try nativeStoreConnectionSecret(connectionId: connectionId,
                                                secretType: kind.rawValue,
                                                secret: value)
            } catch {
                // Never log the secret itself; the id and kind are enough to debug.
                print("[ConnectionStore] could not store \(kind.rawValue) for \(connectionId)")
            }
        }
    }

    package func deleteSecrets(for connectionId: String) {
        try? nativeDeleteConnectionSecrets(connectionId: connectionId)
    }

    // MARK: - Queries

    package func markConnected(_ id: String) {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
        connections[index].lastConnected = ConnectionDefaults.timestamp()
        persistConnections()
    }

    /// Name, host or username, case-insensitive.
    package func search(_ query: String) -> [ConnectionRecord] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return connections }
        return connections.filter {
            $0.name.localizedCaseInsensitiveContains(needle)
                || $0.host.localizedCaseInsensitiveContains(needle)
                || $0.username.localizedCaseInsensitiveContains(needle)
        }
    }

    /// Most recent `lastConnected` first, like `getRecentConnections`.
    package func recent(limit: Int) -> [ConnectionRecord] {
        guard limit > 0 else { return [] }
        let dated = connections.filter { !($0.lastConnected ?? "").isEmpty }
        let sorted = dated.sorted { lhs, rhs in
            let left = ConnectionDefaults.date(from: lhs.lastConnected) ?? .distantPast
            let right = ConnectionDefaults.date(from: rhs.lastConnected) ?? .distantPast
            return left > right
        }
        return Array(sorted.prefix(limit))
    }

    // MARK: - Import from the installed app

    /// Copies `skd-connections` and `skd-connection-folders` out of the installed
    /// app's WebKit localStorage, read-only, keeping every `id` and `createdAt`
    /// so the shared Keychain entries still resolve. Returns the number of
    /// connections copied; a missing database or key returns 0.
    @discardableResult
    package func importFromInstalledApp(databases: [URL]? = nil) -> Int {
        // An existing empty file is also an established library. Importing on
        // every empty launch would resurrect connections the user deleted.
        guard !FileManager.default.fileExists(atPath: connectionsFileURL.path) else { return 0 }
        for database in databases ?? InstalledAppStorage.databases() {
            let connectionsText = InstalledAppStorage.value(InstalledAppStorage.connectionsKey, in: database)
            let foldersText = InstalledAppStorage.value(InstalledAppStorage.foldersKey, in: database)
            guard connectionsText != nil || foldersText != nil else { continue }

            let importedConnections = connectionsText.map(InstalledAppStorage.records(from:)) ?? []
            let importedFolders = foldersText.map(InstalledAppStorage.folders(from:)) ?? []
            guard !importedConnections.isEmpty || !importedFolders.isEmpty else { continue }

            var updatedFolders = folders
            var updatedConnections = connections
            for folder in importedFolders where !updatedFolders.contains(where: { $0.path == folder.path }) {
                updatedFolders.append(folder)
            }
            for record in importedConnections where !updatedConnections.contains(where: { $0.id == record.id }) {
                updatedConnections.append(record)
            }
            do {
                // Write the connections file last so an interrupted import can retry.
                try write(updatedFolders, to: foldersFileURL)
                folders = updatedFolders
                try write(updatedConnections, to: connectionsFileURL)
                connections = updatedConnections
            } catch {
                return 0
            }
            return importedConnections.count
        }
        return 0
    }

    // MARK: - Internals

    private var connectionsFileURL: URL { directory.appendingPathComponent("connections.json") }
    private var foldersFileURL: URL { directory.appendingPathComponent("folders.json") }
    private var portForwardBookmarksFileURL: URL { directory.appendingPathComponent("port-forward-bookmarks.json") }

    private static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("com.spo.skd.native-prototype", isDirectory: true)
    }

    private static func decode<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func ensureRootFolder() {
        guard !folders.contains(where: { $0.path == ConnectionDefaults.rootFolderPath }) else { return }
        _ = createFolder(name: ConnectionDefaults.rootFolderPath, parentPath: nil)
    }

    private func persistConnections() { persist(connections, to: connectionsFileURL) }
    private func persistFolders() { persist(folders, to: foldersFileURL) }

    private func persist<T: Encodable>(_ value: T, to url: URL) {
        try? write(value, to: url)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// `group` replaces every item
    /// the predicate matches, at the position of the first match.
    private static func spliceGroup<T>(_ items: [T], group: [T], inGroup: (T) -> Bool) -> [T] {
        var rebuilt: [T] = []
        var inserted = false
        for item in items {
            if inGroup(item) {
                if !inserted {
                    rebuilt.append(contentsOf: group)
                    inserted = true
                }
                continue
            }
            rebuilt.append(item)
        }
        if !inserted { rebuilt.append(contentsOf: group) }
        return rebuilt
    }
}

/// Read-only view of the installed app's WebKit localStorage database. The file
/// is untrusted input: it is never written to, never created, never vacuumed and
/// every row is validated field by field.
private enum InstalledAppStorage {
    static let connectionsKey = "skd-connections"
    static let foldersKey = "skd-connection-folders"

    /// `~/Library/WebKit/com.spo.skd/WebsiteData/Default/*/*/LocalStorage/localstorage.sqlite3`
    static func databases() -> [URL] {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/WebKit/com.spo.skd/WebsiteData/Default", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }

        var found: [URL] = []
        for case let url as URL in enumerator where url.lastPathComponent == "localstorage.sqlite3" {
            found.append(url)
        }
        return found.sorted { $0.path < $1.path }
    }

    /// Reads one `ItemTable` row. WebKit stores values as UTF-16LE blobs.
    static func value(_ key: String, in database: URL) -> String? {
        guard let handle = open(database) else { return nil }
        defer { sqlite3_close(handle) }

        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT value FROM ItemTable WHERE key = ?1", -1,
                                 &prepared, nil) == SQLITE_OK,
              let statement = prepared else { return nil }
        defer { sqlite3_finalize(statement) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, 1, key, -1, transient) == SQLITE_OK else { return nil }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }

        let length = Int(sqlite3_column_bytes(statement, 0))
        guard length > 0, let pointer = sqlite3_column_blob(statement, 0) else { return nil }
        let data = Data(bytes: pointer, count: length)
        if sqlite3_column_type(statement, 0) == SQLITE_TEXT {
            return String(data: data, encoding: .utf8)
        }
        return text(from: data)
    }

    static func records(from text: String) -> [ConnectionRecord] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
              let array = object as? [Any] else { return [] }
        return array.compactMap { element in
            guard let fields = element as? [String: Any],
                  let id = string(fields["id"]), !id.isEmpty else { return nil }
            return ConnectionRecord(
                id: id,
                name: string(fields["name"]) ?? "",
                host: string(fields["host"]) ?? "",
                port: int(fields["port"]) ?? ConnectionDefaults.defaultPort,
                username: string(fields["username"]) ?? "",
                protocolName: string(fields["protocol"]) ?? string(fields["protocolName"])
                    ?? ConnectionDefaults.defaultProtocol,
                ftpsEnabled: bool(fields["ftpsEnabled"]),
                folder: nonEmpty(string(fields["folder"])) ?? ConnectionDefaults.rootFolderPath,
                authMethod: string(fields["authMethod"]) ?? ConnectionDefaults.defaultAuthMethod,
                privateKeySource: string(fields["privateKeySource"]),
                privateKeyPath: string(fields["privateKeyPath"]),
                hasStoredPassword: bool(fields["hasStoredPassword"]),
                hasStoredPassphrase: bool(fields["hasStoredPassphrase"]),
                hasStoredPrivateKey: bool(fields["hasStoredPrivateKey"]),
                hasStoredPublicKeyCredentials: bool(fields["hasStoredPublicKeyCredentials"]),
                createdAt: string(fields["createdAt"]) ?? ConnectionDefaults.timestamp(),
                lastConnected: string(fields["lastConnected"]))
        }
    }

    static func folders(from text: String) -> [ConnectionFolder] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
              let array = object as? [Any] else { return [] }
        return array.compactMap { element in
            guard let fields = element as? [String: Any],
                  let id = string(fields["id"]), !id.isEmpty,
                  let path = nonEmpty(string(fields["path"])) ?? nonEmpty(string(fields["name"]))
            else { return nil }
            return ConnectionFolder(
                id: id,
                name: nonEmpty(string(fields["name"])) ?? path,
                path: path,
                parentPath: nonEmpty(string(fields["parentPath"])),
                createdAt: string(fields["createdAt"]) ?? ConnectionDefaults.timestamp())
        }
    }

    // MARK: Reading

    private static func open(_ database: URL) -> OpaquePointer? {
        var handle: OpaquePointer?
        if walSize(of: database) > 0 {
            // A live WAL needs the shared-memory index, so use the plain read-only handle.
            if sqlite3_open_v2(database.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK {
                return handle
            }
        } else {
            // Nothing is queued in the WAL: an immutable read touches no side file at all.
            let uri = database.absoluteString + "?mode=ro&immutable=1"
            if sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK {
                return handle
            }
        }
        if let handle { sqlite3_close(handle) }
        return nil
    }

    private static func walSize(of database: URL) -> Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: database.path + "-wal")
        return (attributes?[.size] as? NSNumber)?.intValue ?? 0
    }

    private static func text(from data: Data) -> String? {
        if let decoded = String(data: data, encoding: .utf16LittleEndian) {
            let cleaned = decoded.hasPrefix("\u{FEFF}") ? String(decoded.dropFirst()) : decoded
            if cleaned.hasPrefix("[") || cleaned.hasPrefix("{") { return cleaned }
        }
        return String(data: data, encoding: .utf8)
    }

    // MARK: Untrusted field access

    private static func string(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private static func int(_ value: Any?) -> Int? {
        guard let value else { return nil }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }

    private static func bool(_ value: Any?) -> Bool {
        guard let value else { return false }
        if let number = value as? NSNumber { return number.boolValue }
        if let text = value as? String { return (text as NSString).boolValue }
        return false
    }
}
