import AppKit
import Foundation
import os
import SwiftTerm
import SwiftUI
import SKDNative
import SQLite3

@MainActor
func terminalDragSelectsText() throws {
    let workspace = temporaryWorkspace()
    defer { try? FileManager.default.removeItem(at: workspace.connections.directory) }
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
func workspacePagesAndSplitsKeepSessions() throws {
    let workspace = temporaryWorkspace()
    workspace.container.frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    try expect(!workspace.hasAnyTabs, "A fresh workspace must start without tabs")
    try expect(workspace.pages.count == 1 && workspace.groups.count == 1, "The default state is one page and one group")

    workspace.openLocalTerminal()
    try expect(workspace.hasAnyTabs, "The local terminal did not create a tab")
    let firstGroup = workspace.activeGroup.id
    try expect(workspace.activeGroup.tabs.count == 1, "An empty focused group must take the new tab")
    let firstTab = try unwrap(workspace.activeTab, "The local terminal is not active")

    workspace.split(right: true)
    let rightGroup = workspace.activeGroup.id
    try expect(rightGroup != firstGroup, "Splitting right did not create a group")
    try expect(workspace.activePage.grid.leafIds == [firstGroup, rightGroup], "Right split order differs")
    try expect(workspace.groups[firstGroup]?.tabs.map(\.id) == [firstTab.id], "A split must keep the source tab")
    let rightTab = try unwrap(workspace.activeTab, "A split must open a session in the new pane")
    try expect(workspace.activeGroup.tabs.count == 1 && rightTab.isLocal && rightTab.id != firstTab.id
               && rightTab.pane != nil && rightTab.pane !== firstTab.pane,
               "The new pane must run its own local shell")
    try expect(workspace.activePane === rightTab.pane, "The new pane's terminal must become active")
    workspace.split(right: false)
    let downGroup = workspace.activeGroup.id
    try expect(workspace.activePage.grid.leafIds == [firstGroup, rightGroup, downGroup],
               "Splitting down must append the new pane inside the split")
    workspace.container.layoutSubtreeIfNeeded()
    let rightSplit = workspace.activePage.root as? NSSplitView
    try expect(rightSplit?.arrangedSubviews.allSatisfy { $0.frame.width > 300 } == true, "A split collapsed a pane")

    try expect(workspace.groups.values.allSatisfy { $0.tabs.count == 1 }, "No split may leave a blank pane")

    workspace.focus(index: 0)
    try expect(workspace.activeGroup.id == firstGroup, "Focus did not move to the first group")
    workspace.focus(groupId: downGroup)
    _ = workspace.closeActiveTab()
    try expect(!workspace.activePage.grid.leafIds.contains(downGroup), "Closing the last tab must drop the group")
    try expect(workspace.activePage.grid.leafIds.count == 2, "The split did not collapse")

    workspace.focus(groupId: firstGroup)
    workspace.openLocalTerminal()
    try expect(workspace.pages.count == 2, "A tab in a non-empty group must open a new page")
    try expect(workspace.activePageId == workspace.pages.last?.id, "The new page must become active")
    try expect(workspace.sessions(of: workspace.activePage).count == 1, "The new page must show one session")

    workspace.activatePage(workspace.pages[0].id)
    let sourceGroup = workspace.activeGroup.id
    let panesBeforeMove = workspace.activePage.grid.leafIds.count
    workspace.moveActiveTabToNewGroup(right: true, first: false)
    try expect(workspace.activeGroup.id == sourceGroup && workspace.activePage.grid.leafIds.count == panesBeforeMove,
               "Moving a pane's only tab out of it must not leave a blank pane")
    workspace.duplicateActiveTab()
    let movedTab = workspace.activeTab?.id
    let movedTerminal = try unwrap(workspace.activePane?.terminal, "The duplicate needs a terminal")
    workspace.moveActiveTabToNewGroup(right: true, first: false)
    try expect(workspace.activeGroup.id != sourceGroup, "Moving a tab must focus the new group")
    try expect(workspace.activeGroup.tabs.first?.id == movedTab, "The moved tab did not land in the new group")
    workspace.container.layoutSubtreeIfNeeded()
    try expect(movedTerminal.isDescendant(of: workspace.activeGroup.surface),
               "Refreshing the original pane must not detach the moved terminal from its new pane")
    try expect(workspace.groups[sourceGroup]?.tabs.count == 1, "The source group must keep its other tab")
    try expect(workspace.activePage.grid.leafIds.count == panesBeforeMove + 1,
               "Moving a tab must split its own group")
    try expect(workspace.activePage.grid.leafIds.contains(workspace.activeGroup.id),
               "The new group must belong to the page")

    let empty = temporaryWorkspace()
    empty.split(right: true)
    try expect(empty.groups.count == 1 && empty.activePage.grid.leafIds.count == 1,
               "Splitting without a session must not add a pane")
    try expect(!empty.closeActiveTab(), "Closing without a tab must report that nothing was closed")
    for group in workspace.groups.values {
        for tab in group.tabs { tab.pane?.disconnect() }
    }
}

@MainActor
func localSplitStartsInTheCurrentDirectoryAndTakesFocus() async throws {
    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    let target = directory.appending(path: "work; \\测试", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    defer {
        workspace.closeAll()
        try? FileManager.default.removeItem(at: directory)
    }

    let frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    let window = WorkspaceWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.workspace = workspace
    workspace.container.frame = frame
    window.contentView?.addSubview(workspace.container)
    workspace.openLocalTerminal(initialDirectory: directory.path)
    let original = try unwrap(workspace.activePane, "The source pane must host a terminal")

    func waitFor(_ message: String, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try expect(ready(), message)
    }
    try await waitFor("The source shell did not start") { workspace.activeTab?.status == .connected }
    let targetPath = target.resolvingSymlinksInPath().path
    let reportedPath = targetPath.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: ";", with: "\\x3b")
    let report = "printf '\\033]633;P;Cwd=%s\\007' \(shellEscapePath(reportedPath))"
    try expect(workspace.sendToActiveTerminal("cd \(shellEscapePath(targetPath)) && \(report)"),
               "The source shell must accept commands")
    try await waitFor("The source directory was not reported") { original.currentDirectory == targetPath }

    workspace.split(right: true)
    let newPane = try unwrap(workspace.activePane, "The split must host a new terminal")
    try await waitFor("The new shell did not start") { workspace.activeTab?.status == .connected }
    try expect(newPane !== original && window.firstResponder === newPane.terminal,
               "The independent shell must receive keyboard focus")
    try expect(workspace.sendToActiveTerminal("pwd"), "The new shell must accept commands")
    try await waitFor("The new shell did not inherit the source working directory") {
        String(decoding: newPane.terminal.getBufferAsData(), as: UTF8.self)
            .replacingOccurrences(of: "\n", with: "").contains(targetPath)
    }
    try await waitFor("The split shell was still running pwd") { !newPane.isCommandRunning }

    try expect(workspace.closeActiveTab() && workspace.activePane === original
               && window.firstResponder === original.terminal,
               "Closing the split must return keyboard focus to the source shell")
    try expect(workspace.activePage.grid.leafIds.count == 1 && workspace.activeTab?.status == .connected,
               "Closing the split must leave the original shell running")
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
func chromeMatchesOriginalMaterialAndAssets() throws {
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                 styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.installContent(EmptyView())
    let layers = window.contentView?.subviews ?? []
    guard layers.count == 2, let visualEffect = layers.first as? NSVisualEffectView else {
        throw TestFailure(message: "The material must sit behind the content")
    }
    try expect(!window.isOpaque && window.backgroundColor == .clear, "The backdrop needs a clear window")
    try expect(visualEffect.material == .sidebar, "Expected the AppKit sidebar material")
    try expect(visualEffect.blendingMode == .behindWindow, "Expected behind-window blending")
    try expect(visualEffect.state == .active, "The backdrop should survive switching windows")

    let workspace = temporaryWorkspace()
    workspace.appearance.attach(to: window)
    try expect(window.appearance?.name == .darkAqua, "Dark theme did not reach AppKit")
    workspace.appearance.theme = .light
    try expect(window.appearance?.name == .aqua, "Light theme did not reach AppKit")
    workspace.appearance.theme = .automatic
    try expect(window.appearance == nil, "Automatic theme must inherit the system appearance")

    let dark = ChromeColors(palette: .cupertino, dark: true)
    let light = ChromeColors(palette: .cupertino, dark: false)
    let reduced = ChromeColors(palette: .cupertino, dark: true, reduceTransparency: true)
    let contrast = ChromeColors(palette: .cupertino, dark: false, increaseContrast: true)
    try expect(dark.sidebarOpacity < light.sidebarOpacity && light.sidebarOpacity < 0.3,
               "Sidebar tint should leave the native backdrop visible")
    try expect(dark.sidebar == rgb(0x1e1e21) && light.sidebar == rgb(0xeeeef0), "Sidebar tokens differ")
    try expect(dark.terminalBackground == rgb(0x161618) && light.terminalBackground == rgb(0xffffff),
               "Terminal backgrounds differ")
    try expect(!reduced.usesMaterial && reduced.sidebarOpacity == 1, "Reduce Transparency needs an opaque sidebar")
    try expect(!contrast.usesMaterial && contrast.sidebarOpacity == 1, "Increase Contrast needs an opaque sidebar")
    try expect(ChromeIcon.allCases.allSatisfy { $0.image?.size == NSSize(width: 24, height: 24) },
               "Missing or invalid Lucide SVG resource")
    for name in Set(ChromeIcon.allCases.compactMap(\.symbolName)) {
        try expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil,
                   "Unknown workspace symbol: \(name)")
    }
}

@MainActor
func terminalMaterialTracksPreferences() async throws {
    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = workspace.settings
    try expect(settings.allowTransparency && settings.opacity == 60 && settings.terminalThemeId == ChromeColors.followPalette,
               "New terminals should follow the palette at 60% opacity")
    let pane = Pane()
    workspace.addTab(WorkspaceTab(id: "glass", name: "Local", isLocal: true, host: "localhost",
                                  username: "", status: .pending, pane: pane))
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
    window.installContent(WorkspaceChrome(workspace: workspace))
    workspace.appearance.attach(to: window)
    func expectOpacity(_ alpha: CGFloat) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            if abs(pane.terminal.backgroundOpacity - alpha) < 0.001 { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw TestFailure(message: "Expected a terminal opacity of \(alpha), got \(pane.terminal.backgroundOpacity)")
    }
    let accessible = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ||
        NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    try await expectOpacity(accessible ? 1 : settings.opacity / 100)
    try expect(pane.terminal.nativeForegroundColor == rgb(0xd6d9df) &&
               pane.terminal.selectedTextBackgroundColor == rgb(0x344960),
               "SwiftTerm should receive Graphite text and selection colors")
    settings.opacity = 85
    settings.allowTransparency = false
    settings.save()
    try await expectOpacity(1)
    let saved = AppSettings(directory: directory)
    try expect(!saved.allowTransparency && saved.opacity == 85, "An explicit solid preference must round-trip")
    settings.allowTransparency = true
    try await expectOpacity(accessible ? 1 : 0.85)
    try expect(pane.terminal.nativeForegroundColor.alphaComponent == 1, "Transparency should leave text opaque")
}

@MainActor
func palettesDecodeEveryVariant() throws {
    let appearance = temporaryWorkspace().appearance
    try expect(appearance.theme == .dark && appearance.palette == .graphite, "Appearance defaults differ")

    let palettes = ChromeResources.appearance.palettes
    try expect(Set(palettes.keys) == Set(ChromePalette.allCases.map(\.rawValue)),
               "Appearance.json does not cover the five palettes")
    try expect(palettes["system"]?.terminal == "vs-code-dark" && palettes["graphite"]?.terminal == "graphite"
               && palettes["midnight"]?.terminal == "tokyo-night" && palettes["nordic"]?.terminal == "nord"
               && palettes["cupertino"]?.terminal == "vs-code-dark",
               "Unexpected terminal theme recommendations")

    for palette in ChromePalette.allCases {
        for dark in [true, false] {
            let colors = ChromeColors(palette: palette, dark: dark)
            let following = colors.resolvedTerminalThemeId(ChromeColors.followPalette)
            try expect(following == (dark ? colors.paletteTerminalThemeId : "vs-code-light"),
                       "Following the workspace should respect its effective appearance")
            for choice in AppSettings.terminalThemeOptions {
                try expect(colors.terminalTheme(override: choice.id).ansi.count == 16,
                           "Incomplete ANSI palette for \(choice.name)")
            }
            try expect(colors.sidebar.alphaComponent == 1 && colors.terminalBackground.alphaComponent == 1,
                       "\(palette.rawValue) \(dark ? "dark" : "light") tokens did not decode")
        }
    }
    let dark = ChromeColors(palette: .cupertino, dark: true)
    let night = ChromeColors(palette: .cupertino, dark: true, workspaceThemeId: "tokyo-night")
    let panel = try unwrap(night.panelSurface.usingColorSpace(.sRGB), "Missing panel color")
    try expect(panel.alphaComponent > night.sidebarOpacity && panel.alphaComponent < 1 &&
               panel.blueComponent > panel.redComponent && panel.redComponent > night.toolbarBackground.redComponent,
               "The file panel needs a translucent, lifted tint")
    try expect(ChromeColors(palette: .cupertino, dark: true, reduceTransparency: true,
                            workspaceThemeId: "tokyo-night").panelSurface == dark.background,
               "Reduced transparency should make the panel opaque")
    try expect(ChromeColors(palette: .cupertino, dark: true, increaseContrast: true,
                            workspaceThemeId: "tokyo-night").panelSurface == dark.background,
               "High contrast should keep the palette background")
    try expect(ChromeColors(palette: .cupertino, dark: false, workspaceThemeId: "tokyo-night").panelSurface.withAlphaComponent(1)
               == ChromeColors(palette: .cupertino, dark: false).background,
               "A dark terminal theme must not darken the light file browser")
    try expect(ChromeColors(palette: .system, dark: true).sidebar == rgb(0x1e1e21), "System dark sidebar differs")
    try expect(dark.workspaceToolbarBackground(terminalThemeId: "tokyo-night") == dark.terminalTheme(override: "tokyo-night").background
               && dark.workspaceToolbarBackground(terminalThemeId: "solarized-light") == dark.workspaceBackground
               && dark.workspaceToolbarBackground(terminalThemeId: nil) == dark.workspaceBackground,
               "The toolbar must match compatible terminal themes and fall back to the workspace color")

    let translucent = ChromeColorValue.color("rgb(255 255 255 / 0.85)")
    try expect(translucent.redComponent == 1 && translucent.alphaComponent == 0.85, "rgb() parsing differs")
    try expect(ChromeColorValue.color("var(--system-accent, #0a84ff)") == NSColor.controlAccentColor,
               "The system accent token must follow macOS")
}

@MainActor
func graphiteFollowsWorkspaceAndKeepsOverrides() throws {
    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = workspace.settings
    settings.save()
    let saved = AppSettings(directory: directory)
    try expect(saved.terminalThemeId == ChromeColors.followPalette && saved.palette == .graphite,
               "Following the palette should round-trip")
    let graphite = ChromeColors(palette: .graphite, dark: true, workspaceThemeId: saved.terminalThemeId)
    let theme = graphite.terminalTheme(override: saved.terminalThemeId)
    try expect(theme.ansi[8] == rgb(0xa3aab5) && theme.ansi[4] == graphite.primary &&
               theme.cursor == rgb(0xb4d3ff) && theme.background == rgb(0x181818) &&
               graphite.toolbarBackground == theme.background, "Graphite colors should agree across surfaces")
    try expect(graphite.sidebarOpacity == 0.25 && abs(graphite.panelSurface.alphaComponent - 0.45) < 0.001,
               "Graphite should use independent sidebar and panel tints")
    let nordic = ChromeColors(palette: .nordic, dark: true)
    try expect(nordic.terminalTheme(override: saved.terminalThemeId).foreground == rgb(0xd8dee9),
               "Following should switch terminals when the palette changes")
    saved.terminalThemeId = "one-dark"
    saved.allowTransparency = false
    saved.opacity = 85
    saved.save()
    let manual = AppSettings(directory: directory)
    try expect(manual.terminalThemeId == "one-dark" && !manual.allowTransparency && manual.opacity == 85,
               "An existing manual choice must not migrate to the new preset")
    try expect(graphite.terminalTheme(override: manual.terminalThemeId).background == rgb(0x181818) &&
               nordic.terminalTheme(override: manual.terminalThemeId).ansi[8] == rgb(0x5c6370),
               "Preserve One Dark's previous Graphite background and ANSI colors")
}

@MainActor
func menuBarCommandsAndShortcuts() throws {
    let delegate = AppDelegate(workspace: temporaryWorkspace())
    let submenus = delegate.buildMenu().items.compactMap(\.submenu)
    try expect(submenus.map(\.title) == ["skd", "File", "Edit", "Tools", "Connection", "Window"],
               "Menu bar submenus differ")

    func entries(_ title: String) -> [String] {
        (submenus.first { $0.title == title }?.items ?? []).map { $0.isSeparatorItem ? "—" : $0.title }
    }
    try expect(entries("File") == ["New Connection...", "New Local Terminal", "—", "Save Connection", "Close"],
               "File menu differs")
    try expect(entries("Edit") == ["Undo", "Redo", "—", "Cut", "Copy", "Paste", "—", "Select All", "—",
                                   "Find...", "Clear Screen"], "Edit menu differs")
    try expect(entries("Tools") == ["Options...", "—", "Check for Updates"], "Tools menu differs")
    try expect(entries("Connection") == ["New Tab", "Duplicate Tab", "—", "Next Tab", "Previous Tab", "—",
                                         "Reconnect", "Disconnect", "—", "Port Forwarding…"],
               "Connection menu differs")
    try expect(entries("Window") == ["Minimize", "Zoom", "Enter Full Screen"], "Window menu differs")

    func item(_ id: String) throws -> NSMenuItem {
        guard let item = submenus.flatMap(\.items).first(where: { $0.identifier?.rawValue == id }) else {
            throw TestFailure(message: "Missing menu item \(id)")
        }
        return item
    }
    func expectAccelerator(_ id: String, _ key: String, _ mask: NSEvent.ModifierFlags) throws {
        let item = try item(id)
        try expect(item.keyEquivalent == key && item.keyEquivalentModifierMask == mask,
                   "\(id) accelerator is \(item.keyEquivalent) with mask \(item.keyEquivalentModifierMask)")
    }
    try expectAccelerator("new_connection", "n", [.command])
    try expectAccelerator("new_local_terminal", "l", [.command, .shift])
    try expectAccelerator("save_connection", "s", [.command])
    try expectAccelerator("close_connection", "w", [.command])
    try expectAccelerator("find", "f", [.command])
    try expectAccelerator("clear_screen", "l", [.command])
    try expectAccelerator("new_tab", "t", [.command])
    try expectAccelerator("clone_tab", "d", [.command])
    try expectAccelerator("reconnect", f5KeyEquivalent, [])
    for id in ["settings", "check_updates", "next_tab", "prev_tab", "disconnect", "port_forwarding"] {
        try expectAccelerator(id, "", [])
    }

    for id in ["new_connection", "new_tab", "new_local_terminal", "close_connection", "settings", "check_updates"] {
        try expect(delegate.validateMenuItem(try item(id)), "\(id) must stay enabled")
    }
    for id in ["save_connection", "find", "clone_tab", "next_tab",
               "prev_tab", "port_forwarding", "clear_screen", "reconnect", "disconnect"] {
        try expect(!delegate.validateMenuItem(try item(id)), "\(id) must be disabled without a session")
    }
    try expect(NSApp.servicesMenu != nil && NSApp.windowsMenu != nil, "Services and Window menus are not wired")
}

@MainActor
func legacyConnectionsImportOnlyIntoANewLibrary() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let legacy = root.appendingPathComponent("localstorage.sqlite3")
    let native = root.appendingPathComponent("native")
    let records = """
    [{"id":"old-ssh","name":"旧连接","host":"test.invalid","folder":"Servers","hasStoredPassword":true}]
    """
    let folders = """
    [{"id":"old-folder","name":"Servers","path":"Servers"}]
    """
    func addLegacyRows() throws {
        var handle: OpaquePointer?
        let status = sqlite3_open(legacy.path, &handle)
        defer { sqlite3_close(handle) }
        try expect(status == SQLITE_OK, "Could not open the legacy test database")
        let rows = [("skd-connections", records), ("skd-connection-folders", folders)]
        let inserts = rows.map { key, value in
            let bytes = Data(value.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] })
            let hex = bytes.map { String(format: "%02x", $0) }.joined()
            return "INSERT INTO ItemTable VALUES ('\(key)', X'\(hex)');"
        }.joined()
        let sql = "CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value BLOB);" + inserts
        try expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK, "Could not seed the legacy test database")
    }
    try addLegacyRows()
    let original = try Data(contentsOf: legacy)
    let store = ConnectionStore(directory: native)
    try expect(store.importFromInstalledApp(databases: [legacy]) == 1, "The connection should import once")
    let saved = ConnectionStore(directory: native)
    try expect(saved.connection(id: "old-ssh")?.name == "旧连接" &&
               saved.connection(id: "old-ssh")?.hasStoredPassword == true,
               "The import must keep UTF-16 names, connection IDs and Keychain references")
    try expect(saved.folders.contains { $0.id == "old-folder" && $0.path == "Servers" },
               "The legacy folder should keep its identity")
    try expect(saved.importFromInstalledApp(databases: [legacy]) == 0, "Existing profiles should take precedence")
    try Data("[]".utf8).write(to: native.appendingPathComponent("connections.json"), options: .atomic)
    let emptied = ConnectionStore(directory: native)
    try expect(emptied.importFromInstalledApp(databases: [legacy]) == 0 && emptied.connections.isEmpty,
               "An intentionally empty native library should stay empty")
    try expect(try Data(contentsOf: legacy) == original, "The legacy database must remain read-only")
}

