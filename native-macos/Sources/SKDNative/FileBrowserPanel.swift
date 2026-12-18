import AppKit
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

private struct Crumb: Identifiable, Hashable {
    let path: String
    let name: String
    var id: String { path }
}

private enum CrumbItem: Identifiable, Hashable {
    case segment(Crumb)
    case ellipsis(target: String)

    var id: String { target }

    var target: String {
        switch self {
        case .segment(let crumb): crumb.path
        case .ellipsis(let target): target
        }
    }

    var name: String {
        switch self {
        case .segment(let crumb): crumb.name
        case .ellipsis: "…"
        }
    }
}

/// Shared by the terminal drawer and both sides of a transfer tab.
@MainActor
struct FileBrowserPanel: View {
    @Bindable var model: FileBrowserModel
    var transferQueue: TransferQueueModel? = nil
    let colors: ChromeColors
    var availableHeight: CGFloat = 0
    let title: String
    var showsHeader = true
    var externalInlineTools: Bool? = nil
    var externalFocusRequest = 0
    var transferSession: (String) -> NativeSshSession? = { _ in nil }
    var filePanel: FilePanelActions? = nil
    var onOpenLog: ((String, NativeSshSession) -> Void)? = nil
    var onOpenRemoteFile: ((RemoteEntry, SftpSession, RemoteFileViewMode) -> Void)? = nil

    @AppStorage("fileBrowser.columns.size") private var showsSize = true
    @AppStorage("fileBrowser.columns.modified") private var showsModified = true
    @AppStorage("fileBrowser.columns.permissions") private var showsPermissions = false
    @AppStorage("fileBrowser.columns.owner") private var showsOwner = false

