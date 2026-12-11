import AppKit
import SKDNative

@MainActor
func terminalContextMenuCopiesWebLinks() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer {
        pasteboard.releaseGlobally()
        ToastCenter.shared.dismiss(id: "terminal-link-copied")
    }
    let pane = Pane(terminalPasteboard: pasteboard)
    let terminal = pane.terminal
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 240),
                          styleMask: [.titled], backing: .buffered, defer: false)
    let content = try unwrap(window.contentView, "Terminal test window has no content view")
    terminal.frame = content.bounds
    content.addSubview(terminal)

    let plain = "https://example.test/docs?token=a%2Bb#start"
    let target = "http://127.0.0.1:8080/auth?state=abc#done"
    let explicit = "\u{1b}]8;id=test;\(target)\u{7}Open documentation\u{1b}]8;;\u{7}"
    let file = "\u{1b}]8;;file:///etc/hosts\u{7}Local file\u{1b}]8;;\u{7}"
    terminal.feed(text: [plain, explicit, "Ordinary text", file].joined(separator: "\r\n"))

    func menu(at row: Int) throws -> NSMenu {
        let cellHeight = terminal.getOptimalFrameSize().height / CGFloat(terminal.terminalDimensions.rows)
        let y = terminal.bounds.maxY - (CGFloat(row) + 0.5) * cellHeight
        let point = terminal.convert(NSPoint(x: 2, y: y), to: nil)
        let event = try unwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                                                  timestamp: 0, windowNumber: window.windowNumber,
                                                  context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
                               "Could not create terminal context menu event")
        return try unwrap(terminal.menu(for: event), "The terminal did not build a context menu")
    }

    let plainMenu = try menu(at: 0)
    let explicitMenu = try menu(at: 1)
    try expect(plainMenu.items.first?.title == "Copy Link" && explicitMenu.items.first?.title == "Copy Link",
               "Right-clicking either type of web link must show Copy Link without prior hover")
    try expect(!terminal.selectionActive && plainMenu.items.first?.isEnabled == true,
               "Copy Link must work without a selection")
    for row in [2, 3] {
        let otherMenu = try menu(at: row)
        try expect(otherMenu.item(withTitle: "Copy Link") == nil, "Non-web targets must show the standard menu")
    }

    plainMenu.performActionForItem(at: 0)
    try expect(pasteboard.string(forType: .string) == plain, "Copy Link must preserve the clicked URL verbatim")
    explicitMenu.performActionForItem(at: 0)
    try expect(pasteboard.string(forType: .string) == target, "Copy Link must copy the OSC 8 target URL")

    terminal.feed(text: String(repeating: "\r\n", count: terminal.terminalDimensions.rows + 1))
    try expect(terminal.canScroll, "The sample link must reach scrollback")
    terminal.scrollTo(row: 0)
    let scrollbackMenu = try menu(at: 0)
    try expect(scrollbackMenu.items.first?.title == "Copy Link", "Copy Link must also appear in scrollback")
    scrollbackMenu.performActionForItem(at: 0)
    try expect(pasteboard.string(forType: .string) == plain, "Copy Link must resolve the scrolled row")
}

@MainActor
func terminalOutputCopiesToThePasteboard() async throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let pane = Pane(terminalPasteboard: pasteboard)
    pasteboard.clearContents()
    try expect(pasteboard.setString("previous contents", forType: .string),
               "Could not seed the test pasteboard")

    // The extra OSC marks the end of parser callbacks. Hop to the main queue
    // after observing it, where callbacks sent the preceding pasteboard writes.
    func feedAndDrain(_ chunks: [String]) async throws {
        let (events, completion) = AsyncStream<Void>.makeStream()
        let marker = pane.terminal.observeOscEvents(codes: [999]) { _ in
            DispatchQueue.main.async { completion.yield(()) }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(2))
            completion.finish()
        }
        defer {
            timeout.cancel()
            marker.cancel()
            completion.finish()
        }
        for chunk in chunks { pane.terminal.feed(text: chunk) }
        pane.terminal.feed(text: "\u{1b}]999;done\u{7}")
        var iterator = events.makeAsyncIterator()
        let delivered = await iterator.next()
        try expect(delivered != nil, "OSC events did not finish processing")
    }

    let text = "Codex response\n远端复制 🦀"
    let payload = Data(text.utf8).base64EncodedString()
    for selection in ["c", "", "p", "s", "pc"] {
        try await feedAndDrain(["\u{1b}]52;\(selection);", payload, "\u{1b}\\"])
        try expect(pasteboard.string(forType: .string) == text,
                   "OSC 52 must copy the UTF-8 text for target \(selection.debugDescription)")
        pasteboard.clearContents()
    }

    try await feedAndDrain(["\u{1b}]52;c;\(payload)\u{7}"])
    try expect(pasteboard.string(forType: .string) == text, "OSC 52 must also accept the BEL terminator")
    let changeCount = pasteboard.changeCount
    try await feedAndDrain(["\u{1b}]52;0;Yw==\u{7}\u{1b}]52;c;?\u{7}",
                            "\u{1b}]52;c;_invalid_\u{7}\u{1b}]52;c;/w==\u{7}"])
    try expect(pasteboard.changeCount == changeCount && pasteboard.string(forType: .string) == text,
               "Cut buffers, read requests and malformed payloads must leave the pasteboard alone")

    try await feedAndDrain(["\u{1b}]52;c;\u{7}"])
    try expect(pasteboard.string(forType: .string) == "",
               "An empty OSC 52 write must replace existing text")
}
