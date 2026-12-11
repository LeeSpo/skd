import Foundation
import Observation

/// `DEFAULT_TOAST_DURATION_MS` in `src/components/ui/sonner.tsx`. It lives
/// outside the center so `Toast` can use it without touching the main actor.
package let toastDefaultDuration: Duration = .seconds(3)

/// Native twin of the `sonner` toasts in `src/components/ui/sonner.tsx`: short
/// non-blocking banners with a title, an optional description and an optional
/// pair of buttons. `src/App.tsx:1623` mounts one `<Toaster />` at the app root,
/// so the native app keeps one center for the whole process.
package struct ToastButton: Sendable {
    package let label: String
    package let action: @MainActor @Sendable () -> Void

    package init(label: String, action: @escaping @MainActor @Sendable () -> Void) {
        self.label = label
        self.action = action
    }
}

package struct Toast: Identifiable, Equatable, Sendable {
    package enum Kind: String, Sendable { case success, error, info, warning, loading }

    package let id: String
    package var kind: Kind
    package var title: String
    package var description: String?
    /// `nil` keeps the toast up until `dismiss(id:)`, like `toast.loading`.
    package var duration: Duration?
    package var action: ToastButton?
    package var cancel: ToastButton?
    package var dismissible: Bool
    /// Bumped whenever the toast is replaced, so a timer scheduled for an
    /// earlier version cannot dismiss the current one.
    package var revision: Int
    package var expiresAt: Date?

    package init(id: String, kind: Kind, title: String, description: String? = nil,
                 duration: Duration? = toastDefaultDuration,
                 action: ToastButton? = nil, cancel: ToastButton? = nil,
                 dismissible: Bool = true, revision: Int = 0, expiresAt: Date? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.description = description
        self.duration = duration
        self.action = action
        self.cancel = cancel
        self.dismissible = dismissible
        self.revision = revision
        self.expiresAt = expiresAt
    }

    package static func == (lhs: Toast, rhs: Toast) -> Bool {
        lhs.id == rhs.id && lhs.revision == rhs.revision
    }
}

