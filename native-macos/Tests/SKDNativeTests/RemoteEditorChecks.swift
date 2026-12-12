import AppKit
import Foundation
import SKDCodeEditor
import SKDNative

@MainActor
func remoteEditorAgainstFixture() async throws {
    let executable = try unwrap(ProcessInfo.processInfo.environment["SKD_FIXTURE"], "Missing SSH fixture")
    let directory = FileManager.default.temporaryDirectory.appending(path: "editor-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let file = directory.appending(path: "sample's settings.txt")
    let bom = Data([0xef, 0xbb, 0xbf])
    try (bom + Data("first = 你好\r\nsecond = off\r\n".utf8)).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
    let link = directory.appending(path: "settings-link.txt")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    let binary = directory.appending(path: "opaque.unknown")
    let payload = Data([0x47, 0, 0xfe, 0xff])
    try payload.write(to: binary)
    let png = directory.appending(path: "photo.png")
    try unwrap(Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgcGgAAAEEAMGam+LMAAAAAElFTkSuQmCC"),
               "Invalid embedded image fixture").write(to: png)

    let fixture = try Fixture(executable: executable, sftpOnly: true)
    defer { fixture.stop() }
    let session = try NativeSshSession(knownHostsDirectory: directory.path)
    let options = NativeSshOptions(timeoutSeconds: 15, keepAliveSeconds: 60,
                                   authMethod: .password(password: fixture.request.password), hostKeyVerification: false)
    let result = try await session.connectFilesWithObserver(request: fixture.request, options: options, observer: nil,
                                                           keyboardInteractive: nil)
    try expect(result == .connected, "Could not connect the SFTP-only editor fixture")
    let browser = try await SftpSession(connectionId: UUID().uuidString, ssh: session)
    var currentSession: NativeSshSession? = session
    func model(_ file: URL, mode: RemoteFileViewMode) async throws -> RemoteFileEditorModel {
        let entry = try await browser.stat(file.path)
        return RemoteFileEditorModel(entry: entry, mode: mode, connectionID: browser.connectionId,
                                     connectionName: "Editor fixture", session: { currentSession })
    }

    let readOnly = try await model(file, mode: .preview)
    await readOnly.load()
    try expect(readOnly.error == nil && readOnly.text == "first = 你好\r\nsecond = off\r\n",
               "Read-only preview did not load the original UTF-8 text")
    readOnly.text = "this must not be written"
    await readOnly.save()
    try expect(try Data(contentsOf: file).starts(with: bom) && !readOnly.canSave,
               "Pressing Save in read-only mode must not write")

    let editor = try await model(link, mode: .edit)
    await editor.load()
    let replacement = "first = é\r\nsecond = on\r\n"
    editor.text = replacement
    try expect(editor.isDirty && editor.canSave, "Changing an editable draft should enable Save")
    await editor.save()
    try expect(editor.error == nil && !editor.isDirty && editor.message == "Saved", editor.error ?? "Save did not clear dirty state")
    try expect(try Data(contentsOf: file) == bom + Data(replacement.utf8),
               "Save must preserve the UTF-8 BOM, CRLF line endings and Unicode")
    try expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == file.path,
               "Saving through a symlink must keep the link intact")
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    try expect(attributes[.posixPermissions] as? Int == 0o640, "Atomic save must preserve the original file permissions")

    editor.text = "my unsaved draft"
    try Data("someone else's edit".utf8).write(to: file)
    await editor.save()
    try expect(editor.isDirty && editor.error?.contains("changed") == true,
               "A conflicting save must retain the draft and explain the conflict")
    try expect(try String(contentsOf: file, encoding: .utf8) == "someone else's edit",
               "A conflicting save must not overwrite the new remote contents")
    await editor.load()
    try expect(editor.text == "my unsaved draft", "Automatic reload must preserve an unsaved draft")
    await editor.load(discardChanges: true)
    try expect(editor.text == "someone else's edit" && !editor.isDirty, "Explicit reload did not replace the draft")
    editor.text = ""
    await editor.save()
    try expect(editor.error == nil && !editor.isDirty && (try Data(contentsOf: file)).isEmpty,
               "Saving an empty file must replace, not append to, the remote contents")
    try expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).allSatisfy { !$0.hasPrefix(".skd-edit-") },
               "The editor left temporary files in the remote directory")

    editor.text = "offline draft"
    currentSession = nil
    await editor.save()
    try expect(editor.isDirty && editor.text == "offline draft" && !editor.canSave,
               "Connection loss must preserve the unsaved draft")
    currentSession = session

    let image = try await model(png, mode: .preview)
    await image.load()
    try expect(image.kind == .image && image.error == nil, image.error ?? "Image preview failed")
    let opaque = try await model(binary, mode: .edit)
    await opaque.load()
    try expect(opaque.kind == .binary && !opaque.canSave, "Non-text bytes must not be offered as editable text")
    let downloaded = try unwrap(await opaque.downloadForLocalOpening(), opaque.error ?? "Editor download failed")
    defer { try? FileManager.default.removeItem(at: downloaded.deletingLastPathComponent()) }
    try expect(try Data(contentsOf: downloaded) == payload &&
               downloaded.lastPathComponent == binary.lastPathComponent,
               "Queued external opening must use an isolated local copy with the original filename")

    let settings = AppSettings(directory: directory)
    settings.editorOptions.fontSize = 19
    settings.editorOptions.tabSize = 4
    settings.editorOptions.theme = .light
    settings.editorOptions.wordWrap = false
    settings.save()
    try expect(AppSettings(directory: directory).editorOptions == settings.editorOptions,
               "Remote editor preferences did not round-trip")

    let tm = RemoteTextMateSession(filename: "deploy.sh")
    tm.setText("# deploy 😀\necho \"ok\"\n")
    try expect(tm.syntaxName.contains("Shell"), "Unexpected TextMate syntax: \(tm.syntaxName)")
    let initialTokens = tm.queryHighlights(location: 0, length: 64)
    try expect(initialTokens.contains(where: { $0.kind == .comment })
               && initialTokens.contains(where: { $0.kind == .string }),
               "TextMate highlighter did not produce comment and string tokens")
    _ = tm.applyEdit(location: 0, oldLength: 0, newText: "# ")
    let editedTokens = tm.queryHighlights(location: 0, length: 64)
    try expect(editedTokens.contains(where: { $0.kind == .string }),
               "Incremental TextMate edit dropped string token")

    let script = directory.appending(path: "deploy.sh")
    try Data("#!/usr/bin/env bash\necho \"hello\"\n".utf8).write(to: script)
    let scriptModel = try await model(script, mode: .preview)
    await scriptModel.load()
    let editorWindow = RemoteEditorWindow(model: scriptModel, settings: settings)
    editorWindow.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(150))
    editorWindow.close()

    for document in [readOnly, editor, image, opaque, scriptModel] { document.close() }
    await browser.close()
    await session.close()
}