@MainActor
func workspaceShortcutsRouteByFocus() throws {
    let workspace = temporaryWorkspace()
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                 styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.workspace = workspace
    workspace.container.frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    window.contentView?.addSubview(workspace.container)
    workspace.openLocalTerminal()

    func key(_ characters: String, _ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                         windowNumber: 0, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
    }

    let firstGroup = workspace.activeGroup.id
    window.sendEvent(key("\\", 42, [.control]))
    try expect(workspace.activePage.grid.leafIds.count == 2, "Ctrl+\\ did not split right")
    try expect(workspace.activeGroup.id != firstGroup, "The new pane did not take focus")
    window.sendEvent(key("|", 42, [.control, .shift]))
    try expect(workspace.activePage.grid.leafIds.count == 3, "Ctrl+Shift+\\ did not split down")
    window.sendEvent(key("1", 18, [.control]))
    try expect(workspace.activeGroup.id == firstGroup, "Ctrl+1 did not focus the first group")

    window.sendEvent(key("b", 11, [.command]))
    try expect(!workspace.sidebarVisible, "⌘B did not hide the sidebar")
    guard let terminal = workspace.activePane?.terminal else {
        throw TestFailure(message: "The focused group has no terminal")
    }
    try expect(window.makeFirstResponder(terminal), "Cannot focus the terminal")
    window.sendEvent(key("b", 11, [.command]))
    try expect(!workspace.sidebarVisible, "⌘B must be ignored while the terminal has focus")
    window.sendEvent(key("\\", 42, [.control]))
    try expect(workspace.activePage.grid.leafIds.count == 4, "Ctrl+\\ must still split under the terminal")

    workspace.focus(groupId: firstGroup)
    workspace.duplicateActiveTab()
    let tabs = workspace.activeGroup.tabs.map(\.id)
    try expect(tabs.count == 2, "Duplicating a local tab must add it to the same group")
    window.sendEvent(key("\t", 48, [.control]))
    try expect(workspace.activeGroup.activeTabId == tabs[0], "⌃Tab did not wrap to the first tab")
    window.sendEvent(key("\t", 48, [.control, .shift]))
    try expect(workspace.activeGroup.activeTabId == tabs[1], "⌃⇧Tab did not move back")
    workspace.activateAdjacentTab(forward: true, wrapping: false)
    try expect(workspace.activeGroup.activeTabId == tabs[1], "The menu item must clamp at the last tab")

    for group in workspace.groups.values {
        for tab in group.tabs { tab.pane?.disconnect() }
    }
}

