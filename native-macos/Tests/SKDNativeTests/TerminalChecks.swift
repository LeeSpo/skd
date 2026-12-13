import AppKit
import Foundation
import Metal
import os
import QuartzCore
import SwiftTerm
import SKDNative

@MainActor
func terminalDragSelectsText() throws {
    let workspace = temporaryWorkspace()
    defer {
        workspace.closeAll()
        try? FileManager.default.removeItem(at: workspace.connections.directory)
    }
    let pane = Pane()
    let tab = WorkspaceTab(id: "terminal-selection-check", name: "Local", isLocal: true,
                           host: "localhost", username: "", status: .pending, pane: pane)
    workspace.addTab(tab)
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                 styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    window.isMovableByWindowBackground = true
    window.installContent(WorkspaceChrome(workspace: workspace))
    let content = try unwrap(window.contentView, "The workspace did not install its content")
    content.layoutSubtreeIfNeeded()

    let terminal = pane.terminal
    let viewport = try unwrap(terminal.superview, "The terminal needs a viewport")
    try expect(terminal.frame == viewport.bounds.insetBy(dx: 16, dy: 12),
               "The terminal grid must be inset on all four sides")
    let margin = viewport.convert(NSPoint(x: 8, y: viewport.bounds.midY), to: nil)
    let marginView = try unwrap(content.hitTest(content.convert(margin, from: nil)), "The terminal margin must be interactive")
    try expect(marginView === viewport && !marginView.mouseDownCanMoveWindow,
               "The inset margin must belong to the terminal viewport")
    try expect(marginView.registeredDraggedTypes.contains(.fileURL),
               "The terminal margin must accept Finder drops")
    let start = terminal.convert(NSPoint(x: 2, y: terminal.bounds.maxY - 8), to: nil)
    let hit = content.hitTest(content.convert(start, from: nil))
    try expect(hit === terminal, "The mouse press must hit the terminal text surface")
    try expect(!terminal.mouseDownCanMoveWindow, "A press on terminal text must never start a window drag")

    let sample = "terminal drag check"
    terminal.feed(text: sample)
    let end = NSPoint(x: start.x + 240, y: start.y)
    func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
        try unwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                     timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: window.windowNumber, context: nil,
                                     eventNumber: 0, clickCount: 1, pressure: 1),
                   "Could not create terminal mouse event")
    }
    terminal.mouseDown(with: try event(.leftMouseDown, at: start))
    terminal.mouseDragged(with: try event(.leftMouseDragged, at: end))
    terminal.mouseUp(with: try event(.leftMouseUp, at: end))
    try expect(terminal.getSelection()?.contains(sample) == true, "Dragging must select the terminal text")
    marginView.mouseDown(with: try event(.leftMouseDown, at: margin))
    try expect(window.firstResponder === terminal, "Clicking the margin must focus its terminal")
}

@MainActor
func terminalRendererPreferences() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = AppSettings(directory: directory)
    try expect(settings.terminalRenderer == .metal, "New terminals must prefer Metal")
    settings.terminalRenderer = .coreGraphics
    settings.save()
    let saved = AppSettings(directory: directory)
    try expect(saved.terminalRenderer == .coreGraphics, "The CPU preference must survive a restart")
    saved.resetToDefaults()
    try expect(saved.terminalRenderer == .metal, "Reset must restore Metal")
    for json in [#"{"fontSize":17}"#, #"{"terminalRenderer":"unknown","fontSize":17}"#] {
        try Data(json.utf8).write(to: directory.appending(path: "settings.json"))
        let loaded = AppSettings(directory: directory)
        try expect(loaded.terminalRenderer == .metal && loaded.fontSize == 17,
                   "Old or unknown renderer settings must preserve the other preferences")
    }
}

