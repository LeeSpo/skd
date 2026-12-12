// `connections.json` / `folders.json` never contain a secret, only the
// `hasStored*` presence flags, while the secrets themselves live in the shared
// macOS Keychain (service `com.spo.skd`, account `connection/{id}/{kind}`)
// through UniFFI. The service and account names match the previous release.

import Foundation
import Observation
import SQLite3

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

    /// Copies `skd-connections`, `skd-connection-folders` and
    /// `skd-port-forward-bookmarks` out of the installed app's WebKit
    /// localStorage, read-only, keeping every `id` and `createdAt` so the shared
    /// Keychain entries still resolve. A bookmark is kept only when its
    /// connection was imported too. Returns the number of connections copied; a
    /// missing database or key returns 0.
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
            let importedBookmarks = InstalledAppStorage
                .value(InstalledAppStorage.portForwardBookmarksKey, in: database)
                .map(InstalledAppStorage.portForwardBookmarks(from:)) ?? []
            guard !importedConnections.isEmpty || !importedFolders.isEmpty else { continue }

            var updatedFolders = folders
            var updatedConnections = connections
            for folder in importedFolders where !updatedFolders.contains(where: { $0.path == folder.path }) {
                updatedFolders.append(folder)
            }
            for record in importedConnections where !updatedConnections.contains(where: { $0.id == record.id }) {
                updatedConnections.append(record)
            }
            let profileIds = Set(updatedConnections.map(\.id))
            var updatedBookmarks = portForwardBookmarks
            for bookmark in importedBookmarks
            where profileIds.contains(bookmark.connectionProfileId)
                && !updatedBookmarks.contains(where: { $0.id == bookmark.id }) {
                updatedBookmarks.append(bookmark)
            }
            do {
                // Write the connections file last so an interrupted import can retry.
                try write(updatedFolders, to: foldersFileURL)
                folders = updatedFolders
                try write(updatedBookmarks, to: portForwardBookmarksFileURL)
                portForwardBookmarks = updatedBookmarks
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