@MainActor
func rebindingShortcutsChangesBehaviour() throws {
    let workspace = temporaryWorkspace()
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                 styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.workspace = workspace
    workspace.container.frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    window.contentView?.addSubview(workspace.container)
    workspace.openLocalTerminal()
    workspace.duplicateActiveTab()
    let tabs = workspace.activeGroup.tabs.map(\.id)
    try expect(tabs.count == 2, "Duplicating a local tab must add it to the same group")

    func key(_ characters: String, _ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                         windowNumber: 0, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
    }

    workspace.settings.nextTabShortcut = "⌘+]"
    workspace.settings.previousTabShortcut = "⌘+["
    window.sendEvent(key("\t", 48, [.control]))
    try expect(workspace.activeGroup.activeTabId == tabs[1], "⌃Tab must be inert once next tab is rebound")
    window.sendEvent(key("]", 30, [.command]))
    try expect(workspace.activeGroup.activeTabId == tabs[0], "⌘] did not wrap to the first tab")
    window.sendEvent(key("[", 33, [.command]))
    try expect(workspace.activeGroup.activeTabId == tabs[1], "⌘[ did not move back")

    // The Close menu item owns ⌘W, so the default binding must not close here too.
    window.sendEvent(key("w", 13, [.command]))
    try expect(workspace.activeGroup.tabs.count == 2, "⌘W must stay with the Close menu item")
    workspace.settings.closeTabShortcut = "⌘+⇧+W"
    window.sendEvent(key("W", 13, [.command, .shift]))
    try expect(workspace.activeGroup.tabs.count == 1, "The rebound close shortcut did not close a tab")

    for group in workspace.groups.values {
        for tab in group.tabs { tab.pane?.disconnect() }
    }
}

