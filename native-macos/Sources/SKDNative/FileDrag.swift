import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
package struct FilePanelDrag {
    static let type = NSPasteboard.PasteboardType("com.spo.skd.file-panel-selection")
    let browser: FileBrowserModel
    let entries: [RemoteEntry]

    package init(browser: FileBrowserModel, entry: RemoteEntry) {
        self.browser = browser
        entries = browser.selection.count > 1 && browser.selection.contains(entry.path)
            ? browser.selectedEntries : [entry]
    }

    package func drop(on page: DualPaneModel) -> Bool {
        let local = browser === page.local.browser
        guard page.status == .connected, local || browser === page.remote.browser, !entries.isEmpty else { return false }
        page.activeSide = local ? .remote : .local
        Task { await page.transfer(from: local ? .local : .remote, entries: entries) }
        return true
    }
}

// Keep the full selection in the tab. Only expose real URLs and promises to other apps.
struct FilePanelDropTarget: NSViewRepresentable {
    let page: DualPaneModel

    func makeNSView(context: Context) -> TargetView {
        let view = TargetView()
        view.registerForDraggedTypes([.fileURL, FilePanelDrag.type] +
            NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
        return view
    }

    func updateNSView(_ view: TargetView, context: Context) { view.page = page }

    final class TargetView: NSView {
        weak var page: DualPaneModel?

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            page?.status == .connected && sender.draggingSource is FileDragSource.SourceView ? .copy : []
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            guard let page, let drag = page.fileDrag, draggingEntered(sender) == .copy else { return false }
            return drag.drop(on: page)
        }
    }
}

extension FileBrowserModel {
    package func dragWriters(for entries: [RemoteEntry], page: DualPaneModel?) -> [NSPasteboardWriting] {
        guard let adapter, !entries.isEmpty else { return [] }
        if adapter is LocalSession {
            return entries.map { entry in
                let url = URL(fileURLWithPath: entry.path, isDirectory: entry.isDirectory)
                let item = NSPasteboardItem()
                if page != nil { item.setData(Data(), forType: FilePanelDrag.type) }
                item.setString(url.absoluteString, forType: .fileURL)
                return item
            }
        }
        var writers: [NSPasteboardWriting] = []
        for file in entries {
            guard !file.isDirectory, !file.isSymlink, DirectoryPlan.validName(file.name),
                  !file.name.contains("\\"), !file.path.isEmpty else { continue }
            let promise = RemoteFilePromise(name: file.name) { [weak self, weak page] destination in
                guard let self, self.adapter === adapter else { throw RemoteSessionError.stale }
                try await self.export(file, from: adapter, to: destination, page: page)
            }
            let provider = NSFilePromiseProvider(fileType: UTType.data.identifier, delegate: promise)
            provider.userInfo = promise // NSFilePromiseProvider.delegate is weak.
            writers.append(provider)
        }
        if writers.isEmpty, page != nil {
            let item = NSPasteboardItem()
            item.setData(Data(), forType: FilePanelDrag.type)
            writers.append(item)
        }
        return writers
    }

    private func export(_ file: RemoteEntry, from adapter: any FileSystemAdapter, to url: URL,
                        page: DualPaneModel?) async throws {
        guard url.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        try DirectoryPlan.validate(file.path, on: adapter)
        let sftp = adapter as? SftpSession
        guard let id = sftp?.connectionId ?? (adapter as? FtpSession)?.connectionId else {
            throw RemoteSessionError.closed
        }
        // AppKit supplies the final URL, including any name Finder chose to avoid a collision.
        let input = NativeTransferInput(id: UUID().uuidString, connectionId: id,
                                        connectionName: sftp?.connectionName ?? page?.name,
                                        fileName: file.name, direction: .download, sourcePath: file.path,
                                        destinationPath: url.path, totalBytes: file.size, source: .finder, ownerId: nil)
        let outcome: NativeTransferOutcome
        if let sftp {
            let binding = try await binding(for: sftp)
            outcome = try await binding.run(input, isCancelled: { false }, progress: { _ in })
        } else if let page {
            outcome = try await page.ftpQueue.run(input)
        } else {
            throw RemoteSessionError.closed
        }
        if outcome.status == .cancelled { throw CancellationError() }
        guard outcome.status == .completed else {
            throw DirectoryOperationError.transfer(outcome.error ?? "Download failed.")
        }
    }
}

private final class RemoteFilePromise: NSObject, NSFilePromiseProviderDelegate, Sendable {
    let name: String
    let write: @MainActor @Sendable (URL) async throws -> Void

    init(name: String, write: @escaping @MainActor @Sendable (URL) async throws -> Void) {
        self.name = name
        self.write = write
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        name
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping @Sendable (Error?) -> Void) {
        Task { @MainActor in
            do {
                try await write(url)
                completionHandler(nil)
            } catch is CancellationError {
                completionHandler(CocoaError(.userCancelled))
            } catch {
                ToastCenter.shared.error("Download failed: \(name)", description: sshMessage(error))
                completionHandler(error)
            }
        }
    }
}

struct FileDragSource: NSViewRepresentable {
    let browser: FileBrowserModel
    let entry: RemoteEntry
    let page: DualPaneModel?
    let focus: () -> Void

    func makeNSView(context: Context) -> SourceView { SourceView() }

    func updateNSView(_ view: SourceView, context: Context) {
        view.source = self
    }

    final class SourceView: NSView, NSDraggingSource {
        var source: FileDragSource?
        private var start: NSPoint?
        private var writers: [NSPasteboardWriting] = []

        override var mouseDownCanMoveWindow: Bool { false }

        override func hitTest(_ point: NSPoint) -> NSView? {
            // Let List handle range selection, context menus and double-clicks.
            guard let event = NSApp.currentEvent, event.type == .leftMouseDown, event.clickCount == 1,
                  event.modifierFlags.intersection([.command, .shift, .control]).isEmpty else { return nil }
            return super.hitTest(point)
        }

        override func mouseDown(with event: NSEvent) {
            guard let source else { return }
            start = event.locationInWindow
            source.focus()
            if !source.browser.selection.contains(source.entry.path) { source.browser.select(source.entry) }
        }

        override func mouseUp(with event: NSEvent) {
            if start != nil, let source { source.browser.select(source.entry) }
            start = nil
        }

        override func mouseDragged(with event: NSEvent) {
            guard let source, let start else { return }
            let point = event.locationInWindow
            guard hypot(point.x - start.x, point.y - start.y) >= 5 else { return }
            self.start = nil
            let drag = FilePanelDrag(browser: source.browser, entry: source.entry)
            writers = source.browser.dragWriters(for: drag.entries, page: source.page)
            guard !writers.isEmpty else { return }
            source.page?.fileDrag = drag
            let origin = convert(start, from: nil)
            let frame = NSRect(x: origin.x - 16, y: origin.y - 16, width: 32, height: 32)
            // Avoid synchronously looking up every file's icon on slow or mounted volumes.
            let fileIcon = NSWorkspace.shared.icon(for: .data)
            let folderIcon = NSWorkspace.shared.icon(for: .folder)
            let items = writers.enumerated().map { index, writer in
                let item = NSDraggingItem(pasteboardWriter: writer)
                let folder = !(writer is NSFilePromiseProvider) && drag.entries[index].isDirectory
                item.setDraggingFrame(frame, contents: folder ? folderIcon : fileIcon)
                return item
            }
            beginDraggingSession(with: items, event: event, source: self).draggingFormation = .pile
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            .copy
        }

        func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
            source?.page?.fileDrag = nil
            writers = []
        }
    }
}
