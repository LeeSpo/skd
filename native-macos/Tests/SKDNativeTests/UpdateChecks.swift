import Foundation
import SKDNative

private enum ReleaseJSON {
    static func make(tag: String? = "v1.4.0", body: String? = "Fixes",
                     page: String? = "https://github.com/LeeSpo/skd/releases/tag/v1.4.0") throws -> Data {
        var object: [String: Any] = [:]
        if let tag { object["tag_name"] = tag }
        if let body { object["body"] = body }
        if let page { object["html_url"] = page }
        return try JSONSerialization.data(withJSONObject: object)
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func bump() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

@MainActor
private func settle(_ finished: @MainActor () -> Bool) async throws {
    for _ in 0..<200 {
        if finished() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw TestFailure(message: "The update check never finished")
}

/// Exercises semver comparison and the GitHub release payload mapping.
func updateCheckComparesVersionsAndMapsReleases() async throws {
    try expect(UpdateChecker.semver("v1.2.3") == [1, 2, 3], "A v-prefixed tag must parse")
    try expect(UpdateChecker.semver("1.2.3-beta.1") == [1, 2, 3], "A pre-release suffix must be ignored")
    try expect(UpdateChecker.semver("1.2") == nil && UpdateChecker.semver("x.y.z") == nil,
               "Incomplete or non-numeric versions must not parse")
    try expect(UpdateChecker.isNewer("1.3.0", than: "1.2.9"), "A higher minor must count as newer")
    try expect(!UpdateChecker.isNewer("1.2.9", than: "1.3.0") && !UpdateChecker.isNewer("1.3.0", than: "1.3.0"),
               "An older or equal version must not count as newer")

    let available = await UpdateChecker.check(currentVersion: "1.3.0",
                                              fetch: { _ in try ReleaseJSON.make() })
    guard case .available(let update) = available else {
        throw TestFailure(message: "A newer tag must report an available update")
    }
    try expect(update.currentVersion == "1.3.0" && update.latestVersion == "1.4.0",
               "The reported versions must drop the tag prefix")
    try expect(update.notes == "Fixes" &&
               update.pageURL.absoluteString == "https://github.com/LeeSpo/skd/releases/tag/v1.4.0",
               "The release notes and page URL must reach the dialog")

    let same = await UpdateChecker.check(currentVersion: "1.3.0",
                                         fetch: { _ in try ReleaseJSON.make(tag: "v1.3.0") })
    try expect(same == .upToDate(currentVersion: "1.3.0", latestVersion: "1.3.0"),
               "The published version must report up to date")
    let older = await UpdateChecker.check(currentVersion: "1.3.0",
                                          fetch: { _ in try ReleaseJSON.make(tag: "v1.2.0") })
    try expect(older == .upToDate(currentVersion: "1.3.0", latestVersion: "1.2.0"),
               "An older release must report up to date")

    let rateLimited = await UpdateChecker.check(currentVersion: "1.3.0",
                                                fetch: { _ in throw UpdateChecker.CheckError.http(403) })
    try expect(rateLimited == .failed("GitHub rate limit exceeded. Please try again later."),
               "A rate-limited response must explain itself")
    let malformed = await UpdateChecker.check(currentVersion: "1.3.0",
                                              fetch: { _ in Data("not json".utf8) })
    try expect(malformed == .failed("Invalid response from GitHub."),
               "A response that is not JSON must be reported as invalid")
    let untagged = await UpdateChecker.check(currentVersion: "1.3.0",
                                             fetch: { _ in try ReleaseJSON.make(tag: nil) })
    try expect(untagged == .failed("GitHub release is missing a version tag."),
               "A release without a tag must be reported")
    let insecure = await UpdateChecker.check(currentVersion: "1.3.0",
                                             fetch: { _ in try ReleaseJSON.make(page: "http://example.com") })
    try expect(insecure == .failed("GitHub release is missing a valid page URL."),
               "A non-HTTPS page URL must be rejected")
}

/// Exercises the toasts and the dialog state a manual check produces.
@MainActor
func updateMonitorReportsThroughToastsAndDialog() async throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "skd-native-update-checks-\(UUID().uuidString)", directoryHint: .isDirectory)
    let toasts = ToastCenter(settings: AppSettings(directory: directory))

    let current = UpdateMonitor(toasts: toasts, currentVersion: "1.3.0",
                                check: { _ in .upToDate(currentVersion: "1.3.0", latestVersion: "1.3.0") })
    current.checkForUpdates()
    try expect(current.isChecking && toasts.items.first?.kind == .loading,
               "A check must start with a loading toast")
    try await settle { !current.isChecking }
    try expect(current.available == nil, "An up-to-date result must not open the dialog")
    try expect(toasts.items.first?.kind == .success && toasts.items.first?.title == "You're up to date!",
               "An up-to-date result must confirm the installed version")

    toasts.dismissAll()
    let failed = UpdateMonitor(toasts: toasts, currentVersion: "1.3.0", check: { _ in .failed("No network") })
    failed.checkForUpdates()
    try await settle { !failed.isChecking }
    try expect(toasts.items.first?.kind == .error && toasts.items.first?.description == "No network",
               "A failed check must raise an error toast carrying the reason")

    toasts.dismissAll()
    let newer = UpdateMonitor(toasts: toasts, currentVersion: "1.3.0", check: { version in
        await UpdateChecker.check(currentVersion: version, fetch: { _ in try ReleaseJSON.make() })
    })
    newer.checkForUpdates()
    try await settle { !newer.isChecking }
    try expect(newer.available?.latestVersion == "1.4.0" && newer.available?.notes == "Fixes",
               "An available update must open the dialog with the release notes")
    try expect(toasts.items.isEmpty, "An available update must leave no toast behind")
    newer.dismiss()
    try expect(newer.available == nil, "dismiss() must close the dialog")

    toasts.dismissAll()
    let counter = CallCounter()
    let slow = UpdateMonitor(toasts: toasts, currentVersion: "1.3.0", check: { _ in
        counter.bump()
        try? await Task.sleep(for: .milliseconds(100))
        return .upToDate(currentVersion: "1.3.0", latestVersion: "1.3.0")
    })
    slow.checkForUpdates()
    slow.checkForUpdates()
    try await settle { !slow.isChecking }
    try expect(counter.value == 1, "A second check while one is running must be ignored")
}