@MainActor
func reconnectingALocalTabDoesNotRecurse() throws {
    let workspace = temporaryWorkspace()
    workspace.container.frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    workspace.openLocalTerminal()
    guard let tab = workspace.activeTab else {
        throw TestFailure(message: "The local terminal did not create a tab")
    }
    // `Workspace.reconnectTab` calls back into `Pane.reconnect`, which must not
    // delegate through `onReconnect` a second time.
    workspace.reconnectTab(id: tab.id)
    try expect(workspace.activeGroup.tabs.count == 1, "Reconnecting must keep the tab")
    tab.pane?.disconnect()
}

@MainActor
func composePaneKeepsDraftsAndSendsInput() async throws {
    try expect(ComposePayload.prepare("echo hi") == "echo hi\r",
               "A draft without a line break must be submitted with Enter")
    try expect(ComposePayload.prepare("echo one\necho two\n") == "echo one\recho two\r",
               "Draft newlines must become Enter submissions")
    try expect(ComposePayload.prepare("echo one\r\necho two\r") == "echo one\recho two\r",
               "CRLF and CR line breaks must normalize to Enter")
    try expect(ComposePayload.prepare("") == "", "An empty draft must stay empty")

    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "skd-native-checks-\(UUID().uuidString)", directoryHint: .isDirectory)
    let workspace = Workspace(connections: ConnectionStore(directory: directory),
                              settings: AppSettings(directory: directory))
    let drafts = workspace.composeDrafts
    drafts.save("conn-1", "echo hi")
    try expect(drafts.load("conn-1") == "echo hi" && drafts.load("conn-2").isEmpty,
               "Drafts must be kept per connection")
    drafts.save("conn-1", "")
    try expect(drafts.load("conn-1").isEmpty, "An empty draft must drop the stored one")

    workspace.settings.composeClearAfterSend = true
    workspace.settings.save()
    try expect(AppSettings(directory: directory).composeClearAfterSend,
               "Clear after send must persist like the localStorage preference")

    try expect(!workspace.sendToActiveTerminal("echo hi"),
               "A workspace without a connected terminal must refuse the draft")
    workspace.openLocalTerminal()
    guard let pane = workspace.activeTab?.pane else {
        throw TestFailure(message: "The local terminal did not create a tab")
    }
    for _ in 0..<200 where workspace.activeTab?.status != .connected {
        try await Task.sleep(for: .milliseconds(10))
    }
    try expect(workspace.activeTab?.status == .connected, "The local terminal did not connect")
    try expect(workspace.sendToActiveTerminal("echo skd-compose-check"),
               "A connected terminal must accept the draft")
    var delivered = false
    for _ in 0..<200 where !delivered {
        delivered = String(decoding: pane.terminal.getBufferAsData(), as: UTF8.self)
            .contains("skd-compose-check")
        if !delivered { try await Task.sleep(for: .milliseconds(10)) }
    }
    try expect(delivered, "The draft did not reach the terminal")
    workspace.closeAll()
}

