import AppKit
import QuartzCore
import SwiftTerm
import UniformTypeIdentifiers

/// The AppKit hardware key code for F3.
private let f3KeyCode: UInt16 = 99

/// The terminal of `Pane`: `TerminalView` with the right-click menu of
/// `terminal-context-menu.tsx`, and the F3 / ⇧F3 repeat that `pty-terminal.tsx`
/// routes through xterm's custom key handler.
///
/// The menu is rebuilt on every right-click so that the titles, hints and
/// enablement read the live selection and search state. It registers no key
/// equivalent: the shortcuts the original shows are display-only text, and a
/// real equivalent in a contextual menu would swallow the terminal's own
/// input while the menu is open. The app's Edit menu already owns ⌘C, ⌘V and
/// ⌘A.
@MainActor
package final class TerminalContextMenuView: TerminalView {
    /// The pane that owns this terminal; every item acts on it.
    weak var pane: Pane?

    private var menuTarget: TerminalMenuTarget?
    private var captureContextLink: ((String) -> Void)?
    private var keyMonitor: Any?
    private var interactiveResizing = false
    private var resizedDuringLiveResize = false

    // The workspace allows background dragging. Let SwiftTerm handle presses on terminal text.
    package override var mouseDownCanMoveWindow: Bool { false }

    // Report panel/split divider drags as live resizes so SwiftTerm coalesces
    // reflows via `queueSizeChange` instead of running `Buffer.reflow` on every drag step.
    package override var inLiveResize: Bool { super.inLiveResize || interactiveResizing }

    // SwiftTerm inserts a full-size Metal surface above the terminal text.
    // Leave the scrollbar and all other controls to AppKit.
    package override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if isUsingMetalRenderer, hit?.superview === self, hit?.layer is CAMetalLayer { return self }
        return hit
    }

    // Pin terminal layer contents to top-left so Core Animation never stretches
    // the previous frame vertically while waiting for a resized redraw.
    private func anchorLayerContents() {
        layerContentsPlacement = .topLeft
        for subview in subviews {
            anchorMetalSurface(subview)
        }
    }

    private func anchorMetalSurface(_ view: NSView) {
        guard view.layer is CAMetalLayer else { return }
        view.layerContentsPlacement = .topLeft
        view.layer?.contentsGravity = .topLeft
        view.clipsToBounds = true
    }

    package override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        anchorMetalSurface(subview)
    }

    package override func setFrameSize(_ newSize: NSSize) {
        let sizeChanged = frame.size != newSize
        if sizeChanged && inLiveResize {
            resizedDuringLiveResize = true
        }
        super.setFrameSize(newSize)
    }

    package override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        commitPendingLiveResize()
    }

    func setInteractiveResizing(_ active: Bool) {
        guard interactiveResizing != active else { return }
        interactiveResizing = active
        if !active {
            commitPendingLiveResize()
        }
    }

    private func commitPendingLiveResize() {
        guard !inLiveResize else { return }
        if resizedDuringLiveResize {
            resizedDuringLiveResize = false
            if frame.width > 0 && frame.height > 0 {
                // Commit the final grid synchronously once dragging stops.
                super.setFrameSize(frame.size)
            }
        }
        pane?.flushPendingResize()
    }

    // MARK: - Rendering

    weak var rendererSettings: AppSettings?
    private var metalFailed = false
    private var closing = false

    /// Detached tabs read the latest preference when they rejoin the window.
    package func applyRenderer(
        retryIfBusy: Bool = true,
        using switchMetal: @MainActor (TerminalView, Bool) throws -> Void = { try $0.setUseMetal($1) }
    ) {
        guard !closing, window != nil, let renderer = rendererSettings?.terminalRenderer else { return }
        let enable = renderer == .metal
        if !enable { metalFailed = false }
        guard enable != isUsingMetalRenderer, !metalFailed else { return }
        do {
            try switchMetal(self, enable)
            anchorLayerContents()
        } catch MetalError.rendererBusy where !enable && retryIfBusy {
            // A teardown timeout leaves Metal active. Recheck the saved
            // preference after a pause in case the user has changed it.
            Task { @MainActor [weak self] in
                try await Task.sleep(for: .seconds(1))
                self?.applyRenderer(retryIfBusy: false)
            }
        } catch {
            // An initialization error leaves Core Graphics intact. A busy
            // renderer, on the other hand, stays on Metal until it can stop.
            metalFailed = enable
            NSLog("skd: terminal renderer %@ failed: %@", renderer.rawValue, String(describing: error))
            let message = isUsingMetalRenderer
                ? "Metal is busy. Switch tabs and return to retry Core Graphics."
                : "Metal could not start. This terminal is using Core Graphics."
            Task { @MainActor in
                ToastCenter.shared.warning("Terminal Renderer", description: message, id: "terminal-renderer")
            }
        }
    }

    /// Only permanent tab closure owns teardown. Keep the view alive until
    /// SwiftTerm can release any in-flight GPU work.
    func closeRenderer() {
        guard !closing else { return }
        closing = true
        guard !updateUiClosed() else { return }
        Task { @MainActor in
            // Each SwiftTerm timeout can block for five seconds. Back off
            // if the device remains unresponsive.
            var delay = Duration.seconds(1)
            repeat {
                try await Task.sleep(for: delay)
                delay = min(delay * 2, .seconds(60))
            } while !self.updateUiClosed()
        }
    }

    // MARK: - Menu

    package override func menu(for event: NSEvent) -> NSMenu? {
        guard let pane else { return super.menu(for: event) }
        let target = menuTarget ?? makeMenuTarget()
        let hasSelection = selectionActive

        let menu = NSMenu(title: "Terminal")
        // Otherwise AppKit computes enablement through `validateUserInterfaceItem`,
        // which rejects every selector the view does not know itself.
        menu.autoenablesItems = false

        if let link = webLink(for: event) {
            let copyLink = item("Copy Link", .copy,
                                action: #selector(TerminalMenuTarget.copyLink(_:)), target: target)
            copyLink.representedObject = link
            menu.addItem(copyLink)
            menu.addItem(.separator())
        }

        menu.addItem(item("Copy", .copy,
                          hint: hasSelection ? "⌘+C" : "⌥ & drag",
                          enabled: hasSelection,
                          toolTip: hasSelection ? nil : "Hold ⌥ and drag to select",
                          action: #selector(TerminalMenuTarget.copySelection(_:)), target: target))
        menu.addItem(item("Paste", .clipboard, hint: "⌘+V",
                          action: #selector(TerminalMenuTarget.pasteClipboard(_:)), target: target))

        menu.addItem(.separator())

        menu.addItem(item("Search", .search, hint: "⌘+F",
                          action: #selector(TerminalMenuTarget.showSearch(_:)), target: target))
        if pane.searchVisible {
            menu.addItem(item("Find Next", .search, hint: "F3",
                              action: #selector(TerminalMenuTarget.repeatFindNext(_:)), target: target))
            menu.addItem(item("Find Previous", .search, hint: "⇧F3",
                              action: #selector(TerminalMenuTarget.repeatFindPrevious(_:)), target: target))
        }

        menu.addItem(.separator())

        menu.addItem(item("Clear Terminal", .trash,
                          action: #selector(TerminalMenuTarget.clearTerminal(_:)), target: target))
        menu.addItem(item("Clear Scrollback", .trash,
                          action: #selector(TerminalMenuTarget.clearScrollbackBuffer(_:)), target: target))

        menu.addItem(.separator())

        menu.addItem(item("Select All", .fileText, hint: "⌘+A",
                          action: #selector(TerminalMenuTarget.selectAllBuffer(_:)), target: target))
        menu.addItem(item("Save Output to File", .fileText,
                          action: #selector(TerminalMenuTarget.saveOutputToFile(_:)), target: target))

        menu.addItem(.separator())

        menu.addItem(item("Reconnect", .refresh,
                          action: #selector(TerminalMenuTarget.reconnectSession(_:)), target: target))
        return menu
    }

    private func webLink(for event: NSEvent) -> String? {
        var link: String?
        captureContextLink = { link = $0 }
        defer { captureContextLink = nil }
        // SwiftTerm's macOS cursor lookup resolves the link at the event location.
        super.cursorUpdate(with: event)
        return link
    }

    package override func pointerShowsHand(overLink link: String, isExplicit: Bool) -> Bool {
        let allowed = super.pointerShowsHand(overLink: link, isExplicit: isExplicit)
        if let captureContextLink, allowed, isTerminalWebLink(link) {
            captureContextLink(link)
        }
        return allowed
    }

    private func makeMenuTarget() -> TerminalMenuTarget {
        let target = TerminalMenuTarget(view: self)
        menuTarget = target
        return target
    }

    private func item(_ title: String, _ icon: ChromeIcon, hint: String? = nil,
                      enabled: Bool = true, toolTip: String? = nil,
                      action: Selector, target: TerminalMenuTarget) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = target
        item.image = icon.menuImage(size: 16)
        item.isEnabled = enabled
        item.toolTip = toolTip
        if let hint { item.attributedTitle = Self.menuTitle(title, hint: hint) }
        return item
    }

    /// The title with the shortcut on the right, the way `ContextMenuShortcut`
    /// renders it. An attributed title leaves `keyEquivalent` empty, so nothing
    /// here can take a keystroke away from the terminal.
    private static func menuTitle(_ title: String, hint: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .right, location: 200, options: [:])]
        let text = NSMutableAttributedString(string: "\(title)\t\(hint)", attributes: [
            .font: NSFont.menuFont(ofSize: 0),  // typography:exempt 0 means the system menu font
            .paragraphStyle: paragraph,
        ])
        text.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor,
                          range: NSRange(location: title.utf16.count + 1, length: hint.utf16.count))
        return text
    }

    // MARK: - F3 / ⇧F3

    /// SwiftTerm declares `keyDown` and `performKeyEquivalent` as `public
    /// override`, so a host in another module cannot override them. A local
    /// monitor that acts only while this view is the first responder takes
    /// their place, and `viewDidMoveToWindow` keeps it tied to the window.
    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        anchorLayerContents()
        applyRenderer()
        registerForDraggedTypes([.fileURL])
        if window == nil {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
                self.keyMonitor = nil
            }
        } else if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.keyCode == f3KeyCode,
                      let window = self.window, event.window === window, window.isKeyWindow,
                      window.firstResponder === self else { return event }
                if event.modifierFlags.contains(.shift) {
                    self.pane?.findPrevious(query: "", caseSensitive: false, regex: false)
                } else {
                    self.pane?.findNext(query: "", caseSensitive: false, regex: false)
                }
                return nil
            }
        }
    }

    // MARK: - OS file drops

    /// Highlights the pane during a Finder drag. Only a live session accepts paths.
    private func accepts(_ sender: any NSDraggingInfo) -> Bool {
        pane?.connected == true
            && sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self],
                                                       options: [.urlReadingFileURLsOnly: true])
    }

    package override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let operation: NSDragOperation = accepts(sender) ? .copy : []
        pane?.isFileDragOver = operation != []
        return operation
    }

    package override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        accepts(sender) ? .copy : []
    }

    package override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        pane?.isFileDragOver = false
    }

    package override func draggingEnded(_ sender: (any NSDraggingInfo)?) {
        pane?.isFileDragOver = false
    }

    package override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        accepts(sender)
    }

    package override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        pane?.isFileDragOver = false
        guard accepts(sender),
              let urls = sender.draggingPasteboard.readObjects(
                  forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [NSURL]
        else { return false }
        let paths = urls.compactMap(\.path)
        guard !paths.isEmpty else { return false }
        pane?.insertDroppedPaths(paths)
        return true
    }
}

/// The menu items act on the terminal and the pane they were built for. The
/// view keeps one target alive for as long as it lives, because `NSMenuItem`
/// does not retain its target.
@MainActor
private final class TerminalMenuTarget: NSObject {
    private weak var view: TerminalContextMenuView?

    init(view: TerminalContextMenuView) {
        self.view = view
        super.init()
    }

    private var pane: Pane? { view?.pane }

    @objc func copyLink(_ sender: NSMenuItem) {
        guard let link = sender.representedObject as? String else { return }
        pane?.copyTerminalLink(link)
    }

    /// The terminal's own copy, so the selection copy stays SwiftTerm's.
    @objc func copySelection(_ sender: Any?) { view?.copy(NSNull()) }

    /// The terminal's own paste, so bracketed paste and the paste modes apply.
    @objc func pasteClipboard(_ sender: Any?) { view?.paste(NSNull()) }

    @objc func selectAllBuffer(_ sender: Any?) { view?.selectAll(nil) }

    @objc func showSearch(_ sender: Any?) { pane?.showSearch() }

    /// Repeats the last query with the options off, like `findNext('')` there.
    @objc func repeatFindNext(_ sender: Any?) {
        pane?.findNext(query: "", caseSensitive: false, regex: false)
    }

    @objc func repeatFindPrevious(_ sender: Any?) {
        pane?.findPrevious(query: "", caseSensitive: false, regex: false)
    }

    /// Clears the screen and homes the cursor, as `term.clear()` does.
    @objc func clearTerminal(_ sender: Any?) { pane?.clearScreen() }

    @objc func clearScrollbackBuffer(_ sender: Any?) { view?.clearScrollback() }

    @objc func reconnectSession(_ sender: Any?) { pane?.reconnect() }

    @objc func saveOutputToFile(_ sender: Any?) {
        guard let view else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "terminal-output-\(Self.dateStamp).txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        let write: (NSApplication.ModalResponse) -> Void = { [weak view] response in
            guard response == .OK, let url = panel.url, let view else { return }
            // Buffer rows are right-trimmed and newline-terminated.
            let text = String(decoding: view.getBufferAsData(), as: UTF8.self)
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
        if let window = view.window {
            panel.beginSheetModal(for: window, completionHandler: write)
        } else {
            write(panel.runModal())
        }
    }

    /// The UTC date used in exported filenames.
    private static var dateStamp: String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        return formatter.string(from: Date())
    }
}