@MainActor
func terminalRendererSwitchesInPlace() async throws {
    let workspace = temporaryWorkspace()
    let settings = workspace.settings
    defer {
        workspace.closeAll()
        ToastCenter.shared.dismiss(id: "terminal-renderer")
        try? FileManager.default.removeItem(at: workspace.connections.directory)
    }
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                 styleMask: [.titled], backing: .buffered, defer: false)
    window.installContent(WorkspaceChrome(workspace: workspace))
    let content = try unwrap(window.contentView, "Missing terminal window")
    func waitFor(_ message: String, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            content.layoutSubtreeIfNeeded()
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw TestFailure(message: message)
    }

    let device = MTLCreateSystemDefaultDevice()
    let supportsMetal = device != nil
    print("Terminal renderer device: \(device?.name ?? "Core Graphics fallback")")
    workspace.openLocalTerminal()
    let localPage = workspace.activePage.id
    func expectTopLeftLayerAnchoring(_ view: TerminalContextMenuView, expectMetal: Bool) throws {
        try expect(view.layerContentsPlacement == .topLeft,
                   "The terminal view must anchor layer contents to the top-left")
        if expectMetal {
            let metalSurface = try unwrap(view.subviews.first { $0.layer is CAMetalLayer },
                                          "Metal rendering must attach a CAMetalLayer subview")
            try expect(metalSurface.layerContentsPlacement == .topLeft
                       && metalSurface.layer?.contentsGravity == .topLeft
                       && metalSurface.clipsToBounds,
                       "The Metal surface must anchor to top-left and clip instead of stretching during resizes")
        }
    }

    let first = try unwrap(workspace.activePane?.terminal, "Missing local terminal")
    try await waitFor("The default renderer did not start") {
        workspace.activeTab?.status == .connected && first.window === window && first.isUsingMetalRenderer == supportsMetal
    }
    try expectTopLeftLayerAnchoring(first, expectMetal: supportsMetal)
    workspace.split(right: true)
    let second = try unwrap(workspace.activePane?.terminal, "Missing split terminal")
    try await waitFor("The split did not inherit the default renderer") {
        workspace.activeTab?.status == .connected && second.window === window && second.isUsingMetalRenderer == supportsMetal
    }
    settings.terminalRenderer = .coreGraphics
    try await waitFor("Both visible splits must switch together") {
        !first.isUsingMetalRenderer && !second.isUsingMetalRenderer
    }
    workspace.toasts.dismiss(id: "terminal-renderer")
    settings.terminalRenderer = .metal
    first.applyRenderer { _, _ in throw MetalError.pipelineCreationFailed("simulated test failure") }
    try await waitFor("A failed Metal initialization must warn and leave the other pane independent") {
        workspace.toasts.items.contains { $0.id == "terminal-renderer" } && second.isUsingMetalRenderer == supportsMetal
    }
    try expect(!first.isUsingMetalRenderer && settings.terminalRenderer == .metal,
               "Fallback must keep Core Graphics active without overwriting the preference")
    settings.terminalRenderer = .coreGraphics
    try await waitFor("Could not return to Core Graphics") { !second.isUsingMetalRenderer }

    let request = try SharedFixture.get().request
    settings.hostKeyVerification = false
    workspace.connect(ConnectionRequest(record: nil, host: request.host, port: Int(request.port),
                                        username: request.username, authMethod: "password", password: request.password,
                                        privateKeySource: "path", privateKeyPath: "", privateKeyContent: "",
                                        passphrase: "", compression: true, keepAlive: true,
                                        keepAliveInterval: 60, serverAliveCountMax: 3))
    try await waitFor("The SSH terminal must open in Core Graphics") {
        workspace.activePane?.sshSession != nil && workspace.activePane?.terminal.window === window
            && workspace.activePane?.terminal.isUsingMetalRenderer == false && first.window == nil
    }
    let ssh = try unwrap(workspace.activePane?.sshSession, "SSH did not connect")
    let terminal = try unwrap(workspace.activePane?.terminal, "Missing SSH terminal")
    // The view now attaches on connection. Wait for the fixture shell to be ready
    // before selecting the buffer, since SwiftTerm clears a selection on output
    // that changes its cells, independently of any renderer switch.
    try await ssh.write(bytes: Data("printf 'skd-%s\\n' 'renderer-ready'\r".utf8))
    try await waitFor("The SSH shell did not finish starting") {
        String(decoding: terminal.getBufferAsData(), as: UTF8.self).contains("skd-renderer-ready")
    }
    terminal.feed(text: "\r\nrenderer-check 你好 🚀\r\n")
    terminal.selectAll(nil)
    let selection = terminal.getSelection()
    settings.terminalRenderer = .metal
    try await waitFor("The SSH terminal must switch in place") { terminal.isUsingMetalRenderer == supportsMetal }
    try expectTopLeftLayerAnchoring(terminal, expectMetal: supportsMetal)
    try expect(workspace.activePane?.sshSession === ssh && terminal === workspace.activePane?.terminal
               && selection?.contains("renderer-check 你好 🚀") == true && terminal.getSelection() == selection,
               "Changing renderer must preserve the SSH session, terminal contents and selection")
    workspace.activatePage(localPage)
    try await waitFor("Background splits must catch up on reattachment") {
        first.window === window && second.window === window && first.isUsingMetalRenderer == supportsMetal
            && second.isUsingMetalRenderer == supportsMetal
    }
    try expect(workspace.activePane?.terminal === second && workspace.activeTab?.status == .connected,
               "Switching must keep the original local session")
    _ = workspace.closeActiveTab()
    try await waitFor("Closing the split must release its renderer") { !second.isUsingMetalRenderer }
}

