import Foundation
import Observation

package struct AvailableUpdate: Equatable, Sendable {
    package let currentVersion: String
    package let latestVersion: String
    package let name: String?
    package let notes: String?
    package let pageURL: URL
}

package enum UpdateCheckResult: Equatable, Sendable {
    case upToDate(currentVersion: String, latestVersion: String)
    case available(AvailableUpdate)
    case failed(String)
}

package enum UpdateChecker {
    package static let latestReleaseURL = URL(string: "https://api.github.com/repos/LeeSpo/skd/releases/latest")!

    package enum CheckError: LocalizedError, Equatable {
        case unreachable
        case http(Int)
        case malformed
        case missingTag
        case invalidPageURL

        package var errorDescription: String? {
            switch self {
            case .unreachable: "Could not reach GitHub. Check your internet connection."
            case .http(404): "No releases found on GitHub for this project."
            case .http(403): "GitHub rate limit exceeded. Please try again later."
            case .http(let status) where status >= 500: "GitHub is temporarily unavailable. Please try again later."
            case .http(let status): "GitHub returned \(status)."
            case .malformed: "Invalid response from GitHub."
            case .missingTag: "GitHub release is missing a version tag."
            case .invalidPageURL: "GitHub release is missing a valid page URL."
            }
        }
    }

    /// Release builds stamp this from the Cargo version; a local bundle keeps
    /// the placeholder in `Info.plist`.
    package static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    /// Strips the `v` prefix release tags carry, so versions read alike.
    package static func displayVersion(_ version: String) -> String {
        var trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.first == "v" || trimmed.first == "V" { trimmed.removeFirst() }
        return trimmed
    }

    /// Parses `v1.2.3` or `1.2.3-beta.1` into its numeric triple.
    package static func semver(_ version: String) -> [Int]? {
        let parts = displayVersion(version).split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let major = number(parts[0]), let minor = number(parts[1]),
              let patch = number(parts[2].prefix(while: \.isNumber)) else { return nil }
        return [major, minor, patch]
    }

    package static func isNewer(_ latest: String, than current: String) -> Bool {
        guard let latest = semver(latest), let current = semver(current) else { return false }
        for (a, b) in zip(latest, current) {
            if a != b { return a > b }
        }
        return false
    }

    package static func check(currentVersion: String = UpdateChecker.currentVersion,
                              fetch: @escaping @Sendable (URL) async throws -> Data = UpdateChecker.fetch)
    async -> UpdateCheckResult {
        do {
            let payload = try decode(try await fetch(latestReleaseURL))
            guard let tag = payload.tagName.map(displayVersion), !tag.isEmpty else {
                throw CheckError.missingTag
            }
            guard let page = payload.htmlURL, let pageURL = URL(string: page),
                  pageURL.scheme == "https" else { throw CheckError.invalidPageURL }
            guard isNewer(tag, than: currentVersion) else {
                return .upToDate(currentVersion: currentVersion, latestVersion: tag)
            }
            return .available(AvailableUpdate(currentVersion: currentVersion, latestVersion: tag,
                                               name: payload.name, notes: payload.body, pageURL: pageURL))
        } catch let error as CheckError {
            return .failed(error.errorDescription ?? "Update check failed.")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    package static func fetch(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw CheckError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw CheckError.unreachable }
        guard (200..<300).contains(http.statusCode) else { throw CheckError.http(http.statusCode) }
        return data
    }

    private struct ReleasePayload: Decodable {
        let tagName: String?
        let name: String?
        let body: String?
        let htmlURL: String?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case body
            case htmlURL = "html_url"
        }
    }

    private static func decode(_ data: Data) throws -> ReleasePayload {
        do {
            return try JSONDecoder().decode(ReleasePayload.self, from: data)
        } catch {
            throw CheckError.malformed
        }
    }

    private static func number(_ text: Substring) -> Int? {
        guard !text.isEmpty, text.allSatisfy(\.isNumber) else { return nil }
        return Int(text)
    }
}

@MainActor @Observable
package final class UpdateMonitor {
    package private(set) var available: AvailableUpdate?
    package private(set) var isChecking = false

    @ObservationIgnored private let toasts: ToastCenter
    @ObservationIgnored private let currentVersion: String
    @ObservationIgnored private let check: @Sendable (String) async -> UpdateCheckResult

    package init(toasts: ToastCenter = .shared,
                 currentVersion: String = UpdateChecker.currentVersion,
                 check: @escaping @Sendable (String) async -> UpdateCheckResult = { await UpdateChecker.check(currentVersion: $0) }) {
        self.toasts = toasts
        self.currentVersion = currentVersion
        self.check = check
    }

    private(set) var inSettings = false

    func settingsClosed() {
        inSettings = false
        toasts.settingsClosed()
    }

    package func checkForUpdates(inSettings: Bool = false) {
        guard !isChecking, available == nil else { return }
        self.inSettings = inSettings
        isChecking = true
        let toastID = toasts.show(Toast(id: Self.toastID, kind: .loading, title: "Checking for updates…",
                                       duration: nil), inSettings: inSettings)
        Task { await finish(toastID: toastID) }
    }

    package func dismiss() { available = nil }

    private func finish(toastID: String?) async {
        let result = await check(currentVersion)
        if let toastID { toasts.dismiss(id: toastID) }
        isChecking = false
        switch result {
        case .upToDate(let current, _):
            toasts.show(Toast(id: UUID().uuidString, kind: .success, title: "You're up to date!",
                              description: "skd \(current) is the latest version."), inSettings: inSettings)
        case .failed(let message):
            toasts.show(Toast(id: UUID().uuidString, kind: .error, title: "Update check failed",
                              description: message), inSettings: inSettings)
        case .available(let update):
            available = update
        }
    }

    private static let toastID = "update-check"
}
