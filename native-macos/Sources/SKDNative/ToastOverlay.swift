import AppKit
import SwiftUI

/// The stack the workspace mounts in its top-trailing corner, the native twin
/// of `<Toaster position="top-right" />` in `src/App.tsx:1623`.
@MainActor
package struct ToastStackView: View {
    let center: ToastCenter
    let colors: ChromeColors

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    package init(center: ToastCenter, colors: ChromeColors) {
        self.center = center
        self.colors = colors
    }

    package var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(center.items) { toast in
                ToastCard(toast: toast, colors: colors,
                          dismiss: { center.dismiss(id: toast.id) },
                          pause: { center.setPaused($0, id: toast.id) })
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .frame(width: 360)
        .animation(reduceMotion ? nil : .spring(duration: 0.22), value: center.items)
    }
}

@MainActor
private struct ToastCard: View {
    let toast: Toast
    let colors: ChromeColors
    let dismiss: () -> Void
    let pause: (Bool) -> Void

    private var tint: Color {
        switch toast.kind {
        case .success: colors.unexposedPaletteToken("success")
        case .error: Color(nsColor: colors.destructive)
        case .warning: colors.unexposedPaletteToken("warning")
        case .info: Color(nsColor: colors.primary)
        case .loading: colors.muted
        }
    }

    private var icon: ChromeIcon {
        switch toast.kind {
        case .success: .check
        case .error, .warning: .alert
        case .info: .info
        case .loading: .loader
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if toast.kind == .loading {
                    ConnectionProgressSpinner(tint: colors.muted)
                } else {
                    icon.view(size: 16).foregroundStyle(tint)
                }
            }
            .frame(width: 16, height: 16)
            .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                Text(toast.title)
                    .font(Typography.Token.bodyMedium.font)
                    .lineLimit(2)
                if let description = toast.description, !description.isEmpty {
                    Text(description)
                        .font(Typography.Token.dense.font)
                        .foregroundStyle(colors.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(12)
                        .textSelection(.enabled)
                }
                if toast.action != nil || toast.cancel != nil { buttons }
            }

            Spacer(minLength: 0)

            if toast.dismissible {
                Button { dismiss() } label: { ChromeIcon.close.view(size: 12) }
                    .buttonStyle(.plain)
                    .foregroundStyle(colors.muted)
                    .accessibilityLabel("Dismiss")
            }
        }
        .padding(12)
        // The card dismisses from its background only, so selecting the
        // description or pressing a button never closes it — `sonner.tsx:67-92`
        // skips those clicks the same way.
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(colors.unexposedPaletteToken("popover"))
                .onTapGesture { if toast.dismissible { dismiss() } }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(tint.opacity(0.3), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.3), radius: 10, x: 0, y: 4)
        .onHover { pause($0) }
    }

    @ViewBuilder
    private var buttons: some View {
        HStack(spacing: 8) {
            if let action = toast.action {
                Button(action.label) {
                    action.action()
                    dismiss()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            if let cancel = toast.cancel {
                Button(cancel.label) {
                    cancel.action()
                    dismiss()
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }
        }
        .padding(.top, 4)
    }
}