@MainActor
func busyTerminalSessionsRequireConfirmation() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "skd-close-checks-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = try unwrap(ProcessInfo.processInfo.environment["SKD_FIXTURE"], "Missing SSH fixture")
    let fixture = try Fixture(executable: executable, shellIntegrationHome: directory)
    defer { fixture.stop() }

    var prompts: [(BusySessionCloseAction, Int)] = []
    var confirm = false
    let workspace = Workspace(connections: ConnectionStore(directory: directory),
                              settings: AppSettings(directory: directory),
                              confirmBusyClose: { action, count in
                                  prompts.append((action, count))
                                  return confirm
                              })
    defer { workspace.closeAll() }
    workspace.settings.hostKeyVerification = false
    workspace.connect(ConnectionRequest(record: nil, host: fixture.request.host, port: Int(fixture.request.port),
                                        username: fixture.request.username, authMethod: "password",
                                        password: fixture.request.password, privateKeySource: "path", privateKeyPath: "",
                                        privateKeyContent: "", passphrase: "", compression: true, keepAlive: true,
                                        keepAliveInterval: 60, serverAliveCountMax: 3))

    func waitFor(_ message: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !predicate() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try expect(predicate(), message)
    }

    let ssh = try unwrap(workspace.activeTab, "SSH did not create a tab")
    let pane = try unwrap(ssh.pane, "SSH did not create a terminal")
    let shellPromptCount = OSAllocatedUnfairLock(initialState: 0)
    let promptObservation = pane.terminal.observeOscEvents(codes: [633]) { event in
        if event.payload.elementsEqual("A".utf8) {
            shellPromptCount.withLock { $0 += 1 }
        }
    }
    defer { promptObservation.cancel() }
    let delegate = AppDelegate(workspace: workspace)
    let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    try await waitFor("The SSH terminal did not connect") { workspace.activeTab?.status == .connected }
    try await waitFor("The real SSH shell emitted no initial prompt event") { shellPromptCount.withLock { $0 > 0 } }
    let initialPromptCount = shellPromptCount.withLock { $0 }
    try expect(workspace.sendToActiveTerminal("sleep 2"), "The SSH terminal did not accept input")
    try await waitFor("The real SSH shell emitted no command-start event") { pane.isCommandRunning }
    try expect(!delegate.windowShouldClose(window) && workspace.activeTab?.id == ssh.id,
               "Cancelling a red-button close must retain the active tab and window")
    try expect(prompts.count == 1 && prompts.last?.0 == .closeTabs && prompts.last?.1 == 1,
               "Closing a busy tab must ask once")
    // The shell can emit a prompt event after reporting command completion.
    try await waitFor("The real SSH shell did not return to its prompt") {
        !pane.isCommandRunning && shellPromptCount.withLock { $0 > initialPromptCount }
    }

    pane.terminal.feed(text: "\u{1b}]63")
    pane.terminal.feed(text: "3;C\u{1b}\\")
    try await waitFor("A split OSC with a string terminator did not start the command") { pane.isCommandRunning }
    pane.terminal.feed(text: "\u{1b}]633;P;Cwd=/tmp\u{7}\u{1b}]633;D;\u{7}")
    workspace.openLocalTerminal()
    try await waitFor("The local terminal did not connect") { workspace.activeTab?.status == .connected }
    try expect(!delegate.windowShouldClose(window) && workspace.activeTab?.id == ssh.id
               && prompts.count == 1 && pane.isCommandRunning,
               "The red button must close only the active idle tab without prompting for the busy background tab")

    // Keep the SSH session on a background page when quitting.
    workspace.openLocalTerminal()
    let app = NSApplication.shared
    try expect(delegate.applicationShouldTerminate(app) == .terminateCancel,
               "Cancelling Quit must keep all sessions")
    try expect(prompts.count == 2 && prompts.last?.0 == .quit && prompts.last?.1 == 1,
               "Quit must count busy sessions on background pages")
    confirm = true
    try expect(delegate.applicationShouldTerminate(app) == .terminateNow && pane.isCommandRunning,
               "Confirming Quit must allow termination before cleanup")

    pane.terminal.feed(text: "\u{1b}]633;A\u{7}")
    try await waitFor("OSC 633;A did not clear the command state") { !pane.isCommandRunning }
    let promptCount = prompts.count
    try expect(delegate.applicationShouldTerminate(app) == .terminateNow && prompts.count == promptCount,
               "Quit must skip confirmation when no session is busy")

    pane.terminal.feed(text: "\u{1b}]633;C\u{7}")
    try await waitFor("A new command did not mark the session busy") { pane.isCommandRunning }
    let group = try unwrap(workspace.groups.values.first { $0.tabs.contains { $0.id == ssh.id } }, "Missing SSH group")
    let local = try unwrap(workspace.activeTab, "Missing local tab")
    workspace.moveTab(groupId: workspace.activeGroup.id, tabId: local.id, toGroup: group.id, index: nil)
    workspace.duplicateTab(id: local.id)
    let duplicate = try unwrap(group.tabs.last, "Missing duplicate")
    let duplicatePane = try unwrap(duplicate.pane, "Missing terminal for the duplicate")
    try await waitFor("The duplicate local tab did not connect") { group.activeTab?.status == .connected }
    duplicatePane.terminal.feed(text: "\u{1b}]633;C\u{7}")
    try await waitFor("The duplicate was not marked busy") { duplicatePane.isCommandRunning }

    confirm = false
    workspace.closeOtherTabs(groupId: group.id, tabId: local.id)
    try expect(prompts.count == promptCount + 1 && prompts.last?.0 == .closeTabs && prompts.last?.1 == 2,
               "Close Other Tabs must ask once for both busy tabs being closed")
    try expect(group.tabs.map(\.id) == [ssh.id, local.id, duplicate.id],
               "Cancelling a bulk close must retain every tab in order")

    workspace.closeTabs(groupId: group.id, keeping: { $0 >= 1 })
    try expect(prompts.count == promptCount + 2 && prompts.last?.1 == 1 && group.tabs.count == 3,
               "Close Tabs to Left must count only busy tabs to the left and honor cancellation")

    confirm = true
    workspace.closeTabs(groupId: group.id, keeping: { $0 <= 1 })
    try expect(prompts.count == promptCount + 3 && prompts.last?.1 == 1
               && group.tabs.map(\.id) == [ssh.id, local.id] && pane.isCommandRunning,
               "Close Tabs to Right must close only the tabs to the right")

    workspace.closeOtherTabs(groupId: group.id, tabId: local.id)
    try expect(prompts.count == promptCount + 4 && group.tabs.map(\.id) == [local.id] && !pane.isCommandRunning,
               "Confirming Close Other Tabs must keep the selected tab and reset closed command state")
    try expect(!delegate.windowShouldClose(window) && !workspace.hasAnyTabs,
               "The red button must leave the window open after closing the final tab")

    let previousDelegate = app.delegate
    let quitObserver = QuitRequestObserver()
    app.delegate = quitObserver
    defer { app.delegate = previousDelegate }
    window.delegate = delegate
    window.performClose(nil)
    try expect(quitObserver.requests == 1, "The red button must request Quit when the workspace is empty")
}

