import AppKit
import CoreImage
import ImageIO
import SwiftUI

/// CSS `background-size` / `background-repeat` from `pty-terminal.tsx`,
/// expressed as plain rects so the layout can be checked without a window:
/// `cover` and `contain` scale to fill or fit, `center` keeps the image's
/// natural size, and `tile` repeats it from a centered tile.
package enum TerminalBackgroundLayout {
    package static func rects(imageSize: CGSize, in bounds: CGRect, position: String) -> [CGRect] {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else { return [] }
        let centered = { (width: CGFloat, height: CGFloat) in
            CGRect(x: bounds.minX + (bounds.width - width) / 2,
                   y: bounds.minY + (bounds.height - height) / 2,
                   width: width, height: height)
        }
        switch position {
        case "contain":
            let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
            return [centered(imageSize.width * scale, imageSize.height * scale)]
        case "center":
            return [centered(imageSize.width, imageSize.height)]
        case "tile":
            var x0 = bounds.minX + (bounds.width - imageSize.width) / 2
            while x0 > bounds.minX { x0 -= imageSize.width }
            var y0 = bounds.minY + (bounds.height - imageSize.height) / 2
            while y0 > bounds.minY { y0 -= imageSize.height }
            var rects: [CGRect] = []
            var y = y0
            while y < bounds.maxY {
                var x = x0
                while x < bounds.maxX {
                    rects.append(CGRect(x: x, y: y, width: imageSize.width, height: imageSize.height))
                    x += imageSize.width
                }
                y += imageSize.height
            }
            return rects
        default: // "cover"
            let scale = max(bounds.width / imageSize.width, bounds.height / imageSize.height)
            return [centered(imageSize.width * scale, imageSize.height * scale)]
        }
    }
}

/// The background-image layer of `pty-terminal.tsx`: an `NSImage` painted
/// behind the terminal, whose own background goes fully clear when an image
/// is set (SwiftTerm draws text on a transparent fill). The blurred copy is
/// rebuilt only when the image or radius changes, never per frame.
@MainActor
package final class TerminalBackgroundImageView: NSView {
    package var imageData: Data? {
        didSet {
            guard oldValue != imageData else { return }
            reloadImage()
        }
    }
    package var position: String = "cover" {
        didSet {
            if oldValue != position { needsDisplay = true }
        }
    }
    package var blurRadius: Double = 0 {
        didSet {
            guard oldValue != blurRadius else { return }
            rebuildBlurredImage()
            needsDisplay = true
        }
    }
    /// 0...1, mirroring the CSS `opacity` on the image div.
    package var opacityFraction: Double = 0.3 {
        didSet {
            if oldValue != opacityFraction { needsDisplay = true }
        }
    }

    private var image: NSImage?
    private var blurredImage: NSImage?
    private var pointSize: CGSize = .zero

    private static let ciContext = CIContext(options: nil)

    package override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layerContentsRedrawPolicy = .duringViewResize
    }

    required init?(coder: NSCoder) { nil }

    package override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    /// The layer is decoration: clicks belong to the terminal above it.
    package override func hitTest(_ point: NSPoint) -> NSView? { nil }

    package override func draw(_ dirtyRect: NSRect) {
        guard let image = blurredImage ?? image, pointSize.width > 0, pointSize.height > 0 else { return }
        let fraction = CGFloat(min(max(opacityFraction, 0), 1))
        guard fraction > 0, let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        // Cover, center and tile can all draw beyond the pane's bounds.
        context.clip(to: bounds)
        let source = NSRect(origin: .zero, size: pointSize)
        for rect in TerminalBackgroundLayout.rects(imageSize: pointSize, in: bounds, position: position) {
            image.draw(in: rect, from: source, operation: .sourceOver, fraction: fraction)
        }
    }

    private func reloadImage() {
        image = nil
        blurredImage = nil
        pointSize = .zero
        if let imageData, !imageData.isEmpty,
           let nsImage = NSImage(data: imageData), nsImage.size.width > 0, nsImage.size.height > 0 {
            image = nsImage
            pointSize = nsImage.size
            rebuildBlurredImage()
        }
        needsDisplay = true
    }

    /// Gaussian blur on the natural-size bitmap. The input is clamped to its
    /// own extent before blurring, so the edges blur outward instead of
    /// fading to transparent the way a bare filter output would.
    private func rebuildBlurredImage() {
        blurredImage = nil
        guard blurRadius > 0.5, let image,
              let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let filter = CIFilter(name: "CIGaussianBlur") else { return }
        let input = CIImage(cgImage: source)
        filter.setValue(input.clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(blurRadius, forKey: kCIInputRadiusKey)
        guard let output = filter.outputImage?.cropped(to: input.extent),
              let cgImage = Self.ciContext.createCGImage(output, from: input.extent) else { return }
        blurredImage = NSImage(cgImage: cgImage, size: pointSize)
    }
}

/// SwiftUI host for `TerminalBackgroundImageView`, sized by its container.
@MainActor
struct TerminalBackgroundImage: NSViewRepresentable {
    let data: Data?
    let opacityPercent: Double
    let blur: Double
    let position: String

    func makeNSView(context: Context) -> TerminalBackgroundImageView {
        let view = TerminalBackgroundImageView(frame: .zero)
        configure(view)
        return view
    }

    func updateNSView(_ view: TerminalBackgroundImageView, context: Context) {
        configure(view)
    }

    private func configure(_ view: TerminalBackgroundImageView) {
        view.imageData = data
        view.blurRadius = blur
        view.opacityFraction = min(max(opacityPercent / 100, 0), 1)
        view.position = position
    }
}
