import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Saved connections and folders with search, quick connect and drag reordering.
///
/// The sidebar never touches the network or the Keychain itself: connecting is
/// `onConnect`, editing is `onEdit`, and every mutation goes through the store.
@MainActor
package struct ConnectionSidebar: View {
    // MARK: - Tree model

    private struct SidebarNode {
        let folder: ConnectionFolder?
        let connection: ConnectionRecord?
        let children: [SidebarNode]

        var name: String { folder?.name ?? connection?.name ?? "" }
    }

    /// One rendered line. The original nests divs; flattening keeps the same
    /// indentation while giving every row its own drop destination.
    private struct SidebarRow: Identifiable {
        let id: String
        let level: Int
        /// Path of the folder holding this row, `nil` at the root level.
        let parentPath: String?
        let folder: ConnectionFolder?
        let connection: ConnectionRecord?

        var isFolder: Bool { folder != nil }
        var folderPath: String? { folder?.path }
        var name: String { folder?.name ?? connection?.name ?? "" }
    }

    private enum SidebarDropPlacement: Equatable {
        case before, after, inside
    }

    private struct DropHint: Equatable {
        let id: String
        let placement: SidebarDropPlacement
    }

    private enum FolderDialog: Identifiable {
        case create(parentPath: String?)
        case rename(ConnectionFolder)
        case delete(ConnectionFolder)

        var id: String {
            switch self {
            case .create(let parentPath): return "create:\(parentPath ?? "")"
            case .rename(let folder): return "rename:\(folder.id)"
            case .delete(let folder): return "delete:\(folder.id)"
            }
        }
    }

    static let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
    private static let rowHeight: CGFloat = 28
    private static let controlInset: CGFloat = 10
    private static let rowInset: CGFloat = WorkspaceMetrics.contentInset - controlInset

    // MARK: - Inputs

    private let store: ConnectionStore
    private let colors: ChromeColors
    private let appearance: ChromeAppearance
    private let activeConnectionId: String?
    private let onConnect: (ConnectionRecord) -> Void
    private let onEdit: (ConnectionRecord) -> Void
    private let onNewConnection: () -> Void
    private let onNewLocalTerminal: () -> Void
    private let onToggleSidebar: () -> Void

    // MARK: - State

    @State private var search = ""
    @State private var selectedConnectionId: String?
    @FocusState private var searchFocused: Bool
    @State private var collapsedFolderIds: Set<String> = []
    @State private var hoveredRowId: String?
    @State private var detailsExpanded = false
    @State private var folderDialog: FolderDialog?
    @State private var dialogName = ""
    @State private var draggingId: String?
    @State private var dropHint: DropHint?

    package init(store: ConnectionStore,
                 colors: ChromeColors,
                 appearance: ChromeAppearance,
                 activeConnectionId: String?,
                 onConnect: @escaping (ConnectionRecord) -> Void,
                 onEdit: @escaping (ConnectionRecord) -> Void,
                 onNewConnection: @escaping () -> Void,
                 onNewLocalTerminal: @escaping () -> Void,
                 onToggleSidebar: @escaping () -> Void) {
        self.store = store
        self.colors = colors
        self.appearance = appearance
        self.activeConnectionId = activeConnectionId
        self.onConnect = onConnect
        self.onEdit = onEdit
        self.onNewConnection = onNewConnection
        self.onNewLocalTerminal = onNewLocalTerminal
        self.onToggleSidebar = onToggleSidebar
    }

    // MARK: - Body

    package var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow
            searchRow
            actionsRow
            titleRow
            tree
            detailsPane
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .font(Typography.Token.body.font)
        .foregroundStyle(colors.foreground)
        .clipShape(Self.shape)
        .modifier(WorkspaceGlass(colors: colors, shape: Self.shape))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Connections")
        .alert(dialogTitle, isPresented: dialogPresented, presenting: folderDialog) { dialog in
            dialogActions(dialog)
        } message: { dialog in
            Text(dialogMessage(dialog))
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack {
            Spacer(minLength: 80)
            iconButton("Toggle Connection Manager", .hideSidebar) { onToggleSidebar() }
        }
        .padding(.trailing, 8)
        .frame(height: WorkspaceMetrics.toolbarHeight - 2 * WorkspaceMetrics.sidebarInset)
    }

    private var titleRow: some View {
        HStack(spacing: 4) {
            Text("Connections")
                .font(Typography.Token.secondarySemibold.font)
                .foregroundStyle(colors.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
            quickConnectMenu
            ChromeIconMenu(title: "Add Connection or Folder", icon: .add, colors: colors) {
                Button("New Connection…", systemImage: "plus", action: onNewConnection)
                Button("New Connection Folder…", systemImage: "folder.badge.plus") {
                    startNewFolder(parentPath: nil)
                }
                if onlyDefaultFolder {
                    Button("New Subfolder in All Connections…", systemImage: "folder.badge.plus") {
                        startNewFolder(parentPath: ConnectionDefaults.rootFolderPath)
                    }
                }
            }
        }
        .padding(.leading, WorkspaceMetrics.contentInset)
        .padding(.trailing, Self.controlInset)
        .frame(height: 30)
    }

    private var searchRow: some View {
        HStack(spacing: 8) {
            ChromeIcon.search.view(size: 14)
                .frame(width: 16)
                .foregroundStyle(colors.muted)
            ZStack(alignment: .leading) {
                if search.isEmpty {
                    Text("Search connections")
                        .foregroundStyle(colors.muted)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextField("", text: $search)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .accessibilityLabel("Search connections")
                    .onKeyPress(.escape) {
                        search = ""
                        return .handled
                    }
            }
            .font(Typography.Token.dense.font)
            if !search.isEmpty {
                iconButton("Clear Search", .close, size: 12, box: 18) { search = "" }
            }
        }
        .padding(.horizontal, Self.rowInset)
        .frame(height: Self.rowHeight)
        .background(colors.foreground.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            if searchFocused {
                RoundedRectangle(cornerRadius: 7).strokeBorder(primaryColor, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .padding(.horizontal, Self.controlInset)
        .padding(.top, 8)
    }

    private var actionsRow: some View {
        Button(action: onNewLocalTerminal) {
            HStack(spacing: 8) {
                ChromeIcon.terminal.view(size: 16)
                    .foregroundStyle(primaryColor)
                Text("New Local Terminal")
                    .lineLimit(1)
            }
            .font(Typography.Token.body.font)
            .foregroundStyle(colors.foreground)
            .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
            .padding(.horizontal, Self.rowInset)
            .contentShape(Rectangle())
        }
        .buttonStyle(SidebarGhostButtonStyle(colors: colors))
        .help("New Local Terminal")
        .padding(.horizontal, Self.controlInset)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private var quickConnectMenu: some View {
        ChromeIconMenu(title: "Quick Connect", icon: .quickConnect, colors: colors) {
            Section {
                if recentConnections.isEmpty {
                    Text("No recent connections")
                        .font(Typography.Token.secondary.font)
                } else {
                    ForEach(recentConnections) { record in
                        Button { selectAndConnect(record) } label: {
                            HStack(spacing: 8) {
                                if let image = ChromeIcon.server.menuImage(size: 14) {
                                    Image(nsImage: image).renderingMode(.template)
                                }
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(record.name)
                                        .font(Typography.Token.body.font)
                                        .lineLimit(1)
                                    Text("\(record.username)@\(record.host)")
                                        .font(Typography.Token.secondary.font)
                                        .foregroundStyle(colors.muted)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
            } header: {
                Label {
                    Text("Recent Connections")
                } icon: {
                    if let image = ChromeIcon.clock.menuImage(size: 14) {
                        Image(nsImage: image).renderingMode(.template)
                    }
                }
                .labelStyle(.titleAndIcon)
            }

            Button("New SSH Connection", action: onNewConnection)
        }
    }

    // MARK: - Tree

    private var tree: some View {
        ScrollView {
            if !hasSavedConnections && trimmedQuery.isEmpty {
                emptyState
            } else if rows.isEmpty {
                filteredEmptyState
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        rowView(row)
                    }
                }
                .padding(.horizontal, Self.controlInset)
                .padding(.bottom, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // A drop that misses every row still has to end this drag session.
        .onDrop(of: [UTType.plainText], isTargeted: nil) { _ in
            draggingId = nil
            dropHint = nil
            return false
        }
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            ChromeIcon.server.view(size: 24)
                .foregroundStyle(colors.muted)
                .padding(.bottom, 12)
            Text("No connections yet")
                .font(Typography.Token.bodyMedium.font)
            Text("Add a server to keep your connections in one place.")
                .font(Typography.Token.dense.font)
                .foregroundStyle(colors.muted)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
                .padding(.bottom, 16)
            Button(action: onNewConnection) {
                HStack(spacing: 8) {
                    ChromeIcon.add.view(size: 16)
                    Text("New Connection")
                }
                .font(Typography.Token.denseMedium.font)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(SidebarOutlineButtonStyle(colors: colors))
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Self.controlInset)
        .padding(.vertical, 32)
    }

    private var filteredEmptyState: some View {
        VStack(spacing: 0) {
            Text("No matching connections")
                .font(Typography.Token.bodyMedium.font)
            Text("Try a name, host, or username.")
                .font(Typography.Token.dense.font)
                .foregroundStyle(colors.muted)
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Self.controlInset)
        .padding(.vertical, 32)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("No matching connections")
    }

    // MARK: - Rows

    @ViewBuilder
    private func rowView(_ row: SidebarRow) -> some View {
        if canDrag(row) {
            rowBody(row)
                .onDrag {
                    draggingId = row.id
                    return NSItemProvider(object: row.id as NSString)
                }
                .onDrop(of: [UTType.plainText], delegate: dropDelegate(for: row))
        } else {
            rowBody(row)
                .onDrop(of: [UTType.plainText], delegate: dropDelegate(for: row))
        }
    }

    @ViewBuilder
    private func rowBody(_ row: SidebarRow) -> some View {
        let expanded = row.folder.map { !collapsedFolderIds.contains($0.id) } ?? false
        let selected = row.connection != nil && row.id == selectedConnectionId
        let hint = dropHint?.id == row.id ? dropHint?.placement : nil
        let leading = CGFloat(row.level) * 16

        ZStack(alignment: .leading) {
            Button { handleSingleTap(row) } label: {
                HStack(spacing: 8) {
                    rowIcon(row, expanded: expanded)
                    Text(row.name)
                        .font(Typography.Token.body.font)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, leading + (row.isFolder ? 22 : Self.rowInset))
                .padding(.trailing, Self.rowInset)
                .frame(height: Self.rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .simultaneousGesture(TapGesture(count: 2).onEnded { handleDoubleTap(row) })
            .background(rowBackground(selected: selected, hovered: hoveredRowId == row.id))
            .overlay(alignment: .top) {
                if hint == .before { dropLine }
            }
            .overlay(alignment: .bottom) {
                if hint == .after { dropLine }
            }
            .overlay {
                if hint == .inside {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(primaryColor, lineWidth: 1)
                }
            }
            .opacity(draggingId == row.id ? 0.5 : 1)
            .onHover { hovering in
                if hovering {
                    hoveredRowId = row.id
                } else if hoveredRowId == row.id {
                    hoveredRowId = nil
                }
            }
            .help(row.connection.map { tooltip(for: $0) } ?? row.name)
            .accessibilityLabel(row.name)
            .accessibilityAddTraits(selected ? [.isSelected] : [])
            .contextMenu { rowMenu(row) }

            if row.folder != nil {
                chevronButton(row, expanded: expanded, leading: leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chevronButton(_ row: SidebarRow, expanded: Bool, leading: CGFloat) -> some View {
        Button { toggleFolder(row.id) } label: {
            (expanded ? ChromeIcon.down : ChromeIcon.chevronRight).view(size: 12)
                .frame(width: 20, height: 20)
                .foregroundStyle(colors.muted)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, leading)
        .accessibilityLabel(row.name)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }

    @ViewBuilder
    private func rowIcon(_ row: SidebarRow, expanded: Bool) -> some View {
        if row.folder != nil {
            (expanded ? ChromeIcon.folder : ChromeIcon.folderClosed).view(size: 16)
        } else if let record = row.connection {
            connectionIcon(record)
        }
    }

    /// `getIcon`: SSH is a server, the shell-ish protocols a monitor, and anything
    /// else (SFTP, FTP) keeps the unmuted default. `HardDrive` has no SVG in the
    /// native icon set, so WSL falls back to the monitor.
    private func connectionIcon(_ record: ConnectionRecord) -> some View {
        let icon: ChromeIcon
        var muted = true
        switch record.protocolName {
        case "SSH": icon = .server
        case "CMD", "PowerShell", "Shell": icon = .monitor
        case "WSL": icon = .monitor
        default:
            icon = .monitor
            muted = false
        }
        let active = colors.graphiteDark && record.id == activeConnectionId
        return icon.view(size: 16).foregroundStyle(active ? primaryColor : muted ? colors.muted : colors.foreground)
    }

    private func rowBackground(selected: Bool, hovered: Bool) -> some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(selected ? (appearance.isKey ? colors.selectedRow : colors.foreground.opacity(0.07))
                  : hovered ? colors.hoveredRow
                  : Color.clear)
    }

    private var dropLine: some View {
        Rectangle()
            .fill(primaryColor)
            .frame(height: 2)
            .padding(.horizontal, 6)
    }

    private var primaryColor: Color { Color(nsColor: colors.primary) }

    private func tooltip(for record: ConnectionRecord) -> String {
        [record.username, record.host].filter { !$0.isEmpty }.joined(separator: "@")
    }

    /// Single click: select a connection, or expand/collapse a folder.
    private func handleSingleTap(_ row: SidebarRow) {
        if let record = row.connection {
            selectedConnectionId = record.id
        } else if row.folder != nil {
            toggleFolder(row.id)
        }
    }

    /// Double click (via the row's `TapGesture(count: 2)`): connect.
    private func handleDoubleTap(_ row: SidebarRow) {
        guard let record = row.connection else { return }
        selectAndConnect(record)
    }

    private func selectAndConnect(_ record: ConnectionRecord) {
        selectedConnectionId = record.id
        onConnect(record)
    }

    private func toggleFolder(_ id: String) {
        if collapsedFolderIds.contains(id) {
            collapsedFolderIds.remove(id)
        } else {
            collapsedFolderIds.insert(id)
        }
    }

    // MARK: - Context menus

    @ViewBuilder
    private func rowMenu(_ row: SidebarRow) -> some View {
        if let record = row.connection {
            Button { selectAndConnect(record) } label: {
                menuLabel(record.id == activeConnectionId ? "Switch to Connection" : "Connect")
            }
            Button { onEdit(record) } label: { menuLabel("Edit Connection", .pencil) }
            Button { _ = store.duplicate(id: record.id) } label: {
                menuLabel("Duplicate Connection", .copy)
            }
            Divider()
            Button(role: .destructive) {
                if selectedConnectionId == record.id { selectedConnectionId = nil }
                store.delete(id: record.id)
            } label: {
                menuLabel("Delete Connection", .trash)
            }
        } else if let folder = row.folder {
            Button { startNewFolder(parentPath: folder.path) } label: {
                menuLabel("New Subfolder", .folderPlus)
            }
            if folder.path != ConnectionDefaults.rootFolderPath {
                Button { startRename(folder) } label: { menuLabel("Rename Folder", .folderEdit) }
                Divider()
                Button(role: .destructive) {
                    startDelete(folder)
                } label: {
                    menuLabel("Delete Folder", .trash)
                }
            }
        }
    }

    private func menuLabel(_ title: String, _ icon: ChromeIcon? = nil) -> some View {
        HStack(spacing: 8) {
            if let icon, let image = icon.menuImage(size: 16) {
                Image(nsImage: image).renderingMode(.template)
            }
            Text(title)
        }
    }

    // MARK: - Folder dialogs

    private var dialogPresented: Binding<Bool> {
        Binding(get: { folderDialog != nil }, set: { if !$0 { folderDialog = nil } })
    }

    private var dialogTitle: String {
        guard let folderDialog else { return "" }
        switch folderDialog {
        case .create: return "Create New Folder"
        case .rename: return "Rename Folder"
        case .delete: return "Delete Folder?"
        }
    }

    private func dialogMessage(_ dialog: FolderDialog) -> String {
        switch dialog {
        case .create(let parentPath):
            let base = "Create a new folder to organize your connections."
            guard let parentPath else { return base }
            return "\(base) Parent: \(parentPath)"
        case .rename(let folder):
            return "Rename the folder \"\(folder.name)\"."
        case .delete(let folder):
            return "Are you sure you want to delete the folder \"\(folder.name)\"? "
                + "This will also delete all connections and subfolders within it. "
                + "This action cannot be undone."
        }
    }

    @ViewBuilder
    private func dialogActions(_ dialog: FolderDialog) -> some View {
        switch dialog {
        case .create(let parentPath):
            TextField("Enter folder name", text: $dialogName)
            Button("Cancel", role: .cancel) { folderDialog = nil }
            Button("Create") { createFolder(parentPath: parentPath) }
        case .rename(let folder):
            TextField("Enter new folder name", text: $dialogName)
            Button("Cancel", role: .cancel) { folderDialog = nil }
            Button("Rename") { renameFolder(folder) }
        case .delete(let folder):
            Button("Cancel", role: .cancel) { folderDialog = nil }
            Button("Delete", role: .destructive) {
                store.deleteFolder(id: folder.id)
                folderDialog = nil
            }
        }
    }

    private func startNewFolder(parentPath: String?) {
        dialogName = ""
        folderDialog = .create(parentPath: parentPath)
    }

    private func startRename(_ folder: ConnectionFolder) {
        dialogName = folder.name
        folderDialog = .rename(folder)
    }

    private func startDelete(_ folder: ConnectionFolder) {
        folderDialog = .delete(folder)
    }

    private func createFolder(parentPath: String?) {
        let name = dialogName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { folderDialog = nil; return }
        _ = store.createFolder(name: name, parentPath: parentPath)
        folderDialog = nil
    }

    private func renameFolder(_ folder: ConnectionFolder) {
        let name = dialogName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { folderDialog = nil; return }
        store.renameFolder(id: folder.id, to: name)
        folderDialog = nil
    }

    // MARK: - Connection details

    @ViewBuilder
    private var detailsPane: some View {
        if let record = selectedRecord {
            VStack(alignment: .leading, spacing: 0) {
                Rectangle()
                    .fill(Color(nsColor: colors.panelBorder))
                    .frame(height: 1)
                Button { detailsExpanded.toggle() } label: {
                    HStack(spacing: 6) {
                        ChromeIcon.chevronRight.view(size: 14)
                            .rotationEffect(.degrees(detailsExpanded ? 90 : 0))
                        Text("Connection Details")
                            .font(Typography.Token.secondarySemibold.font)
                            .foregroundStyle(colors.muted)
                        Spacer(minLength: 0)
                    }
                    .frame(height: Self.rowHeight)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(SidebarGhostButtonStyle(colors: colors))
                .accessibilityValue(detailsExpanded ? "Expanded" : "Collapsed")
                if detailsExpanded {
                    detailsContent(record)
                }
            }
        }
    }

    private func detailsContent(_ record: ConnectionRecord) -> some View {
        let connected = record.id == activeConnectionId
        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                detailRow("Name", record.name)

                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("Type")
                        .font(Typography.Token.denseMedium.font)
                    Spacer(minLength: 0)
                    Text(record.protocolName)
                        .font(Typography.Token.dense.font)
                        .padding(.horizontal, 4)
                        .frame(height: 20)
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(Color(nsColor: colors.border), lineWidth: 1)
                        }
                }

                HStack(spacing: 8) {
                    Text("Status")
                        .font(Typography.Token.denseMedium.font)
                    Spacer(minLength: 0)
                    Circle()
                        .fill(connected ? Color(nsColor: ChromeColorValue.color("#197447"))
                              : Color(nsColor: colors.destructive))
                        .frame(width: 8, height: 8)
                    Text(connected ? "Connected" : "Disconnected")
                        .font(Typography.Token.dense.font)
                }

                if let date = ConnectionDefaults.date(from: record.lastConnected) {
                    detailRow("Last Connected", Self.formatted(date))
                }
            }

            if !record.host.isEmpty {
                Rectangle()
                    .fill(Color(nsColor: colors.border))
                    .frame(height: 1)
                VStack(alignment: .leading, spacing: 6) {
                    detailRow("Host", record.host)
                    if !record.username.isEmpty {
                        detailRow("Username", record.username)
                    }
                    detailRow("Port", String(record.port))
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(Typography.Token.denseMedium.font)
            Spacer(minLength: 0)
            Text(value)
                .font(Typography.Token.dense.font)
                .multilineTextAlignment(.trailing)
        }
    }

    /// `new Date(value).toLocaleString()`.
    private static func formatted(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .medium
        return formatter.string(from: date)
    }

    // MARK: - Drag and drop

    private func canDrag(_ row: SidebarRow) -> Bool {
        trimmedQuery.isEmpty && row.folder?.path != ConnectionDefaults.rootFolderPath
    }

    private func dropDelegate(for row: SidebarRow) -> SidebarDropDelegate {
        SidebarDropDelegate(
            onUpdate: { point in updateHint(for: row, point: point) },
            onExit: { if dropHint?.id == row.id { dropHint = nil } },
            onDrop: { point in applyDrop(on: row, point: point) })
    }

    private func draggingRow() -> SidebarRow? {
        guard let draggingId else { return nil }
        return rows.first { $0.id == draggingId }
    }

    private func updateHint(for row: SidebarRow, point: CGPoint) -> DropProposal? {
        guard let source = draggingRow(),
              let placement = placement(source: source, target: row, point: point) else {
            if dropHint?.id == row.id { dropHint = nil }
            return DropProposal(operation: .forbidden)
        }
        let next = DropHint(id: row.id, placement: placement)
        if dropHint != next { dropHint = next }
        return DropProposal(operation: .move)
    }

    private func placement(source: SidebarRow, target: SidebarRow,
                           point: CGPoint) -> SidebarDropPlacement? {
        guard source.id != target.id else { return nil }
        if let sourcePath = source.folderPath, let targetPath = target.folderPath,
           targetPath == sourcePath || targetPath.hasPrefix(sourcePath + "/") { return nil }
        if target.isFolder, target.folderPath == source.parentPath { return nil }

        let placement: SidebarDropPlacement
        if !target.isFolder {
            guard source.connection != nil else { return nil }
            placement = point.y < Self.rowHeight / 2 ? .before : .after
        } else if source.connection != nil {
            placement = .inside
        } else if (source.parentPath ?? "") != (target.parentPath ?? "") {
            placement = .inside
        } else {
            let edge = max(8, Self.rowHeight * 0.28)
            if point.y <= edge {
                placement = .before
            } else if point.y >= Self.rowHeight - edge {
                placement = .after
            } else {
                placement = .inside
            }
        }

        if placement == .inside, let name = source.folder?.name, let targetPath = target.folderPath,
           folderPaths.contains("\(targetPath)/\(name)") { return nil }
        return placement
    }

    /// `applyRowDrop`: before/after reorders siblings, inside moves into a folder.
    private func applyDrop(on row: SidebarRow, point: CGPoint) -> Bool {
        guard let source = draggingRow(),
              let placement = placement(source: source, target: row, point: point) else {
            draggingId = nil
            dropHint = nil
            return false
        }
        draggingId = nil
        dropHint = nil

        switch placement {
        case .before, .after:
            let order: ConnectionDropPlacement = placement == .before ? .before : .after
            if source.connection != nil, !row.isFolder {
                return store.reorderConnection(id: source.id, targetFolder: row.parentPath ?? "",
                                               targetId: row.id, placement: order)
            }
            if source.folder != nil, row.folder != nil {
                return store.reorderFolder(id: source.id, targetId: row.id, placement: order)
            }
            return false
        case .inside:
            guard let targetPath = row.folderPath else { return false }
            if source.folder != nil {
                return store.moveFolder(id: source.id, toParentPath: targetPath)
            }
            guard source.parentPath != targetPath else { return false }
            return store.moveConnection(id: source.id, toFolder: targetPath)
        }
    }

    // MARK: - Data

    private var trimmedQuery: String {
        search.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var recentConnections: [ConnectionRecord] { store.recent(limit: 8) }

    private var selectedRecord: ConnectionRecord? {
        guard let selectedConnectionId else { return nil }
        return store.connection(id: selectedConnectionId)
    }

    private var folderPaths: Set<String> { Set(store.folders.map(\.path)) }

    /// `hasSavedConnections`: the root folder alone does not count as saved data.
    private var hasSavedConnections: Bool {
        buildTree().contains { node in
            node.connection != nil
                || node.folder?.path != ConnectionDefaults.rootFolderPath
                || !node.children.isEmpty
        }
    }

    private var onlyDefaultFolder: Bool {
        store.folders.count == 1 && store.folders.first?.path == ConnectionDefaults.rootFolderPath
    }

    private var rows: [SidebarRow] {
        var result: [SidebarRow] = []
        let searching = !trimmedQuery.isEmpty
        func append(_ nodes: [SidebarNode], level: Int, parentPath: String?) {
            for node in nodes {
                if let folder = node.folder {
                    // Keep the real parent path for reordering. With multiple folders the
                    // default folder is also a drop destination, even when it's empty.
                    if onlyDefaultFolder {
                        append(node.children, level: level, parentPath: folder.path)
                        continue
                    }
                    result.append(SidebarRow(id: folder.id, level: level, parentPath: parentPath,
                                             folder: folder, connection: nil))
                    // A search expands every folder without touching the saved state.
                    if searching || !collapsedFolderIds.contains(folder.id) {
                        append(node.children, level: level + 1, parentPath: folder.path)
                    }
                } else if let connection = node.connection {
                    result.append(SidebarRow(id: connection.id, level: level, parentPath: parentPath,
                                             folder: nil, connection: connection))
                }
            }
        }
        append(filtered(buildTree()), level: 0, parentPath: nil)
        return result
    }

    /// `buildConnectionTree`: folders hang off their parent path, connections off
    /// the folder they name.
    private func buildTree() -> [SidebarNode] {
        var visited = Set<String>()
        func build(parentPath: String?) -> [SidebarNode] {
            var nodes: [SidebarNode] = []
            for folder in store.folders where folder.parentPath == parentPath {
                guard visited.insert(folder.path).inserted else { continue }
                var children = build(parentPath: folder.path)
                children += store.connections
                    .filter { $0.folder == folder.path }
                    .map { SidebarNode(folder: nil, connection: $0, children: []) }
                nodes.append(SidebarNode(folder: folder, connection: nil, children: children))
            }
            return nodes
        }
        return build(parentPath: nil)
    }

    /// `filteredConnections`: name, host or username, with a matching folder keeping
    /// all of its descendants.
    private func filtered(_ nodes: [SidebarNode], parentMatches: Bool = false) -> [SidebarNode] {
        let query = trimmedQuery
        guard !query.isEmpty else { return nodes }
        return nodes.compactMap { node in
            let matches = parentMatches
                || [node.name, node.connection?.host, node.connection?.username]
                    .compactMap { $0 }
                    .contains { $0.localizedCaseInsensitiveContains(query) }
            if node.connection != nil { return matches ? node : nil }
            let children = filtered(node.children, parentMatches: matches)
            guard matches || !children.isEmpty else { return nil }
            return SidebarNode(folder: node.folder, connection: nil, children: children)
        }
    }

    // MARK: - Chrome helpers

    private func iconButton(_ title: String, _ icon: ChromeIcon, size: CGFloat = 17, box: CGFloat = 28,
                            selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { icon.view(size: size) }
            .buttonStyle(ChromeButtonStyle(colors: colors, box: box, selected: selected))
            .accessibilityLabel(title)
            .help(title)
    }
}

// MARK: - Drop delegate

/// One drop destination per row; `info.location` is already in the row's space, so
/// the before/after/inside bands come straight from the pointer.
@MainActor
private struct SidebarDropDelegate: DropDelegate {
    let onUpdate: @MainActor (CGPoint) -> DropProposal?
    let onExit: @MainActor () -> Void
    let onDrop: @MainActor (CGPoint) -> Bool

    func dropEntered(info: DropInfo) {
        _ = onUpdate(info.location)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        onUpdate(info.location)
    }

    func dropExited(info: DropInfo) {
        onExit()
    }

    func performDrop(info: DropInfo) -> Bool {
        onDrop(info.location)
    }
}

// MARK: - Button styles

/// `--sidebar-row-hover` for the ghost buttons below the search field.
@MainActor
struct SidebarGhostButtonStyle: ButtonStyle {
    let colors: ChromeColors

    func makeBody(configuration: Configuration) -> some View {
        SidebarGhostButtonBody(label: configuration.label, colors: colors,
                               pressed: configuration.isPressed)
    }
}

@MainActor
private struct SidebarGhostButtonBody<Label: View>: View {
    let label: Label
    let colors: ChromeColors
    let pressed: Bool
    @State private var hovering = false

    var body: some View {
        label
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(pressed || hovering
                          ? colors.foreground.opacity(colors.dark ? 0.08 : 0.06)
                          : Color.clear)
            )
            .onHover { hovering = $0 }
    }
}

/// The empty state's `variant="outline"` button.
@MainActor
private struct SidebarOutlineButtonStyle: ButtonStyle {
    let colors: ChromeColors

    func makeBody(configuration: Configuration) -> some View {
        SidebarOutlineButtonBody(label: configuration.label, colors: colors,
                                 pressed: configuration.isPressed)
    }
}

@MainActor
private struct SidebarOutlineButtonBody<Label: View>: View {
    let label: Label
    let colors: ChromeColors
    let pressed: Bool
    @State private var hovering = false

    var body: some View {
        label
            .foregroundStyle(colors.foreground)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(pressed || hovering
                          ? colors.foreground.opacity(colors.dark ? 0.08 : 0.06)
                          : Color(nsColor: colors.card))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color(nsColor: colors.border), lineWidth: 0.5)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