@MainActor
private final class QuitRequestObserver: NSObject, NSApplicationDelegate {
    private(set) var requests = 0

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        requests += 1
        return .terminateCancel
    }
}

@MainActor
private final class TerminalInputCapture: TerminalViewDelegate {
    var bytes = Data()
    func send(source: TerminalView, data: ArraySlice<UInt8>) { bytes.append(contentsOf: data) }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func scrolled(source: TerminalView, position: Double) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

@MainActor
func markedTextOnlySendsCommittedBytesToItsOwnTerminal() async throws {
    let first = TerminalView(frame: CGRect(x: 0, y: 0, width: 480, height: 300))
    let second = TerminalView(frame: first.frame)
    let firstInput = TerminalInputCapture()
    let secondInput = TerminalInputCapture()
    first.terminalDelegate = firstInput
    second.terminalDelegate = secondInput
    let insertion = NSRange(location: NSNotFound, length: 0)

    first.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: insertion)
    try expect(first.hasMarkedText(), "AppKit did not keep marked text")
    try expect(firstInput.bytes.isEmpty, "Marked text reached the terminal before commit")
    first.insertText("你好", replacementRange: insertion)
    second.insertText("世界", replacementRange: insertion)
    for _ in 0..<30 {
        if !firstInput.bytes.isEmpty && !secondInput.bytes.isEmpty { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    try expect(!first.hasMarkedText(), "Marked text survived commit")
    try expect(firstInput.bytes == Data("你好".utf8), "First pane did not receive exactly one UTF-8 commit")
    try expect(secondInput.bytes == Data("世界".utf8), "Second pane did not receive exactly one UTF-8 commit")
}

@MainActor
func focusChangeClearsOldComposition() throws {
    let first = TerminalView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
    let second = TerminalView(frame: CGRect(x: 300, y: 0, width: 300, height: 200))
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 200),
                                 styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView?.addSubview(first)
    window.contentView?.addSubview(second)
    try expect(window.makeFirstResponder(first), "Cannot focus first terminal")
    first.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0),
                        replacementRange: NSRange(location: NSNotFound, length: 0))
    try expect(window.makeFirstResponder(second), "Cannot focus second terminal")
    try expect(!first.hasMarkedText() && !second.hasMarkedText(), "Old terminal retained its composition")
}

