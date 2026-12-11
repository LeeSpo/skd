// Native twin of the prompt in `src/lib/keyboard-interactive-context.tsx`.

import AppKit
import SwiftUI

/// Self-contained overlay: drop it into a `ZStack` above the window content.
@MainActor
package struct KeyboardInteractiveDialog: View {
    private let host: String
    private let challenge: KeyboardInteractiveChallenge
    private let colors: ChromeColors
    private let onSubmit: ([String]) -> Void
    private let onCancel: () -> Void
    @State private var answers: [String]

    package init(host: String,
                 challenge: KeyboardInteractiveChallenge,
                 colors: ChromeColors,
                 onSubmit: @escaping ([String]) -> Void,
                 onCancel: @escaping () -> Void) {
        self.host = host
        self.challenge = challenge
        self.colors = colors
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        _answers = State(initialValue: Array(repeating: "", count: challenge.prompts.count))
    }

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
                Text(challenge.name.isEmpty ? "Authentication Required" : challenge.name)
                    .font(Typography.Token.alertTitle.font)

                Text(challenge.instructions.isEmpty
                     ? "\(host) is asking for more information before it lets you in."
                     : challenge.instructions)
                    .font(Typography.Token.subhead.font)
                    .foregroundStyle(colors.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(challenge.prompts.enumerated()), id: \.offset) { index, prompt in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(prompt.prompt)
                            .font(Typography.Token.body.font)
                            .foregroundStyle(colors.muted)
                        Group {
                            if prompt.echo {
                                TextField("", text: $answers[index])
                            } else {
                                SecureField("", text: $answers[index])
                            }
                        }
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(colors.unexposedPaletteToken("input-background"),
                                    in: RoundedRectangle(cornerRadius: 6))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(Color(nsColor: colors.border), lineWidth: 0.5)
                        }
                    }
                }
            }

            HStack(spacing: 8) {                // footer: gap-2, justify-end
                Spacer(minLength: 0)
                cancelButton
                submitButton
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

    private var cancelButton: some View {
        Button(action: onCancel) {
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
        .keyboardShortcut(.cancelAction)        // Escape, like Radix's onOpenChange
    }

    private var submitButton: some View {
        Button { onSubmit(answers) } label: {
            Text("Continue")
                .font(Typography.Token.bodyMedium.font)
                .foregroundStyle(Color.white)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(Color(nsColor: colors.primary), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.defaultAction)       // Return
    }
}
