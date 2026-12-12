import Foundation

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
