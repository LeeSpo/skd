import AppKit
import Foundation
import SKDNative
import SwiftTerm

@MainActor
func sharedBackdropStaysFixedAcrossSplits() async throws {
    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    defer { try? FileManager.default.removeItem(at: directory) }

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

    workspace.settings.backgroundImage = imageData
    workspace.settings.backgroundImageOpacity = 55
    workspace.settings.backgroundImageBlur = 7
    workspace.settings.backgroundImagePosition = "tile"
    workspace.openLocalTerminal()

    let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 600),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
    window.installContent(WorkspaceChrome(workspace: workspace))
    workspace.appearance.attach(to: window)
    let content = try unwrap(window.contentView, "The window has no content view")

    func backdrops() -> [TerminalBackgroundImageView] {
        func descendants(of view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants(of: $0) }
        }
        return descendants(of: content).compactMap { $0 as? TerminalBackgroundImageView }
    }

    var deadline = ContinuousClock.now + .seconds(2)
    repeat {
        content.layoutSubtreeIfNeeded()
        if let backdrop = backdrops().first, backdrop.frame.width > 0, workspace.container.frame.width > 0 { break }
        try await Task.sleep(for: .milliseconds(10))
    } while ContinuousClock.now < deadline

    let found = backdrops()
    try expect(found.count == 1, "The terminal area must show one shared backdrop, found \(found.count)")
    let backdrop = found[0]
    try expect(!backdrop.isDescendant(of: workspace.container),
               "The backdrop must sit behind the container so splits and dividers cannot move it")
    try expect(backdrop.imageData == imageData && backdrop.position == "tile"
               && abs(backdrop.blurRadius - 7) < 0.001 && abs(backdrop.opacityFraction - 0.55) < 0.001,
               "The backdrop must use the saved image, position, blur and opacity")
    try expect(backdrop.convert(backdrop.bounds, to: content)
               .isNearlyEqual(to: workspace.container.convert(workspace.container.bounds, to: content)),
               "The backdrop must cover exactly the terminal area")

    let backdropFrame = backdrop.convert(backdrop.bounds, to: content)
    let containerFrame = workspace.container.convert(workspace.container.bounds, to: content)
    workspace.split(right: true)
    workspace.split(right: false)
    deadline = ContinuousClock.now + .seconds(2)
    repeat {
        content.layoutSubtreeIfNeeded()
        let panes = workspace.groups.values.flatMap(\.tabs).compactMap { $0.pane?.terminal }
        if panes.count == 3 && panes.allSatisfy({ abs($0.backgroundOpacity) < 0.001 }) { break }
        try await Task.sleep(for: .milliseconds(10))
    } while ContinuousClock.now < deadline

    let after = backdrops()
    try expect(after.count == 1 && after[0] === backdrop, "Splitting must not rebuild the shared backdrop")
    try expect(backdrop.convert(backdrop.bounds, to: content).isNearlyEqual(to: backdropFrame)
               && workspace.container.convert(workspace.container.bounds, to: content).isNearlyEqual(to: containerFrame),
               "Splitting must not move or resize the backdrop")
    try expect(backdrop.position == "tile" && abs(backdrop.blurRadius - 7) < 0.001
               && abs(backdrop.opacityFraction - 0.55) < 0.001,
               "Splitting must not recompute the backdrop's blur or opacity")
    try expect(workspace.container.subviews.count == 1, "Only the page root may sit inside the container")
    try expect(workspace.groups.values.allSatisfy { $0.surface.subviews.count == 2 },
               "A pane must host its content and the drop preview only")

    let terminals = workspace.groups.values.flatMap(\.tabs).compactMap { $0.pane?.terminal }
    try expect(terminals.count == 3, "The split must leave three terminals")
    try expect(terminals.allSatisfy { abs($0.backgroundOpacity) < 0.001
        && $0.nativeBackgroundColor.alphaComponent < 0.001 },
               "An image behind the terminal must leave its fill fully clear")
}

private extension CGRect {
    func isNearlyEqual(to other: CGRect) -> Bool {
        abs(minX - other.minX) < 1 && abs(minY - other.minY) < 1
            && abs(width - other.width) < 1 && abs(height - other.height) < 1
    }
}
