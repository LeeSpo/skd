// Native twin of `src/components/connection-progress.tsx`.
//
// Stage and error-kind ids are the `ConnectStage::as_str()` / `ConnectErrorKind`
// ids the Rust bridge reports, so they match `src/lib/connection-diagnostics.ts`.
// Every string is hardcoded English taken from `src/locales/en.json`.

import AppKit
import SwiftUI

extension ChromeColors {
    /// Palette tokens the shared chrome does not surface (`popover`, `muted`,
    /// `input-background`); same lookup as the private `ChromeColors.color(_:)`.
    func unexposedPaletteToken(_ name: String) -> Color {
        guard let variant = ChromeResources.appearance.palettes[palette.rawValue],
              let raw = (dark ? variant.dark : variant.light)[name] else {
            fatalError("Palette \(palette.rawValue) has no token \(name)")
        }
        return Color(nsColor: ChromeColorValue.color(raw))
    }
}

@MainActor
package struct ConnectionAttempt: Equatable {
    package enum Status: Equatable {
        case connecting, awaitingHostKey, failed
    }

    package var stages: [String]
    package var currentStage: String?
    package var failedStage: String?
    package var status: Status
    /// A `ConnectErrorKind` id, `nil` when unknown.
    package var errorKind: String?
    /// Raw technical message.
    package var message: String?

    package init(stages: [String] = ConnectionAttempt.sshStages,
                 currentStage: String? = nil,
                 failedStage: String? = nil,
                 status: Status = .connecting,
                 errorKind: String? = nil,
                 message: String? = nil) {
        self.stages = stages
        self.currentStage = currentStage
        self.failedStage = failedStage
        self.status = status
        self.errorKind = errorKind
        self.message = message
    }

    /// `SSH_CONNECT_STAGES` in `src/lib/connection-diagnostics.ts`.
    package static let sshStages: [String] = [
        "resolvingDns", "establishingTcp", "sshHandshake", "verifyingHostKey",
        "authenticating", "requestingPty", "connected",
    ]
}

fileprivate enum ConnectionStageStatus {
    case pending, active, done, failed
}

/// `computeStageStatuses` in `src/lib/connection-diagnostics.ts`.
private func connectionStageStatuses(stages: [String],
                                    currentStage: String?,
                                    failedStage: String?) -> [ConnectionStageStatus] {
    // An empty id is falsy in the original, so it never counts as a stage.
    let failed = failedStage.flatMap { $0.isEmpty ? nil : $0 }
    let current = currentStage.flatMap { $0.isEmpty ? nil : $0 }
    guard failed != nil || current != nil else {
        return Array(repeating: .pending, count: stages.count)
    }

    let failedIndex = failed.flatMap { stages.firstIndex(of: $0) } ?? -1
    let currentIndex = current.flatMap { stages.firstIndex(of: $0) } ?? -1

    return stages.indices.map { index in
        if failedIndex >= 0 {
            if index < failedIndex { return .done }
            return index == failedIndex ? .failed : .pending
        }
        guard currentIndex >= 0 else { return .pending }
        if index < currentIndex { return .done }
        if index == currentIndex { return stages[index] == "connected" ? .done : .active }
        return .pending
    }
}

/// `h-2 rounded-full` segment; `animate-pulse` is driven by the timeline.
@MainActor
private struct ConnectionProgressSegment: View {
    let status: ConnectionStageStatus
    let fill: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isActive = status == .active && !reduceMotion
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isActive)) { context in
            // Opacity 1 → 0.5 → 1 over two seconds, eased like Tailwind's pulse.
            let phase = context.date.timeIntervalSinceReferenceDate / 2
            let wave = 0.5 * (1 + cos(2 * Double.pi * (phase - phase.rounded(.down))))
            Capsule()
                .fill(fill)
                .opacity(isActive ? 1 - 0.5 * wave : 1)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 8)
    }
}

/// `Loader2 animate-spin` — one turn per second.
@MainActor
package struct ConnectionProgressSpinner: View {
    let tint: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    package var body: some View {
        let icon = ChromeIcon.loader.view(size: 14)
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion)) { context in
            let turns = context.date.timeIntervalSinceReferenceDate
            icon.rotationEffect(.degrees(turns.truncatingRemainder(dividingBy: 1) * 360))
        }
        .foregroundStyle(tint)
    }
}