@MainActor
func connectionsAndSettingsPersist() throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "skd-native-checks-\(UUID().uuidString)", directoryHint: .isDirectory)
    let workspace = Workspace(connections: ConnectionStore(directory: directory),
                              settings: AppSettings(directory: directory))
    let delegate = AppDelegate(workspace: workspace)

    workspace.newConnection()
    try expect(workspace.connectionDialog != nil, "New Connection must open the dialog")
    try expect(!workspace.hasAnyTabs, "New Connection must not create a tab")
    workspace.connectionDialog = nil

    let record = ConnectionRecord(id: "checks-1", name: "Prod", host: "prod.example.com",
                                  port: 2222, username: "root")
    workspace.connections.upsert(record)
    try expect(workspace.connections.connections.count == 1, "The record was not stored")
    try expect(workspace.connections.search("prod").count == 1, "Search must match the host")
    try expect(ConnectionStore(directory: directory).connections.contains { $0.id == record.id },
               "Connections did not round-trip through the store's own file")
    workspace.connections.markConnected(record.id)
    try expect(workspace.connections.recent(limit: 5).first?.id == record.id,
               "Recent connections must follow lastConnected")

    workspace.connect(record)
    try expect(workspace.connectionDialog?.editing?.id == record.id,
               "A connection without stored credentials must open the dialog")
    workspace.connectionDialog = nil

    // Tabs of one connection are numbered inside their group, like
    // `getTabDisplayName`; `addTab` would put the second one on a new page.
    let request = ConnectionRequest(record: record, host: record.host, port: record.port,
                                    username: record.username, authMethod: "password",
                                    password: "", privateKeySource: "path", privateKeyPath: "",
                                    privateKeyContent: "", passphrase: "", compression: true,
                                    keepAlive: true, keepAliveInterval: 60, serverAliveCountMax: 3)
    let first = WorkspaceTab(id: record.id, name: record.name, isLocal: false, host: record.host,
                             username: record.username, status: .pending, pane: Pane(), request: request)
    workspace.addTab(first)
    let second = WorkspaceTab(id: "\(record.id)-dup-1", name: record.name, isLocal: false,
                              host: record.host, username: record.username, status: .pending,
                              pane: Pane(), originalConnectionId: record.id, request: request)
    let group = workspace.activeGroup
    group.tabs.append(second)
    group.activeTabId = second.id
    try expect(workspace.displayName(of: first) == "Prod (1)",
               "Tabs of one connection must be numbered from the first one")
    try expect(workspace.displayName(of: second) == "Prod (2)", "Duplicates must be numbered")

    let items = delegate.buildMenu().items.compactMap(\.submenu).flatMap(\.items)
    func item(_ id: String) throws -> NSMenuItem {
        guard let item = items.first(where: { $0.identifier?.rawValue == id }) else {
            throw TestFailure(message: "Missing menu item \(id)")
        }
        return item
    }
    try expect(delegate.validateMenuItem(try item("save_connection")),
               "Save Connection must be enabled for an SSH tab")
    try expect(delegate.validateMenuItem(try item("clone_tab")),
               "Duplicate Tab must be enabled for an SSH tab")
    try expect(!delegate.validateMenuItem(try item("find")),
               "Find must stay disabled without a live session")

    let settings = AppSettings(directory: directory)
    settings.fontSize = 18
    settings.terminalThemeId = "dracula"
    settings.theme = .light
    settings.bottomPanelVisible = true
    settings.bottomPanelSize = 42
    settings.save()
    let reloaded = AppSettings(directory: directory)
    try expect(reloaded.fontSize == 18 && reloaded.terminalThemeId == "dracula" && reloaded.theme == .light,
               "Settings did not round-trip through the prototype's own container")
    try expect(reloaded.bottomPanelVisible && reloaded.bottomPanelSize == 42,
               "The bottom panel's geometry did not round-trip")
    try expect(Workspace(settings: reloaded).bottomPanelVisible,
               "The workspace must adopt the saved panel visibility")
    try expect(Workspace(settings: reloaded).appearance.theme == .light,
               "The workspace must adopt the saved theme")

    for group in workspace.groups.values {
        for tab in group.tabs { tab.pane?.disconnect() }
    }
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

