import Foundation

/// Characters that are safe to leave unquoted in a POSIX shell word,
/// `SAFE_PATH_RE` in `src/lib/shell-escape.ts`.
private let safePathCharacters = CharacterSet(charactersIn:
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789/._@%+=:,-")

/// Escape a single filesystem path for use as a shell argument.
package func shellEscapePath(_ path: String) -> String {
    if path.isEmpty { return "''" }
    if path.unicodeScalars.allSatisfy(safePathCharacters.contains) { return path }
    return "'\(path.replacingOccurrences(of: "'", with: "'\\''"))'"
}

/// Format one or more absolute paths for insertion into a terminal: each path
/// shell-escaped, joined with a single space. Empty entries dropped.
package func formatPathsForShell(_ paths: [String]) -> String {
    paths.filter { !$0.isEmpty }.map(shellEscapePath).joined(separator: " ")
}