@MainActor
package struct ConnectionProgressSegments: View {
    private static let stageLabels: [String: String] = [
        "resolvingDns": "Resolving hostname",
        "establishingTcp": "Establishing TCP connection",
        "sshHandshake": "Performing SSH handshake",
        "verifyingHostKey": "Verifying host key",
        "authenticating": "Authenticating user",
        "requestingPty": "Requesting PTY",
        "connected": "Connected",
        "openingSftp": "Initializing SFTP",
        "ftpGreeting": "Waiting for FTP server greeting",
        "tlsHandshake": "Performing TLS handshake",
        "settingTransferMode": "Setting transfer mode",
    ]

    private let attempt: ConnectionAttempt?
    private let colors: ChromeColors

    package init(attempt: ConnectionAttempt?, colors: ChromeColors) {
        self.attempt = attempt
        self.colors = colors
    }

    package var body: some View {
        // A shorter reported list is legitimate: the original renders
        // `attempt?.stages ?? SSH_CONNECT_STAGES`.
        let stages = attempt?.stages ?? ConnectionAttempt.sshStages
        let statuses = connectionStageStatuses(stages: stages,
                                               currentStage: attempt?.currentStage,
                                               failedStage: attempt?.failedStage)
        let displayStage = attempt?.failedStage ?? attempt?.currentStage
        let isFailed = attempt?.status == .failed
        let done = statuses.filter { $0 == .done }.count

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                ForEach(stages.indices, id: \.self) { index in
                    ConnectionProgressSegment(status: statuses[index],
                                              fill: fill(for: statuses[index]))
                        .help(Self.stageLabels[stages[index]] ?? stages[index])
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Connection progress")
            .accessibilityValue("\(done) of \(stages.count) stages complete")
            .accessibilityAddTraits(.updatesFrequently)

            HStack(spacing: 8) {
                if attempt == nil || attempt?.status == .connecting {
                    ConnectionProgressSpinner(tint: Color(nsColor: colors.primary))
                } else if isFailed {
                    ChromeIcon.alert.view(size: 14)
                        .foregroundStyle(Color(nsColor: colors.destructive))
                }
                Text(statusText(displayStage: displayStage))
                    .font(Typography.Token.dense.font)
                    .foregroundStyle(isFailed ? Color(nsColor: colors.destructive) : colors.muted)
            }
            .frame(minHeight: 20, alignment: .leading)
        }
    }

    private func fill(for status: ConnectionStageStatus) -> Color {
        switch status {
        case .done: Color(nsColor: ChromeColorValue.color("#10b981"))  // bg-emerald-500
        case .active: Color(nsColor: colors.primary)                   // bg-primary
        case .failed: Color(nsColor: colors.destructive)               // bg-destructive
        case .pending: colors.muted.opacity(0.2)                       // bg-muted-foreground/20
        }
    }

    private func statusText(displayStage: String?) -> String {
        if attempt?.status == .awaitingHostKey { return "Waiting for host key confirmation" }
        if let stage = displayStage, !stage.isEmpty { return Self.stageLabels[stage] ?? stage }
        return "Preparing connection"
    }
}