@MainActor
func workspacePanelsKeepIndependentPreferences() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data(#"{"bottomPanelSize":42}"#.utf8).write(to: directory.appending(path: "settings.json"))
    let workspace = Workspace(connections: ConnectionStore(directory: directory),
                              settings: AppSettings(directory: directory))
    try expect(!workspace.bottomPanelVisible && !workspace.rightPanelVisible &&
               workspace.settings.rightPanelWidth == nil && workspace.settings.bottomPanelSize == 42,
               "Existing settings must keep the bottom size while adopting monitor defaults")

    workspace.bottomPanelVisible = true
    workspace.rightPanelVisible = true
    try expect(!workspace.showsBottomPanel && !workspace.showsPanelShortcuts && !workspace.showsRightPanel,
               "Panels should be hidden without a terminal tab")

    let tab = WorkspaceTab(id: "panel-check", name: "Local", isLocal: true, host: "localhost",
                           username: "", status: .pending, pane: Pane())
    workspace.addTab(tab)
    workspace.zenMode = true
    try expect(!workspace.showsBottomPanel && !workspace.showsPanelShortcuts && workspace.showsRightPanel,
               "Zen should hide the drawer without interrupting monitoring")
    workspace.zenMode = false
    try expect(workspace.showsBottomPanel && workspace.showsRightPanel,
               "Leaving Zen mode should restore the drawer")
    workspace.settings.rightPanelWidth = 310
    workspace.rightPanelVisible = false
    try expect(workspace.showsBottomPanel && !workspace.showsRightPanel,
               "Closing the monitor should leave the file browser visible")
    var reloaded = AppSettings(directory: directory)
    try expect(reloaded.bottomPanelVisible && !reloaded.rightPanelVisible && reloaded.rightPanelWidth == 310,
               "Panel visibility and width must persist after changing the monitor toggle")
    workspace.rightPanelVisible = true
    reloaded = AppSettings(directory: directory)
    try expect(reloaded.rightPanelVisible, "Reopening the monitor must persist")

    try Data(#"{"bottomPanelVisible":true,"bottomPanelSize":0}"#.utf8)
        .write(to: directory.appending(path: "settings.json"))
    let collapsed = AppSettings(directory: directory)
    try expect(!collapsed.bottomPanelVisible && collapsed.bottomPanelSize == 30,
               "A previously collapsed panel must start closed with a usable opening height")
}

@MainActor
func workspaceBottomPanelResizesBelowTerminal() async throws {
    let available: CGFloat = 746
    let sizing = BottomPanelSizing(available: available, savedSize: 30)
    try expect(abs(sizing.height() - 223.8) < 0.01, "Opening the panel must use its saved percentage")
    try expect(abs(sizing.height(translation: -60) - 283.8) < 0.01, "Dragging up must enlarge the bottom panel")
    try expect(sizing.height(translation: -1000) == available, "The panel must stop at the top of the workspace")
    try expect(sizing.height(translation: 1000) == 0, "The panel must collapse at the bottom of the workspace")

    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    defer { try? FileManager.default.removeItem(at: directory) }
    let tab = WorkspaceTab(id: "bottom-panel-check", name: "Local", isLocal: true, host: "localhost",
                           username: "", status: .pending, pane: Pane())
    workspace.addTab(tab)
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
    window.isMovableByWindowBackground = true
    window.installContent(WorkspaceChrome(workspace: workspace))
    let content = try unwrap(window.contentView, "The workspace did not install its content")

    func expectTerminalFrame(bottom: CGFloat) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            content.layoutSubtreeIfNeeded()
            let frame = workspace.container.convert(workspace.container.bounds, to: content)
            if abs(frame.minY - bottom) < 1, abs(frame.maxY - available) < 1 { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        let frame = workspace.container.convert(workspace.container.bounds, to: content)
        throw TestFailure(message: "Expected terminal to span \(bottom)...\(available) above the bottom edge, got \(frame)")
    }

    func divider(_ offset: CGFloat) -> NSView? {
        content.layoutSubtreeIfNeeded()
        let terminal = workspace.container.convert(workspace.container.bounds, to: nil)
        return content.hitTest(content.convert(NSPoint(x: terminal.midX, y: terminal.minY + offset), from: nil))
    }

    func dragDivider(from height: CGFloat, by distance: CGFloat, closes: Bool = false) async throws {
        let terminal = workspace.container.convert(workspace.container.bounds, to: nil)
        let start = NSPoint(x: terminal.midX, y: terminal.minY - 0.5)
        let end = NSPoint(x: start.x, y: start.y + distance)
        let handle = try unwrap(content.hitTest(content.convert(start, from: nil)), "The divider did not hit a view")
        try expect(handle.identifier?.rawValue == "skd-bottom-panel-divider", "The divider must hit the native resize handle")
        try expect(!handle.mouseDownCanMoveWindow, "The divider's mouse press must never start a window drag")
        let initialWindowFrame = window.frame
        let initialPercent = workspace.settings.bottomPanelSize
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try unwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil,
                                         eventNumber: 0, clickCount: 1, pressure: 1),
                       "Could not create divider mouse event")
        }

        handle.mouseDown(with: try event(.leftMouseDown, at: start))
        handle.mouseDragged(with: try event(.leftMouseDragged, at: end))
        let draggedBottom = max(0, height + distance)
        try await expectTerminalFrame(bottom: draggedBottom)
        try expect(workspace.bottomPanelVisible, "The divider must stay visible until the mouse is released")
        try expect(workspace.settings.bottomPanelSize == initialPercent, "The height must be saved on release")
        handle.mouseUp(with: try event(.leftMouseUp, at: end))
        try await expectTerminalFrame(bottom: closes ? 42 : draggedBottom)
        try expect(window.frame == initialWindowFrame, "Dragging the divider should leave the window frame in place")
    }

    try expect(workspace.showsPanelShortcuts && !workspace.showsBottomPanel,
               "A new terminal should expose only the compact shortcuts")
    try await expectTerminalFrame(bottom: 42)
    workspace.zenMode = true
    try await expectTerminalFrame(bottom: 0)
    workspace.zenMode = false
    try await expectTerminalFrame(bottom: 42)
    workspace.bottomPanelVisible = true
    let initialHeight = sizing.height()
    try await expectTerminalFrame(bottom: initialHeight)
    try expect(divider(4)?.identifier?.rawValue == "skd-bottom-panel-divider",
               "The hit area must reach into the terminal above the divider")
    try expect(divider(-4)?.identifier?.rawValue == "skd-bottom-panel-divider",
               "The hit area must reach into the panel below the divider")
    try await dragDivider(from: initialHeight, by: 60)
    let expandedHeight = initialHeight + 60
    let reloaded = BottomPanelSizing(available: available, savedSize: AppSettings(directory: directory).bottomPanelSize)
    try expect(abs(reloaded.height() - expandedHeight) < 0.01, "The dragged height must round-trip through settings")
    let lastOpenPercent = workspace.settings.bottomPanelSize
    try await dragDivider(from: expandedHeight, by: -expandedHeight - 8, closes: true)
    try expect(!workspace.bottomPanelVisible && !workspace.showsBottomPanel && workspace.showsPanelShortcuts,
               "Dragging to the bottom must turn off the toolbar toggle and remove the panel")
    let closed = AppSettings(directory: directory)
    try expect(!closed.bottomPanelVisible && closed.bottomPanelSize == lastOpenPercent,
               "Closing by dragging must save visibility and keep the previous open height")

    workspace.bottomPanelVisible.toggle()
    try await expectTerminalFrame(bottom: expandedHeight)
    workspace.bottomPanelTab = .compose
    try await dragDivider(from: expandedHeight, by: 12 - expandedHeight)
    try await dragDivider(from: 12, by: available - 12)
    try expect(AppSettings(directory: directory).bottomPanelSize == 100, "The fully expanded height must persist")
    try await dragDivider(from: available, by: -30)
    try expect(workspace.activePane === tab.pane, "Resizing and toggling the panel must preserve the terminal")
}

@MainActor
func composeOpensWithFocusAndReleasesItToTheTerminal() async throws {
    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
        workspace.closeAll()
        try? FileManager.default.removeItem(at: directory)
    }
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
    window.workspace = workspace
    window.installContent(WorkspaceChrome(workspace: workspace))
    workspace.openLocalTerminal(initialDirectory: directory.path)

    func waitFor(_ message: String, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw TestFailure(message: message)
    }
    try await waitFor("No local shell") { workspace.activeTab?.status == .connected }
    try expect(workspace.showsPanelShortcuts && !workspace.fileBrowser.isAttached,
               "Showing shortcuts must not open the file browser")
    workspace.bottomPanelTab = .compose
    workspace.bottomPanelVisible = true
    try await waitFor("Opening Compose should focus the editor") { window.firstResponder is NSTextView }
    workspace.bottomPanelVisible = false
    try await waitFor("Collapsing Compose should return focus to the shell") {
        window.firstResponder === workspace.activePane?.terminal
    }
    workspace.bottomPanelVisible = true
    try await waitFor("Reopening Compose should restore editor focus") { window.firstResponder is NSTextView }
    workspace.split(right: true)
    try await waitFor("A split should take focus even with Compose open") {
        workspace.activeTab?.status == .connected && window.firstResponder === workspace.activePane?.terminal
    }
}

