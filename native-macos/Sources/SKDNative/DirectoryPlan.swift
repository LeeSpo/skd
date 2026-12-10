import Foundation

package struct DirectorySyncOptions: Equatable {
    package enum Criteria: String, CaseIterable {
        case size = "Size"
        case modified = "Modification Date"
        case both = "Size and Date"
    }

    package var direction: NativeDirection = .upload
    package var criteria: Criteria = .both
    package var recursive = true
    package var deleteOrphans = false
    package var exclude = ".git, .DS_Store, node_modules, Thumbs.db"

    var excludedNames: [String] {
        exclude.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

package struct DirectoryPlanItem: Identifiable {
    package enum Action: String {
        case create = "Create Folder"
        case copy = "Transfer"
        case identical = "Identical"
        case conflict = "Conflict"
        case delete = "Delete"
    }

    package let path: String
    package let action: Action
    let source: RemoteEntry?
    let target: RemoteEntry?
    let detail: String?

    package var id: String { path }
    var parent: String { DirectoryPlan.parent(of: path) }
    var depth: Int { path.split(separator: "/").count }
}

enum DirectoryPlan {
    @MainActor
    static func scan(_ root: String, on adapter: any FileSystemAdapter, recursive: Bool,
                     excluding patterns: [String] = []) async throws -> [String: RemoteEntry] {
        var results: [String: RemoteEntry] = [:]
        var pending = [""]
        while let prefix = pending.popLast() {
            try Task.checkCancellation()
            let path = prefix.isEmpty ? root : RemotePath.join(root, prefix)
            try validate(path, on: adapter)
            for entry in try await adapter.list(path) {
                try Task.checkCancellation()
                guard validName(entry.name) else {
                    if entry.name == "." || entry.name == ".." { continue }
                    throw DirectoryOperationError.invalidName(entry.name)
                }
                guard !patterns.contains(where: { pattern in
                    pattern.hasPrefix("*.") ? entry.name.hasSuffix(pattern.dropFirst()) : entry.name == pattern
                }) else { continue }
                let relative = prefix.isEmpty ? entry.name : RemotePath.join(prefix, entry.name)
                results[relative] = entry
                if recursive, entry.isDirectory, !entry.isSymlink { pending.append(relative) }
            }
        }
        return results
    }

    static func compare(source: [String: RemoteEntry], target: [String: RemoteEntry],
                        options: DirectorySyncOptions) -> [DirectoryPlanItem] {
        var results: [DirectoryPlanItem] = []
        var blocked = Set<String>()
        // Lexical order visits a parent before its descendants.
        for path in Set(source.keys).union(target.keys).sorted() {
            let origin = source[path]
            let destination = target[path]
            let parent = Self.parent(of: path)
            if blocked.contains(parent) {
                blocked.insert(path)
                continue
            }
            var detail: String?
            let action: DirectoryPlanItem.Action
            switch (origin, destination) {
            case let (left?, right?) where left.isDirectory != right.isDirectory:
                action = .conflict
                detail = "A file and a folder share this path."
            case _ where origin?.isSymlink == true || destination?.isSymlink == true:
                action = .conflict
                detail = "Symbolic link"
            case let (left?, right?):
                if left.isDirectory { continue }
                let differentSize = options.criteria != .modified && left.size != right.size
                let differentTime = options.criteria != .size && differsInDate(left.modifiedUnix, right.modifiedUnix)
                action = differentSize || differentTime ? .copy : .identical
            case let (left?, nil):
                action = left.isDirectory ? .create : .copy
            case (nil, _):
                guard options.deleteOrphans else { continue }
                action = .delete
            }
            if action == .conflict { blocked.insert(path) }
            results.append(DirectoryPlanItem(path: path, action: action, source: origin,
                                             target: destination, detail: detail))
        }
        return results
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    static func parent(of path: String) -> String {
        path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }

    @MainActor
    static func validate(_ path: String, on adapter: any FileSystemAdapter) throws {
        if adapter is FtpSession, path.utf8.contains(where: { $0 == 10 || $0 == 13 }) {
            throw DirectoryOperationError.invalidName(path)
        }
    }

    private static func differsInDate(_ left: Int64?, _ right: Int64?) -> Bool {
        if let left, let right { return abs(Double(left) - Double(right)) > 2 }
        return left != right
    }
}

enum DirectoryOperationError: LocalizedError {
    case invalidName(String)
    case conflict(String)
    case changed
    case transfer(String)

    var errorDescription: String? {
        switch self {
        case .invalidName(let name): "Invalid file name in the directory listing: \(name)"
        case .conflict(let path): "A file, folder, or symbolic link blocks \(path)."
        case .changed: "This item changed after comparison. Compare the folders again."
        case .transfer(let message): message
        }
    }
}
