// Native twin of `src/components/host-key-trust-dialog.tsx`.

import AppKit
import SwiftUI

/// Self-contained overlay: drop it into a `ZStack` above the window content.
@MainActor
package struct HostKeyTrustDialog: View {
    private let host: String
    private let port: String
    private let fingerprint: String
    /// The fingerprint of the saved key; set only when the server's key changed.
    private let expectedFingerprint: String?
    private let colors: ChromeColors
    private let isTrusting: Bool
    private let onTrust: () -> Void
    private let onCancel: () -> Void

    package init(host: String,
                 port: String,
                 fingerprint: String,
                 expectedFingerprint: String? = nil,
                 colors: ChromeColors,
                 isTrusting: Bool,
                 onTrust: @escaping () -> Void,
                 onCancel: @escaping () -> Void) {
        self.host = host
        self.port = port
        self.fingerprint = fingerprint
        self.expectedFingerprint = expectedFingerprint
        self.colors = colors
        self.isTrusting = isTrusting
        self.onTrust = onTrust
        self.onCancel = onCancel
    }

    private var changed: Bool { expectedFingerprint != nil }

    package var body: some View {
        ZStack {
            // `AlertDialogOverlay` — `bg-black/15`; it also swallows clicks.
            Color.black.opacity(0.15)
                .contentShape(Rectangle())
                .accessibilityHidden(true)

            card
                .frame(maxWidth: 448)          // sm:max-w-md
                .padding(.horizontal, 16)      // max-w-[calc(100%-2rem)]
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var card: some View {
        VStack(spacing: 16) {                  // gap-4
            VStack(spacing: 8) {               // header gap-2, centred by .macos-alert
                Text(changed ? "Host Key Changed" : "Unknown Host Key")
                    .font(Typography.Token.alertTitle.font)

                VStack(spacing: 8) {           // space-y-2
                    Text(changed
                         ? "The saved key for \(host):\(port) does not match the key this server is presenting."
                         : "The host \(host):\(port) is not in your known hosts. Do you trust this host key?")
                        .font(Typography.Token.subhead.font)
                        .foregroundStyle(colors.muted)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    if changed, let expectedFingerprint {
                        fingerprintBlock(title: "Saved fingerprint", value: expectedFingerprint)
                    }
                    if !fingerprint.isEmpty {
                        fingerprintBlock(title: changed ? "Server fingerprint" : nil, value: fingerprint)
                    }
                }
            }

            HStack(spacing: 8) {                // footer: gap-2, justify-end
                Spacer(minLength: 0)
                cancelButton
                trustButton
            }
        }
        .padding(24)                            // p-6
        .background(colors.unexposedPaletteToken("popover"), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color(nsColor: colors.border), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.16), radius: 14, x: 0, y: 8)    // --shadow-dialog
        .shadow(color: .black.opacity(0.18), radius: 40, x: 0, y: 24)
        .foregroundStyle(colors.foreground)
        .accessibilityAddTraits(.isModal)
    }

    @ViewBuilder
    private func fingerprintBlock(title: String?, value: String) -> some View {
        VStack(spacing: 4) {
            if let title {
                Text(title)
                    .font(Typography.Token.subhead.font)
                    .foregroundStyle(colors.muted)
            }
            Text(value)
                .font(Typography.Token.denseMono.font)
                .textSelection(.enabled)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .padding(8)                       // p-2
                .background(colors.unexposedPaletteToken("muted"),
                            in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private var cancelButton: some View {
        Button {
            guard !isTrusting else { return }
            onCancel()
        } label: {
            Text("Cancel")
                .font(Typography.Token.bodyMedium.font)
                .foregroundStyle(colors.foreground)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(colors.unexposedPaletteToken("input-background"),
                            in: RoundedRectangle(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color(nsColor: colors.border), lineWidth: 0.5)
                }
        }
        .buttonStyle(.plain)
        .disabled(isTrusting)
        .opacity(isTrusting ? 0.5 : 1)          // disabled:opacity-50
        .keyboardShortcut(.cancelAction)        // Escape, like Radix's onOpenChange
    }

    private var trustButton: some View {
        Button {
            guard !isTrusting else { return }
            onTrust()
        } label: {
            Text(isTrusting ? "Trusting..." : (changed ? "Trust New Key and Connect" : "Trust and Connect"))
                .font(Typography.Token.bodyMedium.font)
                .foregroundStyle(Color.white)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(Color(nsColor: colors.primary), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .disabled(isTrusting)
        .opacity(isTrusting ? 0.5 : 1)
    }
}