@MainActor
func workspaceFileToolbarAdaptsToWidth() async throws {
    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    defer {
        workspace.activePane?.disconnect()
        try? FileManager.default.removeItem(at: directory)
    }
    workspace.bottomPanelVisible = true
    workspace.settings.sidebarWidth = 240
    workspace.settings.rightPanelWidth = 300
    workspace.openLocalTerminal(initialDirectory: directory.path)
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 640),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
    window.installContent(WorkspaceChrome(workspace: workspace))
    let content = try unwrap(window.contentView, "Missing file browser host")

    func tableScrollView(in view: NSView) -> NSScrollView? {
        if let table = view as? NSTableView { return table.enclosingScrollView }
        for child in view.subviews {
            if let scrollView = tableScrollView(in: child) { return scrollView }
        }
        return nil
    }

    // The shared column header sits above the scrolling list, below the 42 pt tabs.
    func expectBar(height: CGFloat) async throws {
        var actual: CGFloat?
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            content.layoutSubtreeIfNeeded()
            if let table = tableScrollView(in: content) {
                let terminal = workspace.container.convert(workspace.container.bounds, to: content)
                let files = table.convert(table.bounds, to: content)
                let gap = terminal.minY - files.maxY
                if abs(gap - height) < 1 && abs(files.width - terminal.width) < 2 { return }
                actual = gap
            }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw TestFailure(message: "Expected a \(height) pt file toolbar, measured \(String(describing: actual))")
    }

    try await expectBar(height: 42 + 28)
    let pane = workspace.activePane
    workspace.rightPanelVisible = true
    try await expectBar(height: 42 + 32 + 28)
    workspace.rightPanelVisible = false
    try await expectBar(height: 42 + 28)
    try expect(workspace.activePane === pane, "Adapting file controls must preserve the terminal")
}

@MainActor
func workspaceSidebarResizesAndPersists() async throws {
    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    defer { try? FileManager.default.removeItem(at: directory) }
    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
    window.isMovableByWindowBackground = true
    window.installContent(WorkspaceChrome(workspace: workspace))
    let content = try unwrap(window.contentView, "The workspace did not install its content")

    func dividerPoint(offset: CGFloat = -2) -> NSPoint {
        content.layoutSubtreeIfNeeded()
        let container = workspace.container.convert(workspace.container.bounds, to: nil)
        return NSPoint(x: container.minX + offset, y: container.midY)
    }

    func divider(at offset: CGFloat) -> NSView? {
        content.hitTest(content.convert(dividerPoint(offset: offset), from: nil))
    }

    func sidebarWidth() -> CGFloat? {
        guard let hit = divider(at: -2), hit.identifier?.rawValue == "skd-sidebar-divider" else { return nil }
        return hit.convert(hit.bounds, to: content).maxX
    }

    func expectWidth(_ expected: CGFloat) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        var last: CGFloat?
        repeat {
            last = sidebarWidth()
            if let last, abs(last - expected) < 1 { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw TestFailure(message: "Expected the sidebar to be \(expected) wide, got \(String(describing: last))")
    }

    func dragDivider(by distance: CGFloat, to width: CGFloat) async throws {
        let handle = try unwrap(divider(at: -2), "The sidebar divider did not hit a view")
        try expect(handle.identifier?.rawValue == "skd-sidebar-divider",
                   "The divider must hit the native resize handle")
        try expect(!handle.mouseDownCanMoveWindow, "The divider's mouse press must never start a window drag")
        let frame = handle.convert(handle.bounds, to: nil)
        let start = NSPoint(x: frame.midX, y: frame.midY)
        let end = NSPoint(x: start.x + distance, y: start.y)
        let initialWindowFrame = window.frame
        let savedBefore = workspace.settings.sidebarWidth
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try unwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil,
                                         eventNumber: 0, clickCount: 1, pressure: 1),
                       "Could not create sidebar mouse event")
        }

        handle.mouseDown(with: try event(.leftMouseDown, at: start))
        handle.mouseDragged(with: try event(.leftMouseDragged, at: end))
        try await expectWidth(width)
        try expect(workspace.settings.sidebarWidth == savedBefore, "The width must be saved on release")
        handle.mouseUp(with: try event(.leftMouseUp, at: end))
        try await expectWidth(width)
        try expect(window.frame == initialWindowFrame, "Dragging the divider should leave the window frame in place")
    }

    let initialWidth = content.bounds.width * 0.18
    try await expectWidth(initialWidth)
    content.layoutSubtreeIfNeeded()
    let contentEdge = workspace.container.convert(workspace.container.bounds, to: content).minX
    try expect(abs(contentEdge - initialWidth) < 1,
               "The divider must not take layout width away from the workspace")
    try expect(divider(at: -6)?.identifier?.rawValue == "skd-sidebar-divider",
               "The hit area must cover the sidebar's last 8pt, without reaching into the terminal")
    try expect(divider(at: 2)?.identifier?.rawValue != "skd-sidebar-divider",
               "The hit area must not take presses from the terminal's left edge")
    try await dragDivider(by: 60, to: initialWidth + 60)
    try expect(AppSettings(directory: directory).sidebarWidth == Double(initialWidth + 60),
               "The dragged width must round-trip through settings")

    try await dragDivider(by: 1000, to: 360)
    try expect(AppSettings(directory: directory).sidebarWidth == 360, "The sidebar must stop at its maximum width")
    try await dragDivider(by: -1000, to: 200)
    try expect(AppSettings(directory: directory).sidebarWidth == 200, "The sidebar must stop at its minimum width")

    workspace.sidebarVisible = false
    workspace.sidebarVisible = true
    try await expectWidth(200)

    try Data(#"{"sidebarWidth":9999}"#.utf8).write(to: directory.appending(path: "settings.json"))
    try expect(AppSettings(directory: directory).sidebarWidth == 360,
               "A stored width outside the range must clamp on load")
    try expect(AppSettings(directory: directory).rightPanelWidth == nil,
               "The sidebar width must not disturb the right panel's own geometry")
}