@MainActor
func terminalBackgroundImagePersists() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4,
                                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    else { throw TestFailure(message: "Could not build a test PNG") }
    let red = NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1)
    for x in 0..<4 {
        for y in 0..<4 { bitmap.setColor(red, atX: x, y: y) }
    }
    guard let imageData = bitmap.representation(using: .png, properties: [:])
    else { throw TestFailure(message: "Could not encode a test PNG") }

    let settings = AppSettings(directory: directory)
    try expect(!settings.hasBackgroundImage && settings.backgroundImageOpacity == 30
               && settings.backgroundImageBlur == 0 && settings.backgroundImagePosition == "cover",
               "The background image must default to the web app's empty 30% cover state")
    try expect(AppSettings.isValidBackgroundImage(imageData), "A real PNG must validate as a background image")
    try expect(!AppSettings.isValidBackgroundImage(Data("not an image".utf8)),
               "Non-image bytes must not validate as a background image")
    try expect(!AppSettings.isValidBackgroundImage(Data(count: AppSettings.backgroundImageMaxBytes + 1)),
               "An oversized file must not validate as a background image")

    settings.backgroundImage = imageData
    settings.backgroundImageOpacity = 55
    settings.backgroundImageBlur = 7
    settings.backgroundImagePosition = "tile"
    settings.save()
    let reloaded = AppSettings(directory: directory)
    try expect(reloaded.backgroundImage == imageData && reloaded.backgroundImageOpacity == 55
               && reloaded.backgroundImageBlur == 7 && reloaded.backgroundImagePosition == "tile",
               "The image and its tuning must round-trip through the settings directory")
    // The bytes live outside settings.json, so saving panel geometry must not
    // have to rewrite megabytes of JSON (or lose the image).
    let json = try String(contentsOf: directory.appending(path: "settings.json"), encoding: .utf8)
    try expect(!json.contains(imageData.base64EncodedString()),
               "The image bytes must not be embedded in settings.json")

    reloaded.backgroundImageOpacity = 0
    reloaded.save()
    let hidden = AppSettings(directory: directory)
    try expect(hidden.backgroundImageOpacity == 0 && hidden.backgroundImage == imageData
               && hidden.visibleBackgroundImage == nil,
               "Zero opacity must hide the image without removing it from settings")
    hidden.backgroundImageOpacity = 5
    try expect(hidden.visibleBackgroundImage == imageData, "Increasing opacity must show the saved image again")

    reloaded.backgroundImage = nil
    reloaded.save()
    try expect(AppSettings(directory: directory).backgroundImage == nil,
               "Removing the image must persist across saves")

    // Out-of-range stored values clamp exactly like the other numeric fields.
    try Data(#"{"backgroundImageOpacity":500,"backgroundImageBlur":-3,"backgroundImagePosition":"bogus"}"#.utf8)
        .write(to: directory.appending(path: "settings.json"))
    let clamped = AppSettings(directory: directory)
    try expect(clamped.backgroundImageOpacity == 100 && clamped.backgroundImageBlur == 0
               && clamped.backgroundImagePosition == "cover",
               "Stored background image values must clamp and fall back to cover")

    // CSS background-size math: fill, fit, natural size and repeat.
    let bounds = CGRect(x: 0, y: 0, width: 200, height: 200)
    let imageSize = CGSize(width: 100, height: 50)
    try expect(TerminalBackgroundLayout.rects(imageSize: imageSize, in: bounds, position: "cover")
               == [CGRect(x: -100, y: 0, width: 400, height: 200)],
               "Cover must scale to fill and crop")
    try expect(TerminalBackgroundLayout.rects(imageSize: imageSize, in: bounds, position: "contain")
               == [CGRect(x: 0, y: 50, width: 200, height: 100)],
               "Contain must scale to fit inside")
    try expect(TerminalBackgroundLayout.rects(imageSize: imageSize, in: bounds, position: "center")
               == [CGRect(x: 50, y: 75, width: 100, height: 50)],
               "Center must keep the natural size")
    let tiles = TerminalBackgroundLayout.rects(imageSize: imageSize, in: bounds, position: "tile")
    try expect(tiles.count == 15 && tiles.allSatisfy { $0.size == imageSize }
               && tiles.contains { $0.minX < 0 && $0.minY < 0 }
               && tiles.contains { $0.maxX > bounds.maxX && $0.maxY > bounds.maxY },
               "Tile must repeat a centered tile past every edge")

    // A square cover image extends above and below this wide terminal pane.
    let view = TerminalBackgroundImageView(frame: CGRect(x: 0, y: 60, width: 200, height: 80))
    view.imageData = imageData
    view.position = "cover"
    view.opacityFraction = 0.5
    view.blurRadius = 20
    guard let canvas = CGContext(data: nil, width: 200, height: 200, bitsPerComponent: 8,
                                 bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw TestFailure(message: "Could not build a canvas") }
    canvas.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
    canvas.fill(bounds)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: canvas, flipped: false)
    canvas.translateBy(x: view.frame.minX, y: view.frame.minY)
    view.draw(view.bounds)
    NSGraphicsContext.restoreGraphicsState()
    guard let composite = canvas.makeImage() else { throw TestFailure(message: "Could not read the canvas") }
    let rendered = NSBitmapImageRep(cgImage: composite)
    guard let inside = rendered.colorAt(x: 100, y: 100),
          let above = rendered.colorAt(x: 100, y: 25),
          let below = rendered.colorAt(x: 100, y: 175)
    else { throw TestFailure(message: "Could not read the background pixels") }
    try expect(inside.redComponent > 0.25 && inside.blueComponent > 0.25 && inside.alphaComponent == 1,
               "The image must blend over the terminal background")
    try expect(above.redComponent == 0 && above.blueComponent == 1
               && below.redComponent == 0 && below.blueComponent == 1,
               "The image must stay inside the terminal pane")
}
