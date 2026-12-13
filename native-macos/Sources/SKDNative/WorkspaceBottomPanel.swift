import AppKit
import SwiftUI

/// Discrete layout breakpoints for the bottom panel bar so horizontal drags do
/// not re-evaluate the bar or file browser on every pixel.
enum BottomPanelBarLayout: Equatable {
    case compact
    case standard
    case withDirectory
    case wide

    init(width: CGFloat) {
        if width < 310 {
            self = .compact
        } else if width < 410 {
            self = .standard
        } else if width < 560 {
            self = .withDirectory
        } else {
            self = .wide
        }
    }

    var compact: Bool { self == .compact }
    var showsDirectory: Bool { self == .withDirectory || self == .wide }
    var inlineTools: Bool { self == .wide }
}

/// The same capsule heads the collapsed drawer, the file list and Compose.
@MainActor
struct BottomPanelBar: View {
    static let height: CGFloat = 46
    let workspace: Workspace
    let colors: ChromeColors
    let layout: BottomPanelBarLayout
    let toggle: () -> Void

    var fileTitle: String { workspace.activePane?.kind == .local ? "Local Files" : "Files" }
    var inlineTools: Bool { layout.inlineTools }
    private var expanded: Bool { workspace.showsBottomPanel }

    var body: some View {
        row {
            // Only read the shell's path here. Opening a listing or SFTP is the drawer's job.
            if !expanded, layout.showsDirectory, let pane = workspace.activePane, let path = pane.currentDirectory {
                directory(path, local: pane.kind == .local)
                    .padding(.leading, 4)
            }
            Spacer(minLength: 0)
        }
    }

    func row<Tools: View>(@ViewBuilder tools: () -> Tools) -> some View {
        let toggleTitle = expanded ? "Close Bottom Panel" : "Expand Bottom Panel"
        return HStack(spacing: 8) {
            BottomPanelCapsule(colors: colors, fileTitle: fileTitle, compact: layout.compact,
                               selection: expanded ? workspace.bottomPanelTab : nil) { tab in
                let shouldToggle = !expanded || workspace.bottomPanelTab == tab
                workspace.bottomPanelTab = tab
                if shouldToggle { toggle() }
            }
            tools()
            Button(action: toggle) {
                ChromeIcon.down.view(size: 11)
                    .rotationEffect(.degrees(expanded ? 0 : 180))
            }
            .buttonStyle(ChromeButtonStyle(colors: colors, box: 26, selected: false))
            .accessibilityLabel(toggleTitle)
            .help(toggleTitle)
        }
        .padding(.leading, WorkspaceMetrics.contentInset)
        .padding(.trailing, 12)
        .frame(height: Self.height)
    }

    private func directory(_ path: String, local: Bool) -> some View {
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
        .font(Typography.Token.dense.font)
        .foregroundStyle(colors.muted)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Current directory: \(path)")
        .help(path)
    }
}

@MainActor
private struct BottomPanelCapsule: View {
    let colors: ChromeColors
    let fileTitle: String
    let compact: Bool
    let selection: Workspace.BottomPanelTab?
    let select: (Workspace.BottomPanelTab) -> Void
    @State private var hovered: Workspace.BottomPanelTab?

    var body: some View {
        HStack(spacing: 0) {
            shortcut(fileTitle, "folder", .fileBrowser)
            Rectangle().fill(colors.hairline).frame(width: 1, height: 14)
                .opacity(selection == nil ? 1 : 0)
            shortcut("Compose", "square.and.pencil", .compose)
        }
        .padding(3)
        .modifier(WorkspaceGlass(colors: colors, shape: Capsule()))
        .fixedSize()
    }

    private func shortcut(_ title: String, _ symbol: String, _ tab: Workspace.BottomPanelTab) -> some View {
        let selected = selection == tab
        let highlight = hovered == tab
        let label = selection == nil || selected || highlight ? colors.foreground : colors.muted
        return Button { select(tab) } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .foregroundStyle(selected && !colors.increaseContrast ? Color(nsColor: colors.primary) : label)
                if !compact { Text(title).lineLimit(1) }
            }
            .font(Typography.Token.denseMedium.font)
            .foregroundStyle(label)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(selected ? colors.selectedRow : highlight ? colors.hoveredRow : .clear, in: Capsule())
            .overlay {
                if selected && colors.increaseContrast { Capsule().strokeBorder(colors.foreground) }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { inside in hovered = inside ? tab : nil }
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(selected ? "Collapse \(title)" : title)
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
