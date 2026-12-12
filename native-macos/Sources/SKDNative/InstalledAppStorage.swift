import Foundation
import SQLite3

/// Read-only view of the installed app's WebKit localStorage database. The file
/// is untrusted input: it is never written to, never created, never vacuumed and
/// every row is validated field by field.
enum InstalledAppStorage {
    static let connectionsKey = "skd-connections"
    static let foldersKey = "skd-connection-folders"
    static let portForwardBookmarksKey = "skd-port-forward-bookmarks"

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

    /// `localPort` 0 means an automatically assigned port; `remotePort` must be
    /// a real one. A row missing either is dropped, like `isBookmark` did.
    static func portForwardBookmarks(from text: String) -> [PortForwardBookmark] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
              let array = object as? [Any] else { return [] }
        return array.compactMap { element in
            guard let fields = element as? [String: Any],
                  let id = nonEmpty(string(fields["id"])),
                  let connectionProfileId = nonEmpty(string(fields["connectionProfileId"])),
                  let name = string(fields["name"]),
                  let localBindHost = nonEmpty(string(fields["localBindHost"])),
                  let localPort = port(fields["localPort"], in: 0...65535),
                  let remoteHost = nonEmpty(string(fields["remoteHost"])),
                  let remotePort = port(fields["remotePort"], in: 1...65535)
            else { return nil }
            return PortForwardBookmark(id: id, connectionProfileId: connectionProfileId, name: name,
                                       localBindHost: localBindHost, localPort: localPort,
                                       remoteHost: remoteHost, remotePort: remotePort,
                                       autoStart: bool(fields["autoStart"]))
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

    private static func port(_ value: Any?, in range: ClosedRange<Int>) -> UInt16? {
        guard let number = int(value), range.contains(number) else { return nil }
        return UInt16(number)
    }

    private static func bool(_ value: Any?) -> Bool {
        guard let value else { return false }
        if let number = value as? NSNumber { return number.boolValue }
        if let text = value as? String { return (text as NSString).boolValue }
        return false
    }
}