@MainActor
package struct ConnectionFailureView: View {
    private static let errorTitles: [String: String] = [
        "dnsFailure": "DNS resolution failed",
        "tcpTimeout": "TCP connection timed out",
        "connectionRefused": "Connection refused",
        "networkUnreachable": "Network unreachable",
        "proxyFailure": "Proxy connection failed",
        "sshHandshakeFailed": "SSH handshake failed",
        "sshAlgorithmIncompatible": "SSH algorithms incompatible",
        "hostKeyMismatch": "Host key mismatch",
        "hostKeyUnknown": "Unknown host key",
        "authenticationFailed": "Authentication failed",
        "passwordIncorrect": "Incorrect password",
        "publicKeyUnauthorized": "Public key not authorized",
        "privateKeyFormatUnsupported": "Private key format not supported",
        "privateKeyPassphraseIncorrect": "Incorrect private key passphrase",
        "keyboardInteractiveRejected": "Interactive authentication rejected",
        "keyboardInteractiveTimeout": "Interactive authentication timed out",
        "ptyCreateFailed": "Failed to create PTY",
        "cancelled": "Connection cancelled",
        "unknown": "Connection failed",
    ]

    /// `EDITABLE_ERROR_KINDS` plus `hostKeyMismatch`.
    private static let editableErrorKinds: Set<String> = [
        "dnsFailure", "connectionRefused", "authenticationFailed", "passwordIncorrect",
        "publicKeyUnauthorized", "privateKeyFormatUnsupported",
        "privateKeyPassphraseIncorrect", "keyboardInteractiveRejected", "hostKeyMismatch",
    ]

    private let attempt: ConnectionAttempt
    private let colors: ChromeColors
    private let onRetry: () -> Void
    private let onEdit: (() -> Void)?

    @State private var showsDetails = false

    package init(attempt: ConnectionAttempt,
                 colors: ChromeColors,
                 onRetry: @escaping () -> Void,
                 onEdit: (() -> Void)? = nil) {
        self.attempt = attempt
        self.colors = colors
        self.onRetry = onRetry
        self.onEdit = onEdit
    }

    package var body: some View {
        let errorKind = attempt.errorKind ?? "unknown"
        VStack(spacing: 0) {
            card(errorKind: errorKind)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)                                   // p-6
        .background(colors.unexposedPaletteToken("muted").opacity(0.2))  // bg-muted/20
    }

    private func card(errorKind: String) -> some View {
        let canRetry = errorKind != "hostKeyMismatch"
        let canEdit = onEdit != nil || Self.editableErrorKinds.contains(errorKind)
        return VStack(alignment: .leading, spacing: 20) {   // space-y-5
            ConnectionProgressSegments(attempt: attempt, colors: colors)

            VStack(alignment: .leading, spacing: 4) {       // space-y-1
                Text(Self.errorTitles[errorKind] ?? "Connection failed")
                    .font(Typography.Token.groupTitle.font)
                    .foregroundStyle(Color(nsColor: colors.destructive))
                Text("The connection stopped before the session became ready.")
                    .font(Typography.Token.subhead.font)
                    .foregroundStyle(colors.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let message = attempt.message, !message.isEmpty {
                technicalDetails(message)
            }

            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if canEdit {
                    button("Edit connection", icon: .settings2, primary: false) { onEdit?() }
                }
                if canRetry {
                    button("Retry", icon: .retry, primary: true, action: onRetry)
                }
            }
        }
        .frame(maxWidth: 576)                                  // max-w-xl
        .padding(20)                                           // p-5
        .background(Color(nsColor: colors.card), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color(nsColor: colors.border), lineWidth: 1)
        }
    }

    private func technicalDetails(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { showsDetails.toggle() }
            } label: {
                HStack(spacing: 6) {
                    ChromeIcon.chevronRight.view(size: 12)
                        .rotationEffect(.degrees(showsDetails ? 90 : 0))
                    Text("Technical details").font(Typography.Token.denseMedium.font)
                }
                .foregroundStyle(colors.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showsDetails {
                Text(message)
                    .font(Typography.Token.denseMono.font)
                    .foregroundStyle(colors.foreground)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)                               // px-3
        .padding(.vertical, 8)                                 // py-2
        .background(colors.unexposedPaletteToken("muted").opacity(0.3),
                    in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Color(nsColor: colors.border), lineWidth: 1)
        }
    }

    /// `Button size="sm"` — `h-6`, `px-2.5`, 12pt label, 16pt icon.
    private func button(_ title: String, icon: ChromeIcon, primary: Bool,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                icon.view(size: 16)
                Text(title).font(Typography.Token.denseMedium.font)
            }
            .foregroundStyle(primary ? Color.white : colors.foreground)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(primary ? Color(nsColor: colors.primary)
                        : colors.unexposedPaletteToken("input-background"),
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(primary ? Color.clear : Color(nsColor: colors.border),
                                  lineWidth: 0.5)
            }
        }
        .buttonStyle(.plain)
    }
}