@MainActor @Observable
package final class ToastCenter {
    package static let shared = ToastCenter()

    /// Newest first; the stack renders the first item at the top.
    package private(set) var items: [Toast] = []
    package var maxVisible = 3

    @ObservationIgnored private weak var settings: AppSettings?
    @ObservationIgnored private var timers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var pausedRemaining: [String: Duration] = [:]
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    package init(settings: AppSettings? = nil,
                 sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task<Never, Never>.sleep(for: $0) }) {
        self.settings = settings
        self.sleep = sleep
    }

    package func attach(settings: AppSettings) { self.settings = settings }

    /// `enableNotifications === false` unmounts the web Toaster, so nothing is
    /// queued and nothing is replayed later.
    package var isEnabled: Bool { settings?.enableNotifications ?? true }

    // MARK: - Enqueue

    @discardableResult
    package func show(_ toast: Toast) -> String? {
        guard isEnabled else { return nil }
        var toast = toast
        toast.expiresAt = toast.duration.map { Date().addingTimeInterval($0 / .seconds(1)) }
        if let index = items.firstIndex(where: { $0.id == toast.id }) {
            toast.revision = items[index].revision + 1
            items[index] = toast
        } else {
            items.insert(toast, at: 0)
        }
        pausedRemaining[toast.id] = nil
        schedule(toast)
        while items.count > maxVisible, let oldest = items.last {
            dismiss(id: oldest.id)
        }
        return toast.id
    }

    @discardableResult
    package func success(_ title: String, description: String? = nil,
                         duration: Duration? = toastDefaultDuration, id: String? = nil,
                         action: ToastButton? = nil, cancel: ToastButton? = nil) -> String? {
        show(Toast(id: id ?? UUID().uuidString, kind: .success, title: title, description: description,
                   duration: duration, action: action, cancel: cancel))
    }

    @discardableResult
    package func error(_ title: String, description: String? = nil,
                       duration: Duration? = toastDefaultDuration, id: String? = nil,
                       action: ToastButton? = nil, cancel: ToastButton? = nil) -> String? {
        show(Toast(id: id ?? UUID().uuidString, kind: .error, title: title, description: description,
                   duration: duration, action: action, cancel: cancel))
    }

    @discardableResult
    package func info(_ title: String, description: String? = nil,
                      duration: Duration? = toastDefaultDuration, id: String? = nil,
                      action: ToastButton? = nil, cancel: ToastButton? = nil) -> String? {
        show(Toast(id: id ?? UUID().uuidString, kind: .info, title: title, description: description,
                   duration: duration, action: action, cancel: cancel))
    }

    @discardableResult
    package func warning(_ title: String, description: String? = nil,
                         duration: Duration? = toastDefaultDuration, id: String? = nil,
                         action: ToastButton? = nil, cancel: ToastButton? = nil) -> String? {
        show(Toast(id: id ?? UUID().uuidString, kind: .warning, title: title, description: description,
                   duration: duration, action: action, cancel: cancel))
    }

    /// Stays up until `dismiss(id:)`, like `toast.loading` in `update-checker.tsx`.
    @discardableResult
    package func loading(_ title: String, description: String? = nil, id: String? = nil) -> String? {
        show(Toast(id: id ?? UUID().uuidString, kind: .loading, title: title, description: description,
                   duration: nil))
    }

    // MARK: - Lifecycle

    package func update(id: String, kind: Toast.Kind? = nil, title: String? = nil,
                        description: String? = nil, duration: Duration? = nil) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var toast = items[index]
        if let kind { toast.kind = kind }
        if let title { toast.title = title }
        if let description { toast.description = description }
        if let duration { toast.duration = duration }
        toast.revision += 1
        toast.expiresAt = toast.duration.map { Date().addingTimeInterval($0 / .seconds(1)) }
        items[index] = toast
        pausedRemaining[id] = nil
        schedule(toast)
    }

    package func dismiss(id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items.remove(at: index)
        timers[id]?.cancel()
        timers[id] = nil
        pausedRemaining[id] = nil
    }

    package func dismissAll() {
        items.removeAll()
        for task in timers.values { task.cancel() }
        timers.removeAll()
        pausedRemaining.removeAll()
    }

    /// Hovering a card holds its countdown; leaving resumes what was left.
    package func setPaused(_ paused: Bool, id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if paused {
            guard pausedRemaining[id] == nil, let expiresAt = items[index].expiresAt else { return }
            timers[id]?.cancel()
            timers[id] = nil
            pausedRemaining[id] = .seconds(max(0, expiresAt.timeIntervalSinceNow))
            // No deadline while hovered, so nothing can expire it meanwhile.
            items[index].expiresAt = nil
        } else {
            guard let remaining = pausedRemaining.removeValue(forKey: id) else { return }
            items[index].expiresAt = Date().addingTimeInterval(remaining / .seconds(1))
            schedule(items[index])
        }
    }

    /// Removes every toast whose deadline has passed. The checks drive expiry
    /// through this instead of waiting for the timers.
    package func expire(now: Date) {
        for toast in items {
            guard let expiresAt = toast.expiresAt, expiresAt <= now else { continue }
            dismiss(id: toast.id)
        }
    }

    // MARK: - Timers

    private func schedule(_ toast: Toast) {
        timers[toast.id]?.cancel()
        guard let expiresAt = toast.expiresAt else {
            timers[toast.id] = nil
            return
        }
        let id = toast.id
        let revision = toast.revision
        let delay = Duration.seconds(max(0, expiresAt.timeIntervalSinceNow))
        timers[id] = Task { [weak self] in
            guard let self else { return }
            try? await self.sleep(delay)
            guard !Task.isCancelled else { return }
            self.expireOne(id: id, revision: revision)
        }
    }

    private func expireOne(id: String, revision: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }),
              items[index].revision == revision else { return }
        dismiss(id: id)
    }
}
