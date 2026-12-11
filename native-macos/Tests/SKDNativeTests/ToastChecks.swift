import Foundation
import SKDNative

private final class ToastFlag: @unchecked Sendable {
    var value = false
}

/// The toast center's contract with `sonner` in `src/components/ui/sonner.tsx`
/// and the `update-checker.tsx` loading pattern.
@MainActor
func toastCenterFollowsSonner() async throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "skd-native-toast-checks-\(UUID().uuidString)", directoryHint: .isDirectory)
    let settings = AppSettings(directory: directory)
    let center = ToastCenter(settings: settings)

    settings.enableNotifications = false
    try expect(center.success("Dropped") == nil && center.items.isEmpty,
               "Enable Notifications off must drop toasts instead of queueing them")
    settings.enableNotifications = true
    try expect(center.items.isEmpty, "Toasts raised while notifications were off must not replay")

    center.success("Shown")
    try expect(center.items.count == 1, "A toast must appear once notifications are on")
    let deadline = try unwrap(center.items.first?.expiresAt, "A timed toast needs a deadline")
    try expect(abs(deadline.timeIntervalSinceNow - 3) < 1, "The default duration must be three seconds")
    center.expire(now: Date().addingTimeInterval(10))
    try expect(center.items.isEmpty, "expire(now:) must remove a toast past its deadline")

    center.loading("Checking for updates…", id: "update-check")
    try expect(center.items.first?.expiresAt == nil, "A loading toast must stay until it is dismissed")
    center.expire(now: .distantFuture)
    try expect(center.items.count == 1, "A loading toast must survive expiry")
    center.dismiss(id: "update-check")
    try expect(center.items.isEmpty, "dismiss(id:) must remove the loading toast")

    center.success("First", id: "dedupe")
    let first = try unwrap(center.items.first, "The first toast went missing")
    center.error("Second", id: "dedupe")
    let second = try unwrap(center.items.first, "The updated toast went missing")
    try expect(center.items.count == 1, "The same id must update the toast instead of adding one")
    try expect(second.title == "Second" && second.kind == .error && second.revision > first.revision,
               "An update must replace the content and bump the revision")
    center.expire(now: try unwrap(first.expiresAt, "The first toast needs a deadline"))
    try expect(center.items.count == 1, "An outdated deadline must not dismiss an updated toast")

    center.dismissAll()
    for index in 0..<5 { center.info("Toast \(index)") }
    try expect(center.items.count == 3, "The stack must keep at most three toasts")
    try expect(center.items.first?.title == "Toast 4" && center.items.last?.title == "Toast 2",
               "The newest toast must be on top and the oldest ones must be evicted")

    center.dismissAll()
    center.warning("Hovered")
    let hovered = try unwrap(center.items.first, "The hovered toast went missing")
    center.setPaused(true, id: hovered.id)
    center.expire(now: Date().addingTimeInterval(60))
    try expect(center.items.count == 1, "A hovered toast must not expire")
    center.setPaused(false, id: hovered.id)
    center.expire(now: Date().addingTimeInterval(10))
    try expect(center.items.isEmpty, "Leaving the card must resume the countdown")

    let flag = ToastFlag()
    center.success("Downloaded file", action: ToastButton(label: "Open") { flag.value = true })
    let withAction = try unwrap(center.items.first, "The toast with an action went missing")
    try expect(withAction.action?.label == "Open", "The action button must reach the toast")
    withAction.action?.action()
    try expect(flag.value, "The action button's closure must stay callable")

    let timed = ToastCenter(settings: settings, sleep: { _ in })
    timed.success("Timed")
    try expect(timed.items.count == 1, "The timed toast went missing")
    try await Task.sleep(for: .milliseconds(50))
    try expect(timed.items.isEmpty, "A toast must dismiss itself once its timer fires")

    settings.enableNotifications = false
    settings.save()
    let reloaded = AppSettings(directory: directory)
    try expect(!reloaded.enableNotifications, "enableNotifications did not round-trip through settings.json")
    reloaded.resetToDefaults()
    try expect(reloaded.enableNotifications, "Reset to Defaults must restore notifications")

    for palette in ChromePalette.allCases {
        for dark in [true, false] {
            let variant = try unwrap(ChromeResources.appearance.palettes[palette.rawValue],
                                     "\(palette.rawValue) is missing from Appearance.json")
            let tokens = dark ? variant.dark : variant.light
            try expect(tokens["success"] != nil && tokens["warning"] != nil,
                       "\(palette.rawValue) \(dark ? "dark" : "light") has no success or warning token")
        }
    }
}
