import Foundation
import ImageIO
import UniformTypeIdentifiers

package enum RemoteFileViewMode: Hashable, Sendable { case preview, edit }

@MainActor @Observable
package final class RemoteFileEditorModel {
    package enum Kind: Equatable { case text, image, binary }

    package let entry: RemoteEntry
    package let mode: RemoteFileViewMode
    let connectionName: String
    let connectionID: String
    private let session: @MainActor () -> NativeSshSession?
    private let queue: NativeTransferQueue

    package private(set) var kind: Kind
    package var text = ""
    package private(set) var isLoading = false
    package private(set) var isSaving = false
    package private(set) var isDownloading = false
    package private(set) var message: String?
    package private(set) var error: String?
    private(set) var image: CGImage?
    private(set) var loadRevision = 0
    private(set) var isClosed = false
    var findVisible = false

    private var original: NativeEditorFile?
    private var savedText = ""
    @ObservationIgnored private var channel: (session: NativeSshSession, sftp: NativeSftp)?
    @ObservationIgnored private var operationGeneration = 0
    @ObservationIgnored private var downloadID: String?

    package init(entry: RemoteEntry, mode: RemoteFileViewMode, connectionID: String,
                 connectionName: String, session: @escaping @MainActor () -> NativeSshSession?,
                 queue: NativeTransferQueue = nativeTransferQueue()) {
        self.entry = entry
        self.mode = mode
        self.connectionID = connectionID
        self.connectionName = connectionName
        self.session = session
        self.queue = queue
        kind = Self.classify(entry.name)
    }

    var sessionIdentity: ObjectIdentifier? { session().map(ObjectIdentifier.init) }
    var isConnected: Bool { sessionIdentity != nil }
    var hasText: Bool { kind == .text && original != nil }
    package var isDirty: Bool { hasText && mode == .edit && !text.utf8.elementsEqual(savedText.utf8) }
    package var canSave: Bool { isDirty && isConnected && !isSaving && !isLoading && !isClosed }

    func connectionChanged() async {
        if isLoading {
            operationGeneration += 1
            isLoading = false
        }
        await load()
    }

    package func load(discardChanges: Bool = false) async {
        guard !isClosed, !isLoading, !isSaving, !isDirty || discardChanges else { return }
        guard let transport = session() else { return }
        let requested = Self.classify(entry.name)
        guard requested != .binary else { return }
        operationGeneration += 1
        let generation = operationGeneration
        isLoading = true
        error = nil
        message = nil
        defer { if generation == operationGeneration { isLoading = false } }

        do {
            let sftp = try await fileChannel(on: transport)
            let bytes = requested == .image ? UInt64(20 * 1024 * 1024) : UInt64(2 * 1024 * 1024)
            let data = try await sftp.editorFile(path: entry.path, maxBytes: bytes)
            guard isCurrent(generation, transport) else { return }
            switch requested {
            case .image:
                let preview = await Task.detached { Self.previewImage(data.data) }.value
                guard isCurrent(generation, transport) else { return }
                guard let preview else { throw FileEditorError.invalidImage }
                image = preview
            case .text:
                let content = data.data.starts(with: Self.bom) ? data.data.dropFirst(Self.bom.count) : data.data[...]
                if let decoded = String(data: Data(content), encoding: .utf8), !decoded.utf8.contains(0) {
                    kind = .text
                    text = decoded
                    savedText = decoded
                    original = data
                    loadRevision += 1
                } else {
                    kind = .binary
                    original = nil
                    text = ""
                    savedText = ""
                }
            case .binary: break
            }
        } catch {
            if isCurrent(generation, transport) { self.error = sshMessage(error) }
        }
    }

    package func save() async {
        guard canSave, let original, let transport = session() else { return }
        let draft = text
        var data = original.data.starts(with: Self.bom) ? Self.bom : Data()
        data.append(contentsOf: draft.utf8)
        operationGeneration += 1
        let generation = operationGeneration
        isSaving = true
        error = nil
        message = nil
        defer { if operationGeneration == generation { isSaving = false } }
        do {
            let sftp = try await fileChannel(on: transport)
            guard isCurrent(generation, transport) else { return }
            try await sftp.saveEditorFile(path: entry.path, target: original.path, expected: original.data, contents: data)
            guard isCurrent(generation, transport) else { return }
            savedText = draft
            self.original = NativeEditorFile(path: original.path, data: data)
            message = "Saved"
        } catch {
            if isCurrent(generation, transport) { self.error = sshMessage(error) }
        }
    }

    package func downloadForLocalOpening() async -> URL? {
        guard !isClosed, !isDownloading, let transport = session() else { return nil }
        let id = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appending(path: "skd-editor-\(id)", directoryHint: .isDirectory)
        let url = directory.appending(path: RemotePath.name(of: entry.path))
        isDownloading = true
        downloadID = id
        error = nil
        var keepFile = false
        defer {
            downloadID = nil
            isDownloading = false
            if !keepFile { try? FileManager.default.removeItem(at: directory) }
        }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            try await queue.bind(connectionId: connectionID, session: transport)
            guard !isClosed, session() === transport else { return nil }
            let result = AsyncStream<NativeTransferOutcome>.makeStream()
            let observer = TransferJobObserver { _, outcome in
                guard let outcome else { return }
                result.continuation.yield(outcome)
                result.continuation.finish()
            }
            _ = try await queue.enqueue(inputs: [
                NativeTransferInput(id: id, connectionId: connectionID, connectionName: connectionName,
                                    fileName: entry.name, direction: .download, sourcePath: entry.path,
                                    destinationPath: url.path, totalBytes: entry.size, source: .editor, ownerId: id),
            ], events: observer)
            if isClosed { _ = queue.cancel(id: id) }
            for await outcome in result.stream {
                guard !isClosed, outcome.status != .cancelled else { return nil }
                guard outcome.status == .completed else { throw FileEditorError.download(outcome.error ?? "Download failed.") }
                keepFile = true
                return url
            }
        } catch {
            if !isClosed { self.error = sshMessage(error) }
        }
        return nil
    }

    func reportOpenFailure() { error = "Could not open the downloaded file with its default app." }

    package func close() {
        isClosed = true
        operationGeneration += 1
        channel = nil
        if let downloadID { _ = queue.cancel(id: downloadID) }
    }

    private func isCurrent(_ generation: Int, _ transport: NativeSshSession) -> Bool {
        !isClosed && generation == operationGeneration && session() === transport
    }

    private func fileChannel(on transport: NativeSshSession) async throws -> NativeSftp {
        if let channel, channel.session === transport { return channel.sftp }
        let sftp = try await transport.sftp()
        guard !isClosed, session() === transport else { throw RemoteSessionError.closed }
        channel = (transport, sftp)
        return sftp
    }

    private static let bom = Data([0xef, 0xbb, 0xbf])
    private static let images: Set<String> = ["png", "jpg", "jpeg", "gif", "bmp", "webp", "svg", "ico", "tiff", "tif", "avif"]
    private static let binaries: Set<String> = ["zip", "gz", "tar", "bz2", "xz", "7z", "rar", "zst", "lz4", "tgz",
        "exe", "dll", "so", "dylib", "o", "a", "lib", "bin", "elf", "wasm", "pdf", "doc", "docx", "xls", "xlsx",
        "ppt", "pptx", "odt", "ods", "odp", "mp3", "mp4", "avi", "mkv", "mov", "flv", "wmv", "wav", "flac",
        "ogg", "webm", "m4a", "aac", "iso", "img", "dmg", "vmdk", "qcow2", "sqlite", "db", "mdb", "ttf",
        "otf", "woff", "woff2", "eot", "class", "pyc", "pyo", "jar", "war", "ear", "apk", "ipa"]

    private static func classify(_ filename: String) -> Kind {
        let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
        let type = UTType(filenameExtension: ext)
        if images.contains(ext) || type?.conforms(to: .image) == true { return .image }
        if binaries.contains(ext) { return .binary }
        return .text
    }

    private nonisolated static func previewImage(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4_096,
        ] as CFDictionary)
    }

    private enum FileEditorError: LocalizedError {
        case invalidImage, download(String)

        var errorDescription: String? {
            switch self {
            case .invalidImage: "This image could not be previewed. Download it to open locally."
            case .download(let details): details
            }
        }
    }
}