    @State private var columnWidths: [FileColumn: CGFloat] = [:]
    @State private var scrollerInset: CGFloat = 0
    @State private var pathFieldFocused = false
    @State private var deleteTargets: [RemoteEntry] = []
    @FocusState private var editing: Bool
    @FocusState private var listFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if showsHeader {
                header
            }
            if let error = model.error, !error.isEmpty { errorRow(error) }
            if model.isAttached {
                if !inlineTools {
                    toolbar.padding(.horizontal, 8).frame(height: 32)
                }
                if model.searchVisible { searchRow }
                content
                statusBar
                if model.capabilities.transfer, let transferQueue {
                    TransferQueueView(model: transferQueue, colors: colors, availableHeight: availableHeight,
                                      retry: { await transferQueue.retry($0.id, on: transferSession($0.connectionId)) })
                }
            } else {
                unavailable
            }
        }
        .task(id: model.capabilities.transfer) {
            if model.capabilities.transfer { await transferQueue?.poll() }
        }
        .onChange(of: model.transferSubmissionError) { _, error in
            if let error { transferQueue?.report(error) }
        }
        .onChange(of: transferQueue?.completedUploads ?? []) { previous, uploads in
            let knownIDs = Set(previous.map(\.id))
            let completed = uploads.filter { !knownIDs.contains($0.id) }
            if !completed.isEmpty { Task { await model.refreshAfterUploads(completed) } }
        }
        .onChange(of: filePanel?.handle.focusRequest) { _, _ in listFocused = true }
        .onChange(of: externalFocusRequest) { _, _ in listFocused = true }
        .onChange(of: listFocused) { _, focused in
            if focused { filePanel?.onFocus() }
        }
        .onChange(of: editing) { _, focused in
            if focused { filePanel?.onFocus() }
        }
        .onKeyPress { handle($0) }
        .alert(deleteTitle, isPresented: deleteBinding, presenting: deleteTargets) { targets in
            Button("Cancel", role: .cancel) { deleteTargets = [] }
            Button(model.movesToTrash ? "Move to Trash" : "Delete", role: .destructive) {
                deleteTargets = []
                Task { await model.delete(targets) }
            }
        } message: { targets in
            Text(deleteMessage(targets))
        }
        .sheet(item: Binding(get: { filePanel == nil ? model.directoryOperation : nil },
                             set: { if filePanel == nil { model.directoryOperation = $0 } })) { operation in
            DirectoryOperationSheet(operation: operation) { model.directoryOperation = nil }
        }
    }

    // MARK: - Chrome

    private var inlineTools: Bool { externalInlineTools ?? filePanel?.inlineTools ?? false }

    private var header: some View {
        let active = filePanel?.active == true
        return HStack(spacing: 12) {
            PanelTitle(title: title, active: active, colors: colors)
                .frame(maxWidth: inlineTools ? 130 : nil, alignment: .leading)
                .fixedSize(horizontal: inlineTools, vertical: false)
                .help(title)
                .accessibilityAddTraits(active ? .isSelected : [])
            if inlineTools && model.isAttached {
                toolbar
            } else {
                Spacer()
            }
            if model.isLoading { ProgressView().controlSize(.small) }
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .frame(height: inlineTools ? BottomPanelBarLayout.height : 34)
    }

    private var toolbar: some View {
        FileBrowserToolbar(
            model: model,
            colors: colors,
            inlineTools: inlineTools,
            filePanel: filePanel,
            onPathFocusChange: { focused in
                pathFieldFocused = focused
                if focused { filePanel?.onFocus() }
            },
            onRestoreListFocus: { listFocused = true }
        )
    }

    private var searchRow: some View {
        HStack(spacing: 6) {
            ChromeIcon.search.view(size: 13).foregroundStyle(colors.muted)
            TextField("Filter this folder…", text: $model.searchTerm)
                .textFieldStyle(.plain)
                .font(Typography.Token.dense.font)
                .focused($editing)
                .accessibilityLabel("Filter files in this folder")
                .help("Matches names in this folder only, not subfolders or file contents.")
                .onExitCommand {
                    if model.searchTerm.isEmpty { model.searchVisible = false } else { model.searchTerm = "" }
                }
            if !model.searchTerm.isEmpty {
                Button { model.searchTerm = "" } label: { ChromeIcon.close.view(size: 11) }
                    .buttonStyle(.plain)
                    .foregroundStyle(colors.muted)
                    .accessibilityLabel("Clear filter")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .overlay(alignment: .bottom) { hairline }
    }

    private func errorRow(_ text: String) -> some View {
        HStack(spacing: 6) {
            ChromeIcon.alert.view(size: 13).foregroundStyle(SwiftUI.Color(nsColor: colors.destructive))
            Text(text).font(Typography.Token.secondary.font).lineLimit(3)
            Spacer()
            Button { model.dismissError() } label: { ChromeIcon.close.view(size: 11) }
                .buttonStyle(.plain)
                .foregroundStyle(colors.muted)
                .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(SwiftUI.Color(nsColor: colors.destructive).opacity(0.10))
    }

    private var unavailable: some View {
        VStack(spacing: 8) {
            ChromeIcon.folderClosed.view(size: 28).foregroundStyle(colors.muted)
            Text("Connect to SSH to browse remote files")
                .font(Typography.Token.body.font)
                .foregroundStyle(colors.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Text(model.visibleEntries.count == 1 ? "1 item" : "\(model.visibleEntries.count) items")
            if let message = model.message, !message.isEmpty {
                Text(message).lineLimit(1)
            }
            Spacer()
            if !model.selection.isEmpty {
                Text("\(model.selection.count) selected")
            }
        }
        .font(Typography.Token.secondary.font)
        .foregroundStyle(colors.muted)
        .padding(.horizontal, 16)
        .frame(height: 24)
    }

    private var hairline: some View { Rectangle().fill(colors.hairline).frame(height: 1) }

    /// Finder dims everything but the name so the name column carries the row.
    private var secondaryCell: SwiftUI.Color { colors.muted }
    private var placeholderCell: SwiftUI.Color { colors.muted.opacity(0.55) }

    // MARK: - Content

    private var content: some View {
        HSplitView {
            if model.treeVisible {
                tree.frame(minWidth: 140, idealWidth: 220, maxWidth: 420)
            }
            list.frame(minWidth: 240)
        }
        .frame(maxHeight: .infinity)
    }

    private var tree: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.tree.rows) { row in
                    HStack(spacing: 4) {
                        Button {
                            Task { await model.tree.toggle(row.path) }
                        } label: {
                            ChromeIcon.chevronRight.view(size: 11)
                                .rotationEffect(.degrees(model.tree.expanded.contains(row.path) ? 90 : 0))
                                .foregroundStyle(colors.muted)
                        }
                        .buttonStyle(.plain)
                        .frame(width: 14, height: 14)
                        ChromeIcon.folderClosed.view(size: 13).foregroundStyle(colors.muted)
                        Text(row.name).font(Typography.Token.dense.font).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 6 + CGFloat(row.depth) * 14)
                    .padding(.trailing, 6)
                    .frame(height: 24)
                    .background(row.path == model.currentPath ? colors.selectedRow : SwiftUI.Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture { Task { await model.navigate(to: row.path) } }
                }
            }
            .padding(.vertical, 4)
        }
        .overlay(alignment: .trailing) { Rectangle().fill(colors.hairline).frame(width: 1) }
    }

    private typealias FileColumn = FileBrowserModel.SortField

    private var metadataColumns: [FileColumn] {
        var columns: [FileColumn] = []
        if showsSize { columns.append(.size) }
        if showsModified { columns.append(.modified) }
        if model.capabilities.permissions && showsPermissions { columns.append(.permissions) }
        if model.capabilities.owner && showsOwner { columns.append(.owner) }
        return columns
    }

    private var list: some View {
        let columns = metadataColumns
        let minimumWidth = columns.reduce(FileColumn.name.defaultWidth) { $0 + columnWidth($1) + 18 }
        let entries = model.visibleEntries
        return GeometryReader { geometry in
            let listWidth = max(geometry.size.width, minimumWidth)
            // Keep the column labels pinned vertically and scroll them with the rows horizontally.
            ScrollView(.horizontal) {
                VStack(spacing: 0) {
                    columnHeader(columns)
                    List(entries, selection: $model.selection) { entry in
                        fileRow(entry, columns: columns)
                            // The native list can add or remove its scrollbar as the directory changes.
                            .onGeometryChange(for: CGFloat.self) { row in
                                max(0, listWidth - row.size.width - 32)
                            } action: { inset in
                                if scrollerInset != inset { scrollerInset = inset }
                            }
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                    }
                    .listStyle(.inset)
                    .tint(colors.graphiteDark ? Color(nsColor: colors.primary) : nil)
                    .font(Typography.Token.body.font)
                    .scrollContentBackground(.hidden)
                    .contextMenu(forSelectionType: String.self) { ids in rowMenu(ids) } primaryAction: { ids in
                        open(ids)
                    }
                    .focused($listFocused)
                    .overlay { emptyState }
                }
                .frame(width: listWidth, height: geometry.size.height)
            }
        }
        .dropDestination(for: DroppedFile.self) { files, _ in
            guard !files.isEmpty else { return false }
            let urls = files.map(\.url)
            if let filePanel {
                guard let onUpload = filePanel.onUpload else { return false }
                Task { await onUpload(urls, .finder) }
            } else {
                Task { await model.requestUpload(urls, source: .finder) }
            }
            return true
        }
    }

    private func columnWidth(_ field: FileColumn) -> CGFloat {
        columnWidths[field] ?? field.defaultWidth
    }

    private func columnHeader(_ columns: [FileColumn]) -> some View {
        HStack(spacing: 18) {
            sortButton(.name)
            ForEach(columns, id: \.self) { field in
                let width = columnWidth(field)
                sortButton(field)
                    .frame(width: width)
                    .overlay(alignment: .leading) {
                        FileColumnDivider(field: field, width: width, colors: colors) {
                            columnWidths[field] = $0
                        }
                        .offset(x: -14)
                    }
            }
        }
        // Match the inset list's content rect, including macOS's always-visible scrollbar.
        .padding(.horizontal, 16)
        .padding(.trailing, scrollerInset)
        .frame(height: 28)
        .overlay(alignment: .bottom) { hairline.padding(.horizontal, 8) }
    }

    private func fileRow(_ entry: RemoteEntry, columns: [FileColumn]) -> some View {
        HStack(spacing: 18) {
            nameCell(entry)
                .frame(maxWidth: .infinity, alignment: .leading)
            ForEach(columns, id: \.self) { field in
                metadata(field, entry)
                    .frame(width: columnWidth(field), alignment: .trailing)
            }
        }
        .lineLimit(1)
        .frame(height: 27)
        .contentShape(Rectangle())
        .modifier(FileRowHover(colors: colors, selected: model.selection.contains(entry.id)))
    }

    private func sortButton(_ field: FileColumn) -> some View {
        let sorted = model.sortField == field
        return Button { model.sort(by: field) } label: {
            HStack(spacing: 5) {
                Text(field.rawValue.capitalized)
                if sorted {
                    ChromeIcon.down.view(size: 9)
                        .rotationEffect(.degrees(model.sortDirection == .ascending ? 180 : 0))
                }
            }
            .font(Typography.Token.secondaryMedium.font)
            .foregroundStyle(sorted ? colors.foreground : colors.muted)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: field == .name ? .leading : .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(sorted ? (model.sortDirection == .ascending ? "Ascending" : "Descending") : "")
    }

    @ViewBuilder
    private func metadata(_ field: FileColumn, _ entry: RemoteEntry) -> some View {
        Group {
            switch field {
            case .name: EmptyView()
            case .size:
                Text(entry.isDirectory ? "" : FileBrowserFormat.size(entry.size))
                    .monospacedDigit().foregroundStyle(secondaryCell)
            case .modified:
                Text(FileBrowserFormat.modified(entry.modifiedUnix, time: .shortened))
                    .monospacedDigit()
                    .foregroundStyle(entry.modifiedUnix == nil ? placeholderCell : secondaryCell)
                    .help(FileBrowserFormat.modified(entry.modifiedUnix))
            case .permissions:
                Text(entry.permissions ?? "-").monospaced()
                    .foregroundStyle(entry.permissions == nil ? placeholderCell : secondaryCell)
            case .owner:
                Text(entry.owner ?? "-").foregroundStyle(entry.owner == nil ? placeholderCell : secondaryCell)
            }
        }
        .font(Typography.Token.dense.font)
    }

    @ViewBuilder
    private var emptyState: some View {
        if !model.searchTerm.isEmpty, model.visibleEntries.isEmpty, !model.isLoading {
            VStack(spacing: 6) {
                ChromeIcon.search.view(size: 22).foregroundStyle(colors.muted)
                Text("No matching files").font(Typography.Token.body.font)
                Text("Matches names in this folder only, not subfolders or file contents.")
                    .font(Typography.Token.secondary.font)
                    .foregroundStyle(colors.muted)
                Button("Clear filter") { model.searchTerm = "" }
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private func nameCell(_ entry: RemoteEntry) -> some View {
        if model.renaming == entry.path {
            TextField("", text: $model.renameDraft)
                .textFieldStyle(.plain)
                .focused($editing)
                .onSubmit { commitRename(entry) }
                .onExitCommand { model.renaming = nil }
                .onAppear { editing = true }
                .onChange(of: editing) { _, focused in
                    if !focused, model.renaming == entry.path { commitRename(entry) }
                }
        } else {
            fileName(entry).overlay {
                FileDragSource(browser: model, entry: entry, page: filePanel?.page) {
                    listFocused = true
                    filePanel?.onFocus()
                }
            }
        }
    }

    private func fileName(_ entry: RemoteEntry) -> some View {
        HStack(spacing: 8) {
            entryIcon(entry)
            Text(entry.name).lineLimit(1).foregroundStyle(colors.foreground)
        }
    }

    private var folderColor: SwiftUI.Color {
        let blue = SwiftUI.Color(nsColor: .systemBlue)
        guard !colors.increaseContrast else { return blue }
        return blue.mix(with: colors.foreground, by: colors.dark ? 0.42 : 0.15)
    }

    private func entryIcon(_ entry: RemoteEntry) -> some View {
        Image(systemName: symbol(for: entry))
            .font(Typography.Token.subhead.font)
            .foregroundStyle(entry.isDirectory ? folderColor : colors.muted)
            .frame(width: 16, height: 16)
            .overlay(alignment: .bottomTrailing) {
                if entry.isSymlink {
                    Image(systemName: "arrow.up.right")
                        .font(Typography.Token.glyphSmall.font)
                        .foregroundStyle(colors.foreground)
                        .offset(x: 2, y: 1)
                }
            }
            .accessibilityHidden(true)
    }

    private func symbol(for entry: RemoteEntry) -> String {
        if entry.isDirectory { return "folder.fill" }
        switch entry.name.lowercased().split(separator: ".").last.map(String.init) ?? "" {
        case "png", "jpg", "jpeg", "gif", "heic", "tiff", "bmp", "webp", "svg", "ico":
            return "photo"
        case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "dmg", "pkg":
            return "archivebox"
        case "mov", "mp4", "mkv", "avi", "wmv", "m4v":
            return "film"
        case "mp3", "wav", "aiff", "m4a", "flac", "ogg":
            return "music.note"
        case "swift", "m", "mm", "c", "h", "cpp", "ts", "js", "jsx", "tsx", "py", "rb", "go", "rs",
             "java", "kt", "sh", "zsh", "pl", "lua", "php", "sql":
            return "curlybraces"
        case "json", "yaml", "yml", "toml", "xml", "csv", "tsv", "plist":
            return "tablecells"
        case "pdf":
            return "doc.richtext"
        case "app":
            return "app.badge"
        case "txt", "md", "markdown", "rst", "log", "conf", "ini", "cfg":
            return "doc.text"
        default:
            return "doc"
        }
    }

    // MARK: - Actions

    @ViewBuilder
    private func rowMenu(_ ids: Set<String>) -> some View {
        let entries = model.visibleEntries.filter { ids.contains($0.path) }
        if entries.count == 1, let entry = entries.first {
            if entry.isDirectory {
                Button("Open Folder") { Task { await model.navigate(to: entry.path) } }
            } else if let sftp = model.adapter as? SftpSession {
                if let onOpenRemoteFile {
                    Button("Open") { onOpenRemoteFile(entry, sftp, .preview) }
                    Button("Edit") { onOpenRemoteFile(entry, sftp, .edit) }
                }
                if let onOpenLog { Button("Open in Log Monitor") { onOpenLog(entry.path, sftp.ssh) } }
            }
            Divider()
        }
        if model.capabilities.copy {
            Button("Copy") { model.copySelection() }
            Button("Cut") { model.cutSelection() }
            if let clipboard = model.clipboard {
                Button("Paste \(clipboard.count) item(s)") { Task { await model.paste() } }
            }
            Divider()
        }
        if entries.count == 1, let entry = entries.first {
            Button("Rename") { model.beginRename(entry) }
            if model.capabilities.copy {
                Button("Duplicate") { Task { await model.duplicate(entry) } }
            }
            Divider()
        }
        if let filePanel, let transfer = filePanel.onTransfer, !entries.isEmpty {
            Button(filePanel.transferLabel) { Task { await transfer(entries) } }
            Divider()
        } else if filePanel == nil && model.capabilities.transfer && !entries.isEmpty {
            Button(entries.count > 1 ? "Download \(entries.count) Selected" : "Download") {
                chooseDownloadDestination(entries)
            }
            Divider()
        }
        if entries.count == 1, let entry = entries.first {
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                if NSPasteboard.general.setString(entry.path, forType: .string) {
                    ToastCenter.shared.success("Path copied to clipboard")
                } else {
                    ToastCenter.shared.error("Failed to copy path to clipboard")
                }
            }
            Button("File Info") { model.describe(entry) }
            Divider()
        }
        Button(model.movesToTrash ? "Move to Trash" : "Delete", role: .destructive) { deleteTargets = entries }
    }

    private func open(_ ids: Set<String>) {
        guard let path = ids.first,
              let entry = model.visibleEntries.first(where: { $0.path == path }) else { return }
        if entry.isDirectory {
            Task { await model.navigate(to: entry.path) }
        } else if let onOpenRemoteFile, let sftp = model.adapter as? SftpSession {
            onOpenRemoteFile(entry, sftp, .preview)
        } else if filePanel?.openLocalFiles == true {
            _ = NSWorkspace.shared.open(URL(fileURLWithPath: entry.path))
        }
    }

    private func commitRename(_ entry: RemoteEntry) {
        let name = model.renameDraft
        Task { await model.rename(entry, to: name) }
    }

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        // The rename and path fields own every key while one of them has focus.
        guard model.renaming == nil, !editing, !pathFieldFocused else { return .ignored }
        if press.modifiers.contains(.command) {
            switch press.characters.lowercased() {
            case "a": model.selectAll(); return .handled
            case "c": model.copySelection(); return .handled
            case "x": model.cutSelection(); return .handled
            case "v": Task { await model.paste() }; return .handled
            case "r": Task { await model.refresh() }; return .handled
            default: return .ignored
            }
        }
        switch press.key {
        case .tab where listFocused && press.modifiers.intersection([.command, .control, .option]).isEmpty:
            guard let switchPanel = filePanel?.switchPanel else { return .ignored }
            switchPanel()
            return .handled
        case .delete:
            let targets = model.selectedEntries
            guard !targets.isEmpty else { return .ignored }
            deleteTargets = targets
            return .handled
        case .escape:
            model.clearSelection()
            return .handled
        default:
            return .ignored
        }
    }

    private func chooseDownloadDestination(_ entries: [RemoteEntry]) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Download"
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        Task { await model.requestDownload(entries, into: directory) }
    }

    // MARK: - Delete dialog

    private var deleteBinding: Binding<Bool> {
        Binding(get: { !deleteTargets.isEmpty }, set: { if !$0 { deleteTargets = [] } })
    }

    private var deleteTitle: String {
        if model.movesToTrash {
            if deleteTargets.count > 1 { return "Move \(deleteTargets.count) Items to Trash?" }
            return deleteTargets.first?.isDirectory == true ? "Move Folder to Trash?" : "Move File to Trash?"
        }
        if deleteTargets.count > 1 { return "Delete \(deleteTargets.count) Items?" }
        return deleteTargets.first?.isDirectory == true ? "Delete Folder?" : "Delete File?"
    }

    private func deleteMessage(_ targets: [RemoteEntry]) -> String {
        if model.movesToTrash {
            var text = targets.count > 1
                ? "Are you sure you want to move \(targets.count) selected items to the Trash?"
                : "Are you sure you want to move \"\(targets.first?.name ?? "")\" to the Trash?"
            if targets.contains(where: \.isDirectory) {
                text += "\n\nWarning: This will move the folder and all its contents to the Trash."
            }
            return text + (targets.count > 1
                ? "\nYou can restore them from the Trash in Finder."
                : "\nYou can restore it from the Trash in Finder.")
        }
        var text = targets.count > 1
            ? "Are you sure you want to delete \(targets.count) selected items?"
            : "Are you sure you want to delete \"\(targets.first?.name ?? "")\"?"
        if targets.contains(where: \.isDirectory) {
            text += "\n\nWarning: This will delete the folder and all its contents."
        }
        return text + "\nThis action cannot be undone."
    }

}

/// Inline or wrapped navigation and file-action controls shared by the bottom
/// drawer header and dual-pane transfer headers.
@MainActor
struct FileBrowserToolbar: View {
    @Bindable var model: FileBrowserModel
    let colors: ChromeColors
    let inlineTools: Bool
    var filePanel: FilePanelActions? = nil
    var onPathFocusChange: (Bool) -> Void = { _ in }
    var onRestoreListFocus: () -> Void = {}

    @AppStorage("fileBrowser.columns.size") private var showsSize = true
    @AppStorage("fileBrowser.columns.modified") private var showsModified = true
    @AppStorage("fileBrowser.columns.permissions") private var showsPermissions = false
    @AppStorage("fileBrowser.columns.owner") private var showsOwner = false

    @State private var pathDraft = ""
    @State private var pathEditing = false
    @State private var prompt: Prompt?
    @FocusState private var pathFieldFocused: Bool

    private enum Prompt: String, Identifiable {
        case folder, file
        var id: String { rawValue }
        var title: String { self == .folder ? "New Folder" : "New File" }
    }

    var body: some View {
        GeometryReader { geometry in
            toolbarItems(compact: geometry.size.width < 320)
        }
        .frame(height: 28)
        .onAppear {
            pathDraft = model.currentPath
            pathEditing = false
        }
        .onChange(of: model.currentPath) { _, path in pathDraft = path }
        .onChange(of: model.isAttached) { _, _ in closePathEditor() }
        .onChange(of: pathFieldFocused) { _, focused in
            onPathFocusChange(focused)
            if !focused && pathEditing {
                closePathEditor()
            }
        }
        .sheet(item: $prompt) { prompt in
            NamePromptSheet(title: prompt.title, colors: colors) { name in
                self.prompt = nil
                guard let name else { return }
                Task {
                    if prompt == .folder {
                        await model.createDirectory(named: name)
                    } else {
                        await model.createFile(named: name)
                    }
                }
            }
        }
    }

    private func toolbarItems(compact: Bool) -> some View {
        HStack(spacing: 2) {
            if inlineTools {
                Rectangle().fill(colors.hairline).frame(width: 1, height: 14).padding(.horizontal, 6)
            }
            if !compact {
                iconButton("Back", .chevronRight, flipped: true, disabled: !model.canGoBack) {
                    Task { await model.goBack() }
                }
                iconButton("Forward", .chevronRight, disabled: !model.canGoForward) {
                    Task { await model.goForward() }
                }
            }
            pathBar
            if filePanel == nil && !compact {
                iconButton(model.followTerminalCwd ? "Stop following terminal directory"
                            : "Follow terminal directory", .locateFixed,
                           selected: model.followTerminalCwd) { model.followTerminalCwd.toggle() }
            }
            if !compact {
                iconButton("Refresh", .refresh, disabled: model.isLoading) {
                    Task { await model.refresh() }
                }
            }
            if filePanel?.onUpload != nil || (filePanel == nil && model.capabilities.transfer) {
                ChromeIconMenu(title: "Upload", icon: .upload, colors: colors) {
                    Button("Upload files") { chooseUpload(folders: false) }
                    Button("Upload folder") { chooseUpload(folders: true) }
                }
            }
            iconButton("Show or hide filter", .search, selected: model.searchVisible) {
                model.searchVisible.toggle()
                if !model.searchVisible { model.searchTerm = "" }
            }
            ChromeIconMenu(title: "More file actions", icon: .more, colors: colors) {
                if compact {
                    Button("Back") { Task { await model.goBack() } }.disabled(!model.canGoBack)
                    Button("Forward") { Task { await model.goForward() } }.disabled(!model.canGoForward)
                    Button("Refresh") { Task { await model.refresh() } }.disabled(model.isLoading)
                    Divider()
                }
                Button("Type a path…") { beginPathEdit() }
                Button("Parent directory") { Task { await model.goUp() } }
                    .disabled(model.isRootPath)
                Button("Home") { Task { await model.goHome() } }
                Button("New Folder") { prompt = .folder }
                if model.capabilities.createFile { Button("New File") { prompt = .file } }
                Divider()
                Toggle("Toggle directory tree", isOn: $model.treeVisible)
                if filePanel == nil { Toggle("Follow terminal directory", isOn: $model.followTerminalCwd) }
                Divider()
                Menu("Columns") {
                    Toggle("Size", isOn: $showsSize)
                    Toggle("Modified", isOn: $showsModified)
                    if model.capabilities.permissions { Toggle("Permissions", isOn: $showsPermissions) }
                    if model.capabilities.owner { Toggle("Owner", isOn: $showsOwner) }
                }
                Button("Clear Selection") { model.clearSelection() }
                    .disabled(model.selection.isEmpty)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var pathBar: some View {
        HStack(spacing: 4) {
            if pathEditing {
                pathField
            } else {
                ViewThatFits(in: .horizontal) {
                    crumbRow(crumbs.map(CrumbItem.segment))
                    crumbRow(tailItems(keeping: 3))
                    crumbRow(tailItems(keeping: 1))
                    if let last = crumbs.last {
                        crumbButton(.segment(last), isLast: true)
                    }
                }
                pathFiller.frame(minWidth: 12)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 22)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Path")
    }

    private var pathField: some View {
        TextField("", text: $pathDraft)
            .textFieldStyle(.plain)
            .font(Typography.Token.denseMono.font)
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(colors.foreground.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
            .focused($pathFieldFocused)
            .onAppear { pathFieldFocused = true }
            .onSubmit { commitPathEdit() }
            .onExitCommand { closePathEditor(restoreListFocus: true) }
            .accessibilityLabel("Path")
    }

    private var pathFiller: some View {
        Button { beginPathEdit() } label: {
            SwiftUI.Color.clear
                .frame(maxWidth: .infinity, minHeight: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Type a path")
        .help("Type a path")
    }

    private func crumbRow(_ items: [CrumbItem]) -> some View {
        HStack(spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 {
                    ChromeIcon.chevronRight.view(size: 9)
                        .foregroundStyle(colors.muted.opacity(0.6))
                }
                crumbButton(item, isLast: index == items.count - 1)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func crumbButton(_ item: CrumbItem, isLast: Bool) -> some View {
        Button { Task { await model.navigate(to: item.target) } } label: {
            Group {
                if item.target == "/" && item.name == "/" {
                    Image(systemName: "internaldrive")
                } else {
                    Text(item.name)
                }
            }
            .font(isLast ? Typography.Token.denseMedium.font : Typography.Token.dense.font)
            .foregroundStyle(isLast ? colors.foreground : colors.muted)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.name)
        .accessibilityHint("Go to \(item.target)")
        .help(item.target)
    }

    private var crumbs: [Crumb] {
        let path = model.currentPath
        guard path.hasPrefix("/") else { return [Crumb(path: path, name: path)] }
        var result = [Crumb(path: "/", name: "/")]
        var current = ""
        for component in path.split(separator: "/") {
            current += "/\(component)"
            result.append(Crumb(path: current, name: String(component)))
        }
        return result
    }

    /// Every collapsed ancestor stays one click away: `…` goes to the parent of
    /// the first kept crumb, and from there the user can walk up again.
    private func tailItems(keeping count: Int) -> [CrumbItem] {
        let all = crumbs
        guard all.count > count + 1 else { return all.map(CrumbItem.segment) }
        let tail = Array(all.suffix(count))
        return [.ellipsis(target: RemotePath.parent(of: tail[0].path))] + tail.map(CrumbItem.segment)
    }

    private func beginPathEdit() {
        guard model.renaming == nil else { return }
        pathDraft = model.currentPath
        pathEditing = true
    }

    private func commitPathEdit() {
        let target = pathDraft
        closePathEditor(restoreListFocus: true)
        Task { await model.navigate(to: target) }
    }

    private func closePathEditor(restoreListFocus: Bool = false) {
        pathDraft = model.currentPath
        pathEditing = false
        pathFieldFocused = false
        if restoreListFocus { Task { @MainActor in onRestoreListFocus() } }
    }

    private func chooseUpload(folders: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !folders
        panel.canChooseDirectories = folders
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        if let onUpload = filePanel?.onUpload {
            Task { await onUpload(urls, folders ? .directory : .browser) }
        } else {
            Task { await model.requestUpload(urls, source: folders ? .directory : .browser) }
        }
    }

    private func iconButton(_ title: String, _ icon: ChromeIcon, selected: Bool = false,
                            flipped: Bool = false, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            icon.view(size: icon == .chevronRight ? 12 : 14)
                .rotationEffect(.degrees(flipped ? 180 : 0))
        }
        .buttonStyle(ChromeButtonStyle(colors: colors, box: 28, selected: selected,
                                       fillsSelection: colors.increaseContrast))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
        .accessibilityLabel(title)
        .help(title)
    }
}

private extension FileBrowserModel.SortField {
    var defaultWidth: CGFloat {
        switch self {
        case .name: 140
        case .size: 76
        case .modified: 146
        case .permissions: 100
        case .owner: 110
        }
    }
}

private struct FileColumnDivider: View {
    let field: FileBrowserModel.SortField
    let width: CGFloat
    let colors: ChromeColors
    let resize: (CGFloat) -> Void
    @State private var initialWidth: CGFloat?
    @State private var hovering = false

    var body: some View {
        HorizontalResizeHandle(identifier: "skd-column-" + field.rawValue) { delta in
            if initialWidth == nil { initialWidth = width }
            let minimum: CGFloat = field == .modified ? 108 : field == .size ? 64 : 80
            resize(max(minimum, (initialWidth ?? width) - delta))
        } onEnd: { _ in
            initialWidth = nil
        }
        .frame(width: 10, height: 26)
        .overlay {
            if hovering || initialWidth != nil {
                Rectangle().fill(colors.muted).frame(width: 1, height: 14).allowsHitTesting(false)
            }
        }
        .onHover { hovering = $0 }
    }
}

private struct FileRowHover: ViewModifier {
    let colors: ChromeColors
    let selected: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background {
                if hovering && !selected {
                    RoundedRectangle(cornerRadius: 5).fill(colors.hoveredRow).padding(.horizontal, -8)
                }
            }
            .onHover { hovering = $0 }
    }
}

private struct DroppedFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .fileURL) { data in
            guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            return DroppedFile(url: url)
        }
    }
}

/// `window.prompt` in the web version, as a sheet.
@MainActor
private struct NamePromptSheet: View {
    let title: String
    let colors: ChromeColors
    let onSubmit: (String?) -> Void
    @State private var name = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(Typography.Token.bodyMedium.font)
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { onSubmit(name) }
            HStack {
                Spacer()
                Button("Cancel") { onSubmit(nil) }.keyboardShortcut(.cancelAction)
                Button("Create") { onSubmit(name) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 320)
        .onAppear { focused = true }
    }
}
