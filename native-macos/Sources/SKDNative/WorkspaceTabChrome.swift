import AppKit
import SwiftUI

/// One titlebar capsule per page, with the tabs of each pane kept together.
@MainActor
struct PageCapsule: View {
    static let height: CGFloat = 28
    private static let iconSize: CGFloat = 14
    private static let gap: CGFloat = 6
    private static let inset: CGFloat = 10
    private static let statusSize: CGFloat = 8

    let workspace: Workspace
    let page: WorkspacePage
    let sessions: [PaneSession]
    let colors: ChromeColors
    @State private var hoveredTabId: String?

    private var active: Bool { workspace.activePageId == page.id }
    private var isSingleTab: Bool {
        workspace.pages.count == 1 && sessions.count == 1 && sessions.first?.tabs.count == 1
    }

    var contentWidth: CGFloat {
        sessions.flatMap(\.tabs).reduce(CGFloat(sessions.count - 1)) { width, tab in
            width + tabWidth(tab, name: workspace.displayName(of: tab))
        }
    }

    private func tabWidth(_ tab: WorkspaceTab, name: String) -> CGFloat {
        let titleWidth = (name as NSString).size(withAttributes: [.font: Typography.Token.bodyMedium.nsFont]).width
        let statusWidth = tab.status == .connected ? 0 : Self.statusSize + Self.gap
        let width = ceil(titleWidth) + Self.iconSize + Self.gap + Self.inset * 2 + statusWidth
        return min(200, max(72, width))
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(sessions.enumerated()), id: \.element.groupId) { index, session in
                if index > 0 {
                    Rectangle().fill(colors.hairline).frame(width: 1)
                }
                ForEach(session.tabs, id: \.id) { tab in
                    tabLabel(tab, in: session).id(tab.id)
                }
            }
        }
        .frame(height: Self.height)
        .background {
            if active && !isSingleTab {
                RoundedRectangle(cornerRadius: 6).fill(colors.tabFill)
            } else if hoveredTabId != nil {
                RoundedRectangle(cornerRadius: 6).fill(colors.hoveredRow)
            }
        }
    }

    private func tabLabel(_ tab: WorkspaceTab, in session: PaneSession) -> some View {
        let selected = session.tab.id == tab.id
        let isOwner = selected && session.groupId == page.activeGroupId
        let hovered = hoveredTabId == tab.id
        let showClose = hovered && (isOwner || session.tabs.count > 1)
        let name = workspace.displayName(of: tab)
        let select = { workspace.activateTab(groupId: session.groupId, tabId: tab.id) }
        return Button(action: select) {
            HStack(spacing: Self.gap) {
                Color.clear.frame(width: Self.iconSize, height: Self.iconSize)
                    .accessibilityHidden(true)
                if tab.status != .connected {
                    Circle()
                        .fill(tab.status == .connecting ? SwiftUI.Color(nsColor: .systemOrange)
                              : tab.status == .pending ? SwiftUI.Color(nsColor: colors.primary)
                              : SwiftUI.Color(nsColor: colors.destructive))
                        .frame(width: Self.statusSize, height: Self.statusSize)
                }
                Text(name)
                    .font(active && selected ? Typography.Token.bodyMedium.font : Typography.Token.body.font)
                    .lineLimit(1)
            }
            .padding(.horizontal, Self.inset)
            .frame(width: tabWidth(tab, name: name), height: Self.height, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active && isOwner ? .isSelected : [])
        .foregroundStyle(active && selected ? colors.foreground : colors.muted)
        .background {
            if active && isOwner && (sessions.count > 1 || session.tabs.count > 1) {
                RoundedRectangle(cornerRadius: 5).fill(colors.selectedRow).padding(2)
            }
        }
        .overlay {
            TabDragSource(workspace: workspace, payload: TabDragPayload(groupId: session.groupId, tabId: tab.id),
                          indicatorColor: colors.primary, onClick: select)
                .accessibilityHidden(true)
        }
        .overlay(alignment: .leading) {
            Group {
                if showClose {
                    Button { workspace.closeTab(groupId: session.groupId, tabId: tab.id) } label: {
                        ChromeIcon.close.view(size: 12)
                            .frame(width: Self.iconSize, height: Self.height)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(colors.muted)
                    .accessibilityLabel("Close \(name)")
                } else {
                    (tab.filePage == nil ? ChromeIcon.terminal : ChromeIcon.folder).view(size: Self.iconSize)
                        .foregroundStyle(active && isOwner && colors.graphiteDark ? Color(nsColor: colors.primary) : colors.muted)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, Self.inset)
        }
        .onHover { inside in
            if inside { hoveredTabId = tab.id }
            else if hovered { hoveredTabId = nil }
        }
        .help(name)
        .contextMenu {
            TabContextMenu(workspace: workspace, groupId: session.groupId, tab: tab, tabs: session.tabs)
        }
    }
}

@MainActor
struct NewTabMenuView: View {
    let workspace: Workspace
    let colors: ChromeColors
    let dismiss: () -> Void
    @State private var query = ""
    @State private var activeIndex = -1
    @FocusState private var searchFocused: Bool

    private var all: [ConnectionRecord] {
        workspace.connections.connections.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    private var recent: [ConnectionRecord] { workspace.connections.recent(limit: 5) }

    private var searchResults: [ConnectionRecord] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        return all.filter {
            $0.name.localizedCaseInsensitiveContains(needle)
                || $0.host.localizedCaseInsensitiveContains(needle)
                || $0.username.localizedCaseInsensitiveContains(needle)
        }
    }

    private var visible: [ConnectionRecord] {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? recent + all : searchResults
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                row("New Local Terminal", .terminal) { open { workspace.openLocalTerminal() } }
                row("New Connection", .add) { open { workspace.newConnection() } }
            }
            .padding(4)

            Divider()

            HStack(spacing: 8) {
                ChromeIcon.search.view(size: 14).foregroundStyle(colors.muted)
                TextField("Search saved connections...", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onChange(of: query) { _, _ in activeIndex = -1 }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.return) {
                        guard visible.indices.contains(activeIndex) else { return .ignored }
                        open { workspace.connect(visible[activeIndex]) }
                        return .handled
                    }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .padding(8)
            .overlay(alignment: .bottom) { Divider() }

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if searchResults.isEmpty {
                            Text("No matching connections")
                                .font(Typography.Token.body.font)
                                .foregroundStyle(colors.muted)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                        } else {
                            heading("Search Results")
                            ForEach(Array(searchResults.enumerated()), id: \.element.id) { index, record in
                                item(record, index: index)
                            }
                        }
                    } else if all.isEmpty {
                        Text("No saved connections")
                            .font(Typography.Token.body.font)
                            .foregroundStyle(colors.muted)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                    } else {
                        if !recent.isEmpty {
                            HStack(spacing: 6) {
                                ChromeIcon.clock.view(size: 12)
                                Text("Recent Connections")
                            }
                            .font(Typography.Token.secondaryMedium.font)
                            .foregroundStyle(colors.muted)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            ForEach(Array(recent.enumerated()), id: \.element.id) { index, record in
                                item(record, index: index)
                            }
                        }
                        heading("All Connections")
                        ForEach(Array(all.enumerated()), id: \.element.id) { index, record in
                            item(record, index: recent.count + index)
                        }
                    }
                }
                .padding(4)
            }
            .frame(maxHeight: 420)
        }
        .frame(width: 340)
        .onAppear { searchFocused = true }
    }

    private func open(_ action: () -> Void) {
        dismiss()
        action()
    }

    private func move(_ direction: Int) {
        guard !visible.isEmpty else { return }
        if activeIndex < 0 {
            activeIndex = direction > 0 ? 0 : visible.count - 1
        } else {
            activeIndex = (activeIndex + direction + visible.count) % visible.count
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(Typography.Token.secondaryMedium.font)
            .foregroundStyle(colors.muted)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }

    private func item(_ record: ConnectionRecord, index: Int) -> some View {
        Button { open { workspace.connect(record) } } label: {
            HStack(alignment: .top, spacing: 8) {
                ChromeIcon.server.view(size: 14)
                    .foregroundStyle(colors.muted)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(record.name)
                            .font(Typography.Token.body.font)
                            .lineLimit(1)
                        Text(record.protocolName)
                            .font(Typography.Token.secondary.font)
                            .foregroundStyle(colors.muted)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(colors.foreground.opacity(0.08), in: RoundedRectangle(cornerRadius: 3))
                    }
                    Text(subtitle(of: record))
                        .font(Typography.Token.secondary.font)
                        .foregroundStyle(colors.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background {
                RoundedRectangle(cornerRadius: 4)
                    .fill(index == activeIndex ? colors.foreground.opacity(0.13) : SwiftUI.Color.clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func subtitle(of record: ConnectionRecord) -> String {
        let user = record.username.isEmpty ? "" : "\(record.username)@"
        let folder = record.folder.isEmpty || record.folder == ConnectionDefaults.rootFolderPath
            ? "" : " · \(record.folder)"
        return "\(user)\(record.host)\(folder)"
    }

    private func row(_ title: String, _ icon: ChromeIcon, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                icon.view(size: 16).foregroundStyle(colors.muted)
                Text(title)
            }
            .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

