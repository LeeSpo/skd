import AppKit
import Foundation
import SKDNative

struct TestFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

func expect(_ result: Bool, _ message: String) throws {
    guard result else { throw TestFailure(message: message) }
}

/// Keeps the checks out of the prototype's real container.
@MainActor
func temporaryWorkspace() -> Workspace {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "skd-native-checks-\(UUID().uuidString)", directoryHint: .isDirectory)
    return Workspace(connections: ConnectionStore(directory: directory),
                     settings: AppSettings(directory: directory))
}

func rgb(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}

func unwrap<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw TestFailure(message: message) }
    return value
}
