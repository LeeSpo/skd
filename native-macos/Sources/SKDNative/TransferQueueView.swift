import AppKit
import SwiftUI

@MainActor
protocol TransferQueueDisplaying: AnyObject, Observable {
    var items: [NativeTransferItem] { get }
    var error: String? { get }
    var expanded: Bool { get set }
    var retrying: Set<String> { get }
    var supportsLiveTransfers: Bool { get }
    func clearCompleted()
    func cancel(_ id: String)
    func report(_ message: String?)
}

extension TransferQueueModel: TransferQueueDisplaying {
    var supportsLiveTransfers: Bool { true }
}

@MainActor
struct TransferQueueView<Model: TransferQueueDisplaying>: View {
    @Bindable var model: Model
    let colors: ChromeColors
    let availableHeight: CGFloat
    let retry: (NativeTransferItem) async -> Void

    var body: some View {
        Group {
            if model.expanded || !model.items.isEmpty || model.error != nil {
                VStack(spacing: 0) {
                    header
                    if let error = model.error { errorRow(error) }
                    if model.expanded {
                        ScrollView {
                            if model.items.isEmpty {
                                Text("No transfers")
                                    .foregroundStyle(colors.muted)
                                    .frame(maxWidth: .infinity, minHeight: 38)
                            } else {
                                LazyVStack(spacing: 0) {
                                    ForEach(model.items, id: \.id) { item in row(item) }
                                }
                            }
                        }
                    }
                }
                .font(Typography.Token.secondary.font)
                .frame(height: model.expanded ? max(28, availableHeight * 0.4) : nil)
                .background(Color(nsColor: colors.background))
                .overlay(alignment: .top) { Rectangle().fill(colors.hairline).frame(height: 1) }
            }
        }
    }

    private var header: some View {
        let active = model.items.count(where: {
            $0.status == .queued || $0.status == .transferring || $0.status == .cancelling
        })
        let done = model.items.count(where: { $0.status == .completed })
        let failed = model.items.count(where: { $0.status == .failed })
        return HStack(spacing: 8) {
            Button { model.expanded.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: model.expanded ? "chevron.down" : "chevron.up")
                    Text("Transfers").font(Typography.Token.secondaryMedium.font)
                    if active > 0 { Text("Active \(active)").foregroundStyle(colors.muted) }
                    if done > 0 { Text("Done \(done)").foregroundStyle(Color(nsColor: .systemGreen)) }
                    if failed > 0 { Text("Failed \(failed)").foregroundStyle(Color(nsColor: colors.destructive)) }
                    Spacer(minLength: 0)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(model.expanded ? "Collapse transfer list" : "Expand transfer list")
            if !model.items.isEmpty {
                Button { model.clearCompleted() } label: { Label("Clear", systemImage: "trash") }
                    .buttonStyle(.borderless)
                    .help("Clear finished transfers")
            }
        }
        .padding(.horizontal, 10)
    }

    private func errorRow(_ error: String) -> some View {
        HStack {
            Text(error).foregroundStyle(Color(nsColor: colors.destructive))
                .lineLimit(2)
            Spacer(minLength: 0)
            iconButton("Dismiss transfer error", icon: "xmark") { model.report(nil) }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 4)
    }

    private func row(_ item: NativeTransferItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                Image(systemName: item.direction == .upload ? "arrow.up.to.line" : "arrow.down.to.line")
                    .foregroundStyle(Color(nsColor: colors.primary))
                    .accessibilityLabel(item.direction == .upload ? "Upload" : "Download")
                statusIcon(item.status)
                Text(item.connectionName ?? item.connectionId)
                    .foregroundStyle(colors.muted)
                    .lineLimit(1)
                    .frame(maxWidth: 104, alignment: .leading)
                    .help(item.connectionName ?? item.connectionId)
                Text(source(item.source)).foregroundStyle(colors.muted)
                if item.status == .cancelling { Text("Cancelling").foregroundStyle(colors.muted) }
                Text(item.fileName).lineLimit(1).help(item.fileName)
                    .frame(maxWidth: .infinity, alignment: .leading)
                actions(item)
            }
            if item.status == .transferring && model.supportsLiveTransfers {
                progress(item)
            } else if item.status == .failed, let error = item.error {
                Text(error).foregroundStyle(Color(nsColor: colors.destructive))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(minHeight: 32)
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .overlay(alignment: .bottom) { Rectangle().fill(colors.hairline).frame(height: 1) }
    }

