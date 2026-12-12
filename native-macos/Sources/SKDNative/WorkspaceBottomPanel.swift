import AppKit
import SwiftUI

/// Read the directory reported by the focused terminal. A collapsed panel
/// must not start a listing, attach SFTP or take focus from the shell.
@MainActor
struct PanelShortcuts: View {
    let workspace: Workspace
    let pane: Pane
    let colors: ChromeColors
    let width: CGFloat
    @State private var hovered: Workspace.BottomPanelTab?

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 0) {
                shortcut(pane.kind == .local ? "Local Files" : "Files", "folder", .fileBrowser)
                Rectangle().fill(colors.hairline).frame(width: 1, height: 14)
                shortcut("Compose", "square.and.pencil", .compose)
            }
            .padding(3)
            .modifier(WorkspaceGlass(colors: colors, shape: Capsule()))
            if width >= 410, let path = pane.currentDirectory {
                directory(path)
            }
            Spacer(minLength: 0)
            Button { workspace.toggleBottomPanel() } label: {
                Image(systemName: "chevron.up")
                    .font(Typography.Token.secondarySemibold.font)
            }
            .buttonStyle(ChromeButtonStyle(colors: colors, box: 26, selected: false))
            .accessibilityLabel("Expand Bottom Panel")
            .help("Expand Bottom Panel")
        }
        .font(Typography.Token.dense.font)
        .foregroundStyle(colors.muted)
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
        .frame(height: WorkspaceMetrics.shortcutsHeight)
    }

    private func shortcut(_ title: String, _ symbol: String, _ tab: Workspace.BottomPanelTab) -> some View {
        Button {
            workspace.bottomPanelTab = tab
            workspace.bottomPanelVisible = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                if width >= 310 { Text(title).lineLimit(1) }
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(hovered == tab ? colors.hoveredRow : .clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(colors.foreground)
        .onHover { inside in hovered = inside ? tab : nil }
        .accessibilityLabel(title)
        .help(title)
    }

    private func directory(_ path: String) -> some View {
        let local = pane.kind == .local
        let display = local ? (path as NSString).abbreviatingWithTildeInPath : path
        let home = local && (display == "~" || display.hasPrefix("~/"))
        let parts = display.split(separator: "/").dropFirst(home ? 1 : 0)
        return HStack(spacing: 6) {
            if home { Image(systemName: "house") }
            if !parts.isEmpty {
                Text((home ? "›  " : "/  ") + parts.joined(separator: "  ›  "))
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Text(display)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Current directory: \(path)")
        .help(path)
    }
}

package struct BottomPanelSizing {
    private let available: CGFloat
    private let savedSize: Double

    package init(available: CGFloat, savedSize: Double) {
        self.available = max(0, available)
        self.savedSize = savedSize.isFinite ? savedSize : AppSettingsDefaults.bottomPanelSize
    }

    package func height(translation: CGFloat = 0) -> CGFloat {
        let resting = min(available, max(0, available * savedSize / 100))
        return min(available, max(0, resting - translation))
    }

    package func resizedPercent(translation: CGFloat) -> Double? {
        let resizedHeight = height(translation: translation)
        guard available > 0, resizedHeight != height() else { return nil }
        return Double(resizedHeight / available) * 100
    }
}

/// A short underline marks the current tool or the focused side of a transfer tab.
struct FilePanelTitle: View {
    let title: String
    let active: Bool
    let colors: ChromeColors

    var body: some View {
        Text(title)
            .font(Typography.Token.denseMedium.font)
            .foregroundStyle(active ? colors.foreground : colors.muted)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) {
                if active {
                    Capsule().fill(colors.increaseContrast ? colors.foreground : Color(nsColor: colors.primary))
                        .frame(height: 2)
                }
            }
    }
}

/// Shared by Files and Compose. Keep the tabs and close button in the same
/// positions when changing modes, even if the file session is still attaching.
@MainActor
struct BottomPanelBar: View {
    static let height: CGFloat = 42
    let fileTitle: String
    @Binding var selection: Workspace.BottomPanelTab
    let colors: ChromeColors
    let inlineTools: Bool
    let close: () -> Void

    var body: some View { row { Spacer(minLength: 0) } }

    private func tab(_ title: String, _ item: Workspace.BottomPanelTab) -> some View {
        let active = selection == item
        return Button { selection = item } label: {
            FilePanelTitle(title: title, active: active, colors: colors)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    func row<Tools: View>(@ViewBuilder tools: () -> Tools) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 16) {
                tab(fileTitle, .fileBrowser)
                tab("Compose", .compose)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.leading, 4)
            tools()
            Button(action: close) { ChromeIcon.down.view(size: 11) }
                .buttonStyle(ChromeButtonStyle(colors: colors, box: 26, selected: false))
                .accessibilityLabel("Close Bottom Panel")
                .help("Close Bottom Panel")
        }
        .padding(.horizontal, 12)
        .frame(height: Self.height)
    }
}
