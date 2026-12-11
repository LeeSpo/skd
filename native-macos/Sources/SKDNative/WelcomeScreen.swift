import AppKit
import SwiftUI

/// Native twin of `src/components/welcome-screen.tsx`.
@MainActor
package struct WelcomeScreen: View {
    package struct RecentConnection: Identifiable {
        package let id: String
        package let name: String
        package let username: String
        package let host: String

        package init(id: String, name: String, username: String, host: String) {
            self.id = id
            self.name = name
            self.username = username
            self.host = host
        }
    }

    private let appearance: ChromeAppearance
    private let version: String
    private let recentConnections: [RecentConnection]
    private let onNewConnection: () -> Void
    private let onNewLocalTerminal: (() -> Void)?
    private let onOpenSettings: () -> Void
    private let onQuickConnect: ((String) -> Void)?

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    package init(appearance: ChromeAppearance,
                 version: String,
                 recentConnections: [RecentConnection],
                 onNewConnection: @escaping () -> Void,
                 onNewLocalTerminal: (() -> Void)?,
                 onOpenSettings: @escaping () -> Void,
                 onQuickConnect: ((String) -> Void)?) {
        self.appearance = appearance
        self.version = version
        self.recentConnections = recentConnections
        self.onNewConnection = onNewConnection
        self.onNewLocalTerminal = onNewLocalTerminal
        self.onOpenSettings = onOpenSettings
        self.onQuickConnect = onQuickConnect
    }

    package var body: some View {
        let colors = ChromeColors(palette: appearance.palette, dark: scheme == .dark,
                                  reduceTransparency: reduceTransparency,
                                  increaseContrast: contrast == .increased)
        HStack(spacing: 0) {
            leftColumn(colors)
            if !recentConnections.isEmpty { recentColumn(colors) }
        }
        .frame(maxWidth: recentConnections.isEmpty ? 448 : 768)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: colors.workspaceBackground))
        .foregroundStyle(colors.foreground)
    }

    // MARK: - Left column

    private func leftColumn(_ colors: ChromeColors) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            appIcon
            Text("Your workspace, connected.")
                .font(Typography.Token.pageTitle.font)
            Text("Version \(version)")
                .font(Typography.Token.secondary.font)
                .foregroundStyle(colors.muted)
                .padding(.top, 4)
            Text("Remote servers and your local shell. One quiet place to get things done.")
                .font(Typography.Token.body.font)
                .foregroundStyle(colors.muted)
                .frame(maxWidth: 384, alignment: .leading)
                .padding(.top, 8)
            card(colors)
                .padding(.top, 28)
            preferencesButton(colors)
                .padding(.top, 12)
            Text("Saved connections are always within reach in the sidebar.")
                .font(Typography.Token.dense.font)
                .foregroundStyle(colors.muted)
                .padding(.top, 32)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 32)
        .padding(.vertical, 40)
    }

    @MainActor
    private static let appIconImage: NSImage? = {
        guard let url = ChromeResources.bundle.url(forResource: "AppIcon", withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }()

    private var appIcon: some View {
        Group {
            if let image = Self.appIconImage {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            }
        }
        .frame(width: 64, height: 64)
        .padding(.bottom, 24)
        .accessibilityHidden(true)
    }

    private func card(_ colors: ChromeColors) -> some View {
        VStack(spacing: 0) {
            Button(action: onNewConnection) {
                HStack(spacing: 12) {
                    ChromeIcon.server.view(size: 20)
                        .foregroundStyle(Color(nsColor: colors.primary))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Connect to a server").font(Typography.Token.body.font)
                        Text("Start a secure SSH or SFTP session")
                            .font(Typography.Token.dense.font)
                            .foregroundStyle(colors.muted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    ChromeIcon.arrowUpRight.view(size: 16).foregroundStyle(colors.muted)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(WelcomeRowStyle(colors: colors, cornerRadius: 0))

            if let onNewLocalTerminal {
                Button(action: onNewLocalTerminal) {
                    HStack(spacing: 12) {
                        ChromeIcon.terminal.view(size: 20).foregroundStyle(colors.muted)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Open a local terminal").font(Typography.Token.body.font)
                            Text("Work with the shell on this Mac")
                                .font(Typography.Token.dense.font)
                                .foregroundStyle(colors.muted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        ChromeIcon.chevronRight.view(size: 16).foregroundStyle(colors.muted)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WelcomeRowStyle(colors: colors, cornerRadius: 0))
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(Color(nsColor: colors.panelBorder))
                        .frame(height: 1)
                }
            }
        }
        .background(Color(nsColor: colors.card))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func preferencesButton(_ colors: ChromeColors) -> some View {
        Button(action: onOpenSettings) {
            HStack(spacing: 12) {
                ChromeIcon.settings2.view(size: 16)
                Text("Preferences")
                    .font(Typography.Token.body.font)
                    .frame(maxWidth: .infinity, alignment: .leading)
                keyHint(colors)
            }
            .foregroundStyle(colors.muted)
            .padding(.horizontal, 16)
            .frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(WelcomeRowStyle(colors: colors, cornerRadius: 6))
    }

    private func keyHint(_ colors: ChromeColors) -> some View {
        Text("⌘,")
            .font(Typography.Token.secondary.font)
            .foregroundStyle(colors.muted)
            .frame(minWidth: 24)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(Color(nsColor: colors.border), lineWidth: 1)
            }
    }

    // MARK: - Recent connections

    private func recentColumn(_ colors: ChromeColors) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Recent")
                .font(Typography.Token.secondarySemibold.font)
                .foregroundStyle(colors.muted)
                .padding(.horizontal, 8)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(recentConnections) { connection in
                    Button {
                        onQuickConnect?(connection.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(connection.name)
                                .font(Typography.Token.body.font)
                                .lineLimit(1)
                            Text("\(connection.username)@\(connection.host)")
                                .font(Typography.Token.secondary.font)
                                .foregroundStyle(colors.muted)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(WelcomeRowStyle(colors: colors, cornerRadius: 6))
                }
            }
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 40)
        .frame(width: 288)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Color(nsColor: colors.border))
                .frame(width: 1)
        }
    }
}

@MainActor
private struct WelcomeRowStyle: ButtonStyle {
    let colors: ChromeColors
    let cornerRadius: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        WelcomeRowBody(label: configuration.label, colors: colors,
                       cornerRadius: cornerRadius, pressed: configuration.isPressed)
    }
}

@MainActor
private struct WelcomeRowBody<Label: View>: View {
    let label: Label
    let colors: ChromeColors
    let cornerRadius: CGFloat
    let pressed: Bool
    @State private var hovering = false

    var body: some View {
        label
            .background(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(hovering || pressed ? colors.selectedRow : Color.clear)
            )
            .onHover { hovering = $0 }
    }
}
