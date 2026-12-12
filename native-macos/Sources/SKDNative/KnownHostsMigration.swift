import Foundation

/// Merges the installed app's `known_hosts` into the native library's file. Both
/// hold one `hostnames keyType keyData` entry per line, the format the Rust core
/// reads and writes. A host already saved natively wins, so a key the user
/// trusted or replaced in the native app is never overwritten, and merging
/// again copies nothing.
package enum KnownHostsMigration {
    /// Returns the number of entries copied. The installed app's file is only
    /// read, and nothing is written when it has no entry the native file lacks.
    @discardableResult
    package static func importFromInstalledApp(into directory: URL, from legacy: URL? = nil) -> Int {
        let legacy = legacy ?? installedAppFile()
        guard let legacyText = try? String(contentsOf: legacy, encoding: .utf8) else { return 0 }
        let native = directory.appendingPathComponent("known_hosts")
        var entries = (try? String(contentsOf: native, encoding: .utf8)).map(parse) ?? []
        var hosts = Set(entries.flatMap(\.names))
        var copied = 0
        for entry in parse(legacyText) where !entry.names.contains(where: hosts.contains) {
            entries.append(entry)
            hosts.formUnion(entry.names)
            copied += 1
        }
        guard copied > 0 else { return 0 }
        let text = entries.map { "\($0.hostnames) \($0.keyType) \($0.keyData)\n" }.joined()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: native, options: .atomic)
        } catch {
            return 0
        }
        return copied
    }

    /// `~/Library/Application Support/com.spo.skd/known_hosts`
    private static func installedAppFile() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("com.spo.skd/known_hosts")
    }

    private struct Entry {
        /// The hostnames field as written, which may list several labels.
        let hostnames: String
        let names: [String]
        let keyType: String
        let keyData: String
    }

    /// Mirrors the Rust `parse_line`: text after `#` is a comment, the first
    /// three whitespace-separated fields are the entry, and the rest is ignored.
    private static func parse(_ text: String) -> [Entry] {
        text.split(separator: "\n").compactMap { line in
            let fields = String(line.prefix { $0 != "#" }).split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3 else { return nil }
            let names = fields[0].split(separator: ",").map(String.init)
            guard !names.isEmpty else { return nil }
            return Entry(hostnames: String(fields[0]), names: names,
                         keyType: String(fields[1]), keyData: String(fields[2]))
        }
    }
}
