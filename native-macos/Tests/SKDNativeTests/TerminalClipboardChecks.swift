import AppKit
import SKDNative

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