    @ViewBuilder
    private func actions(_ item: NativeTransferItem) -> some View {
        switch item.status {
        case .queued:
            iconButton("Cancel", icon: "xmark") { model.cancel(item.id) }
        case .transferring:
            if model.supportsLiveTransfers {
                iconButton("Cancel", icon: "xmark") { model.cancel(item.id) }
            }
        case .failed, .cancelled:
            iconButton("Retry", icon: "arrow.counterclockwise") {
                Task { await retry(item) }
            }
            .disabled(model.retrying.contains(item.id))
        case .completed:
            Text(FileBrowserFormat.size(item.totalBytes ?? item.bytesTransferred))
                .foregroundStyle(colors.muted)
                .monospacedDigit()
            if item.direction == .download {
                iconButton("Open File", icon: "arrow.up.right.square") { open(item, reveal: false) }
                iconButton("Show in Folder", icon: "folder") { open(item, reveal: true) }
            }
        case .cancelling:
            EmptyView()
        }
    }

    @ViewBuilder
    private func statusIcon(_ status: NativeTransferStatus) -> some View {
        switch status {
        case .queued: Image(systemName: "clock").foregroundStyle(colors.muted).accessibilityLabel("Queued")
        case .transferring, .cancelling:
            ProgressView().controlSize(.small).frame(width: 13, height: 13)
                .accessibilityLabel(status == .cancelling ? "Cancelling" : "Transferring")
        case .completed:
            Image(systemName: "checkmark.circle").foregroundStyle(Color(nsColor: .systemGreen))
                .accessibilityLabel("Completed")
        case .failed:
            Image(systemName: "exclamationmark.circle").foregroundStyle(Color(nsColor: colors.destructive))
                .accessibilityLabel("Failed")
        case .cancelled:
            Image(systemName: "nosign").foregroundStyle(colors.muted).accessibilityLabel("Cancelled")
        }
    }

    private func progress(_ item: NativeTransferItem) -> some View {
        let speed = item.speed > 0 ? "\(FileBrowserFormat.size(item.speed))/s" : "—"
        return HStack(spacing: 8) {
            Spacer(minLength: 0)
            if item.totalBytes != nil {
                ProgressView(value: Double(item.progress), total: 100)
                    .progressViewStyle(.linear)
                    .frame(width: 84)
                    .accessibilityLabel(item.fileName)
                Text("\(item.progress)%")
            } else {
                Text(FileBrowserFormat.size(item.bytesTransferred))
            }
            Text(speed)
                .accessibilityLabel("Speed")
                .accessibilityValue(item.speed > 0 ? speed : "Unavailable")
            if item.totalBytes != nil {
                let remaining = eta(item)
                Text(remaining).accessibilityLabel("Time remaining").accessibilityValue(remaining)
            }
        }
        .foregroundStyle(colors.muted)
        .monospacedDigit()
    }

    private func eta(_ item: NativeTransferItem) -> String {
        guard let total = item.totalBytes, total > 0, item.speed > 0 else { return "—" }
        let remaining = total - min(total, item.bytesTransferred)
        let seconds = ceil(Double(remaining) / Double(item.speed))
        if seconds < 60 { return "\(Int(seconds))s" }
        if seconds < 3600 { return "\(Int(ceil(seconds / 60)))m" }
        return String(format: "%.0fh %.0fm", floor(seconds / 3600), floor(seconds.truncatingRemainder(dividingBy: 3600) / 60))
    }

    private func source(_ source: NativeTransferSource) -> String {
        switch source {
        case .browser: "Browser"
        case .directory: "Directory"
        case .sync: "Sync"
        case .editor: "Editor"
        case .finder: "Finder"
        case .legacy: "Legacy"
        }
    }

    private func iconButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 18, height: 18) }
            .buttonStyle(.borderless)
            .accessibilityLabel(title)
            .help(title)
    }

    private func open(_ item: NativeTransferItem, reveal: Bool) {
        let url = URL(fileURLWithPath: item.destinationPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            model.report("The downloaded file is no longer at its saved location.")
            return
        }
        if reveal {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else if !NSWorkspace.shared.open(url) {
            model.report("Could not open \(item.fileName).")
            return
        }
        model.report(nil)
    }
}
