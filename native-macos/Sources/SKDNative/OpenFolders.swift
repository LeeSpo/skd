import Foundation

/// `OpenFolders` in `src-tauri/src/open_folders.rs`: the folders macOS asked the
/// app to open, kept until the workspace is ready to take them.
@MainActor
package final class OpenFolders {
    private var pending: [String] = []

    package init() {}

    /// Queues the file URLs that name an existing directory, in order.
    @discardableResult
    package func enqueue(_ urls: [URL]) -> Bool {
        let paths = urls.filter(\.isFileURL).compactMap { url -> String? in
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { return nil }
            return url.path
        }
        guard !paths.isEmpty else { return false }
        pending.append(contentsOf: paths)
        return true
    }

    package var hasPending: Bool { !pending.isEmpty }

    package func takePending() -> [String] {
        defer { pending.removeAll() }
        return pending
    }
}
