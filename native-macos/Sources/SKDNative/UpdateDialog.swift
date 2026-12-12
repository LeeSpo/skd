import AppKit
import SwiftUI

/// Self-contained overlay: drop it into a `ZStack` above the window content.
@MainActor
package struct UpdateDialog: View {
    private let update: AvailableUpdate
    private let colors: ChromeColors
    private let onOpen: () -> Void
    private let onDismiss: () -> Void

    package init(update: AvailableUpdate, colors: ChromeColors,
                 onOpen: @escaping () -> Void, onDismiss: @escaping () -> Void) {
        self.update = update
        self.colors = colors
        self.onOpen = onOpen
        self.onDismiss = onDismiss
    }

    package var body: some View {
        ZStack {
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
                Text("Update available")
                    .font(Typography.Token.alertTitle.font)

                Text("Version \(update.latestVersion) is now available. You have \(update.currentVersion).")
                    .font(Typography.Token.subhead.font)
                    .foregroundStyle(colors.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                notesBlock
            }

            HStack(spacing: 8) {                // footer: gap-2, justify-end
                Spacer(minLength: 0)
                laterButton
                openButton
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

    private var notesBlock: some View {
        let notes = update.notes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ScrollView {
            Text(notes.isEmpty ? "A new version is available with improvements and fixes." : notes)
                .font(Typography.Token.dense.font)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)                       // p-2
        }
        .frame(maxHeight: 192)                     // max-h-48
        .background(colors.unexposedPaletteToken("muted"), in: RoundedRectangle(cornerRadius: 6))
    }

    private var laterButton: some View {
        Button(action: onDismiss) {
            Text("Later")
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
        .keyboardShortcut(.cancelAction)        // Escape, like Radix's onOpenChange
    }

    private var openButton: some View {
        Button(action: onOpen) {
            Text("View on GitHub")
                .font(Typography.Token.bodyMedium.font)
                .foregroundStyle(Color.white)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(Color(nsColor: colors.primary), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
    }
}