@MainActor
func draggingForegroundTerminalSplitsWithPreviousPage() async throws {
    let workspace = temporaryWorkspace()
    let frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    let window = WorkspaceWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.workspace = workspace
    workspace.container.frame = frame
    window.contentView?.addSubview(workspace.container)
    defer { workspace.closeAll() }

    func drag(_ zone: TabDropZone, cancel: Bool = false) throws {
        let group = workspace.activeGroup
        let id = try unwrap(group.activeTabId, "Missing drag source")
        workspace.container.layoutSubtreeIfNeeded()
        let bounds = group.surface.bounds
        let point = CGPoint(x: zone == .right ? bounds.maxX - 5 : bounds.midX, y: bounds.midY)
        workspace.beginTabDrag(TabDragPayload(groupId: group.id, tabId: id))
        if cancel { _ = workspace.cancelTabDrag() }
        workspace.dropDraggedTab(at: group.surface.convert(point, to: nil))
    }

    workspace.openLocalTerminal()
    let first = workspace.activeGroup
    try drag(.right)
    try expect(workspace.groups.count == 1, "A lone tab must not create an empty split")
    workspace.openLocalTerminal()
    let second = workspace.activeGroup
    workspace.openLocalTerminal()
    let third = workspace.activeGroup
    workspace.activatePage(workspace.pages[0].id)
    let moved = try unwrap(first.activeTab?.pane, "Missing terminal to move")
    let deadline = ContinuousClock.now + .seconds(5)
    while first.activeTab?.status != .connected && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    workspace.focus(groupId: first.id)
    try drag(.center)
    try drag(.right, cancel: true)
    try expect(workspace.pages.count == 3 && workspace.activeGroup === first,
               "A center drop or cancellation must not change pages")
    try drag(.right)
    workspace.container.layoutSubtreeIfNeeded()
    try expect(workspace.pages.count == 2 && workspace.groups[second.id] === second
               && workspace.activePage.grid.leafIds == [third.id, workspace.activeGroup.id],
               "The active tab should split beside the previously viewed terminal")
    try expect(workspace.activePane === moved && window.firstResponder === moved.terminal
               && moved.terminal.isDescendant(of: workspace.activeGroup.surface)
               && third.activeTab?.pane?.terminal.isDescendant(of: third.surface) == true,
               "Both live terminals must stay attached and the dragged one must have focus")
    try expect(workspace.sendToActiveTerminal("printf 'split-%s\\n' ready"), "Moved shell rejected input")
    let outputDeadline = ContinuousClock.now + .seconds(5)
    while !String(decoding: moved.terminal.getBufferAsData(), as: UTF8.self).contains("split-ready") {
        guard ContinuousClock.now < outputDeadline else { throw TestFailure(message: "Moved shell did not respond") }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor
func tabMovesAndBulkCloseKeepSessions() throws {
    let pane = CGRect(x: 0, y: 0, width: 200, height: 100)
    try expect(TabDropZone(point: CGPoint(x: 100, y: 50), in: pane) == .center,
               "The middle of a pane must merge")
    try expect(TabDropZone(point: CGPoint(x: 100, y: 95), in: pane) == .up
               && TabDropZone(point: CGPoint(x: 100, y: 5), in: pane) == .down,
               "The top and bottom quarters must split")
    try expect(TabDropZone(point: CGPoint(x: 10, y: 50), in: pane) == .left
               && TabDropZone(point: CGPoint(x: 190, y: 50), in: pane) == .right,
               "The left and right quarters must split")
    try expect(TabDropZone(point: CGPoint(x: 10, y: 95), in: pane) == .up,
               "A vertical edge must win over a horizontal one")
    try expect(TabDropZone.up.highlight(in: pane) == CGRect(x: 0, y: 50, width: 200, height: 50),
               "The preview must cover the half pane the drop would create")

    let workspace = temporaryWorkspace()
    workspace.container.frame = CGRect(x: 0, y: 0, width: 960, height: 600)
    workspace.openLocalTerminal()
    let group = workspace.activeGroup.id
    workspace.duplicateActiveTab()
    workspace.duplicateActiveTab()
    let ids = workspace.activeGroup.tabs.map(\.id)
    try expect(ids.count == 3, "Duplicating twice must leave three tabs in one group")

    let surface = try unwrap(workspace.groups[group]?.surface, "The group must own a surface")
    workspace.container.layoutSubtreeIfNeeded()
    try expect(surface.subviews.count == 2, "A pane must host its content and the drop preview")
    try expect(surface.subviews[0].frame == surface.bounds,
               "All tabs belong to the titlebar, leaving the full pane for its content")

    workspace.reorderTab(groupId: group, from: 2, to: 0)
    try expect(workspace.activeGroup.tabs.map(\.id) == [ids[2], ids[0], ids[1]],
               "REORDER_TAB must move the tab and keep the active one")
    try expect(workspace.activeGroup.activeTabId == ids[2], "Reordering must not change the active tab")
    workspace.reorderTab(groupId: group, from: 0, to: 0)
    try expect(workspace.activeGroup.tabs.map(\.id) == [ids[2], ids[0], ids[1]],
               "A reorder onto the same index must change nothing")

    workspace.activateTab(groupId: group, tabId: ids[0])
    try expect(workspace.activeGroup.activeTabId == ids[0], "ACTIVATE_TAB must select the tab")

    workspace.closeTabs(groupId: group, keeping: { $0 >= 1 })
    try expect(workspace.activeGroup.tabs.map(\.id) == [ids[0], ids[1]],
               "Close to left must drop the tabs before the pivot")
    workspace.closeTabs(groupId: group, keeping: { $0 <= 0 })
    try expect(workspace.activeGroup.tabs.map(\.id) == [ids[0]],
               "Close to right must drop the tabs after the pivot")
    workspace.closeOtherTabs(groupId: group, tabId: ids[0])
    try expect(workspace.activeGroup.tabs.map(\.id) == [ids[0]], "Close others must keep the pivot")

    // A second pane on the same page takes the tab that leaves the first one.
    workspace.split(right: true)
    let rightGroup = workspace.activeGroup.id
    let rightTab = try unwrap(workspace.activeTab?.id, "The split must open a session in the new pane")
    try expect(workspace.activePage.grid.leafIds == [group, rightGroup], "The split must add a pane")
    try expect(workspace.groups[rightGroup]?.surface.subviews.count == 2,
               "A split pane must not add a second tab bar")

    let terminalHost = surface.subviews[0]
    workspace.moveTab(groupId: group, tabId: ids[0], toGroup: rightGroup, index: 0)
    try expect(workspace.groups[rightGroup]?.tabs.map(\.id) == [ids[0], rightTab],
               "MOVE_TAB must insert at the requested index")
    try expect(workspace.groups[rightGroup]?.activeTabId == ids[0], "The moved tab must become active")
    try expect(workspace.groups[rightGroup]?.surface.subviews[0] === terminalHost,
               "Moving a tab must preserve its live terminal host")
    try expect(workspace.groups[group] == nil, "An emptied source group must collapse")
    try expect(workspace.activePage.grid.leafIds == [rightGroup], "The split must collapse with its empty pane")

    // An edge drop on another pane splits that pane instead.
    workspace.split(right: true)
    let thirdGroup = workspace.activeGroup.id
    let thirdTab = try unwrap(workspace.activeTab?.id, "The second split must open a session")
    let rightSurface = try unwrap(workspace.groups[rightGroup]?.surface, "Missing target pane")
    let thirdSurface = try unwrap(workspace.groups[thirdGroup]?.surface, "Missing source pane")
    workspace.container.layoutSubtreeIfNeeded()
    workspace.beginTabDrag(TabDragPayload(groupId: thirdGroup, tabId: thirdTab))
    workspace.dropDraggedTab(at: thirdSurface.convert(CGPoint(x: 5, y: thirdSurface.bounds.midY), to: nil))
    try expect(workspace.activePage.grid.leafIds == [rightGroup, thirdGroup]
               && workspace.groups[thirdGroup]?.activeTabId == thirdTab,
               "Dropping a pane's only tab on its own edge must not leave a blank pane")
    let leftEdge = rightSurface.convert(CGPoint(x: 5, y: rightSurface.bounds.midY), to: nil)
    workspace.beginTabDrag(TabDragPayload(groupId: thirdGroup, tabId: thirdTab))
    try expect(workspace.cancelTabDrag(), "An active drag must be cancellable")
    workspace.dropDraggedTab(at: leftEdge)
    try expect(workspace.groups[thirdGroup]?.activeTabId == thirdTab, "A cancelled drag must leave the source intact")
    workspace.beginTabDrag(TabDragPayload(groupId: thirdGroup, tabId: thirdTab))
    workspace.dropDraggedTab(at: leftEdge)
    let newGroup = workspace.activeGroup.id
    try expect(newGroup != rightGroup && newGroup != thirdGroup, "The edge drop must create a group")
    try expect(workspace.activePage.grid.leafIds == [newGroup, rightGroup],
               "A drop on the left edge must place the new pane first")
    try expect(workspace.groups[thirdGroup] == nil, "The emptied source pane must collapse")
    try expect(workspace.activeGroup.tabs.map(\.id) == [thirdTab], "The dropped tab must land in the new pane")

    for group in workspace.groups.values {
        for tab in group.tabs { tab.pane?.disconnect() }
    }
}
