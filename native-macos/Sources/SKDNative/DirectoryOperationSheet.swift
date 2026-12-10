import SwiftUI

@MainActor
struct DirectoryOperationSheet: View {
    @Bindable var operation: DirectoryOperation
    let close: () -> Void

    @State private var confirmDeletion = false

    private var title: String {
        if operation.isSync { return "Synchronize Folders" }
        return operation.options.direction == .upload ? "Upload Folders" : "Download Folders"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title2.weight(.semibold))
            locations
            Divider()
            if operation.isBusy {
                progress
            } else if operation.phase == .review {
                review
            } else if operation.phase != .configure {
                results
            } else if operation.isSync {
                configuration
            } else {
                transferOptions
            }
            Spacer(minLength: 0)
            Divider()
            buttons
        }
        .padding(22)
        .frame(minWidth: 620, idealWidth: 700, minHeight: 380, idealHeight: 450)
        .interactiveDismissDisabled(operation.isBusy)
        .alert("Delete Items from Destination?", isPresented: $confirmDeletion) {
            Button("Cancel", role: .cancel) {}
            Button("Synchronize and Delete", role: .destructive) { operation.start() }
        } message: {
            Text("\(selectedDeletions) selected item(s) will be permanently deleted from \(operation.targetRoot).")
        }
    }

    private var locations: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
            location("Local", operation.isSync || operation.options.direction == .download
                     ? operation.localPath : uploadSources)
            location("Remote", operation.remotePath)
        }
    }

    private var uploadSources: String {
        if let only = operation.targets.first, operation.targets.count == 1 { return only.path }
        return "\(operation.targets.count) selected items"
    }

    private func location(_ label: String, _ path: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(path).font(.system(.callout, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
                .textSelection(.enabled).help(path)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Direction", selection: $operation.options.direction) {
                Text("Local to Remote").tag(NativeDirection.upload)
                Text("Remote to Local").tag(NativeDirection.download)
            }
            .pickerStyle(.segmented)
            Picker("Compare by", selection: $operation.options.criteria) {
                ForEach(DirectorySyncOptions.Criteria.allCases, id: \.self) { criterion in
                    Text(criterion.rawValue).tag(criterion)
                }
            }
            Toggle("Include subfolders", isOn: $operation.options.recursive)
            Toggle("List items that exist only on the destination for deletion", isOn: $operation.options.deleteOrphans)
            TextField("Exclude", text: $operation.options.exclude, prompt: Text(".git, *.log"))
            Text("Separate names and extension patterns with commas.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var transferOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            if operation.options.direction == .download {
                Text(operation.targets.map(\.name).joined(separator: ", "))
                    .lineLimit(3).foregroundStyle(.secondary)
            }
            Picker("When a file already exists", selection: $operation.overwrite) {
                Text("Skip").tag(false)
                Text("Overwrite").tag(true)
            }
        }
    }

    private var review: some View {
        let identical = operation.items.count(where: { $0.action == .identical })
        let conflicts = operation.items.count(where: { $0.action == .conflict })
        let rows = operation.items.filter { operation.showIdentical || $0.action != .identical }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(operation.selection.count) selected · \(identical) identical · \(conflicts) conflicts")
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle("Show identical files", isOn: $operation.showIdentical).toggleStyle(.checkbox)
            }
            if rows.isEmpty {
                Text("No changes to synchronize.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Text("Path").frame(maxWidth: .infinity, alignment: .leading)
                        Text("Local").frame(width: 100, alignment: .leading)
                        Text("Remote").frame(width: 100, alignment: .leading)
                        Text("Action").frame(width: 92, alignment: .trailing)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    Divider()
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { item in
                                reviewRow(item)
                                Divider().opacity(0.5)
                            }
                        }
                    }
                }
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                .frame(minHeight: 140)
            }
            HStack {
                Button("Select Changes") { operation.selectChanges() }
                Button("Deselect All") { operation.selection.removeAll() }
                Spacer()
            }
            .controlSize(.small)
        }
    }

    private func reviewRow(_ item: DirectoryPlanItem) -> some View {
        let uploading = operation.options.direction == .upload
        let local = uploading ? item.source : item.target
        let remote = uploading ? item.target : item.source
        let help = item.detail.map { "\(item.path) · \($0)" } ?? item.path
        return HStack(spacing: 10) {
            if DirectoryOperation.selectable(item) {
                Toggle(isOn: Binding(
                    get: { operation.selection.contains(item.path) },
                    set: { if $0 { operation.selection.insert(item.path) } else { operation.selection.remove(item.path) } }
                )) { Text(item.path) }
                    .labelsHidden()
                    .toggleStyle(.checkbox)
            } else {
                Color.clear.frame(width: 16, height: 1)
            }
            Text(item.path)
                .font(.system(.callout, design: .monospaced))
                .lineLimit(1).truncationMode(.middle).help(help)
                .frame(maxWidth: .infinity, alignment: .leading)
            metadata(local)
            metadata(remote)
            Text(actionLabel(item)).font(.caption)
                .foregroundStyle(item.action == .delete ? Color.red : .secondary)
                .frame(width: 92, alignment: .trailing)
        }
        .padding(.horizontal, 9)
        .frame(minHeight: 36)
    }

    private func metadata(_ entry: RemoteEntry?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let entry {
                let kind = entry.isSymlink ? "Symbolic Link"
                    : (entry.isDirectory ? "Folder" : FileBrowserFormat.size(entry.size))
                Text(kind)
                if let seconds = entry.modifiedUnix, !entry.isDirectory, !entry.isSymlink {
                    let date = Date(timeIntervalSince1970: Double(seconds))
                    Text(date.formatted(date: .numeric, time: .shortened))
                        .font(.caption2).help(FileBrowserFormat.modified(seconds))
                }
            } else {
                Text("—")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .frame(width: 100, alignment: .leading)
    }

    private func actionLabel(_ item: DirectoryPlanItem) -> String {
        if item.action == .copy { return operation.options.direction == .upload ? "Upload" : "Download" }
        return item.action.rawValue
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 9) {
            if operation.phase == .scanning {
                ProgressView(operation.isSync ? "Comparing folders…" : "Scanning selected items…")
            } else {
                ProgressView(value: Double(operation.processedItems), total: Double(max(operation.totalItems, 1))) {
                    Text("\(operation.processedItems) of \(operation.totalItems) items processed")
                }
                if let current = operation.currentPath {
                    Text(current).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                let item = operation.currentJob
                let active = (item?.status == .completed ? 0 : item?.bytesTransferred) ?? 0
                let done = FileBrowserFormat.size(operation.completedBytes + active)
                let total = FileBrowserFormat.size(operation.totalBytes)
                Text("\(done) / \(total)").monospacedDigit()
                if let item, item.speed > 0 {
                    Text("\(FileBrowserFormat.size(item.speed))/s").monospacedDigit()
                }
            }
            if operation.cancellationRequested {
                Text(operation.isFTP ? "Cancelling after the current FTP file finishes…" : "Cancelling…")
            }
        }
        .foregroundStyle(.secondary)
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(resultTitle).font(.headline)
            if operation.phase != .failed {
                Text("\(operation.completedFiles) files transferred · \(operation.completedFolders) folders created · \(operation.skipped) skipped · \(operation.deleted) deleted")
                    .foregroundStyle(.secondary)
            }
            if !operation.failures.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(operation.failures.enumerated()), id: \.offset) { _, failure in
                            Text(failure).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .foregroundStyle(.red)
            }
        }
    }

    private var resultTitle: String {
        switch operation.phase {
        case .cancelled: "Cancelled"
        case .failed: operation.isSync ? "Could Not Compare Folders" : "Could Not Scan Folders"
        default: operation.failures.isEmpty ? "Completed" : "Completed with Errors"
        }
    }

    private var selectedDeletions: Int {
        operation.items.count(where: { $0.action == .delete && operation.selection.contains($0.path) })
    }

    private var buttons: some View {
        HStack {
            if operation.isBusy {
                Spacer()
                Button("Cancel Operation") { operation.cancel() }.disabled(operation.cancellationRequested)
            } else {
                Button(operation.phase == .configure || operation.phase == .review ? "Cancel" : "Close", action: close)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if operation.isSync {
                    if operation.phase == .review {
                        Button("Options") { operation.editOptions() }
                        Button("Synchronize \(operation.selection.count) Items") {
                            if selectedDeletions > 0 { confirmDeletion = true }
                            else { operation.start() }
                        }
                        .disabled(operation.selection.isEmpty)
                        .keyboardShortcut(.defaultAction)
                    } else {
                        Button("Compare Folders") { operation.compare() }
                            .keyboardShortcut(.defaultAction)
                    }
                } else if operation.phase == .configure {
                    Button("Start Transfer") { operation.start() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
    }
}
