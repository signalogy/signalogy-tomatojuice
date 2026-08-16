import AppKit

/// The menu bar glyph: a tumbler of juice, drawn rather than shipped as an asset so it
/// stays crisp at any scale and can carry state.
///
/// It is a *template* image, so macOS tints it for light and dark menu bars automatically.
/// The glass is empty when nothing is being routed and filled when at least one app is.
enum BrandIcon {

    static func menuBar(active: Bool) -> NSImage {
        let size = NSSize(width: 15, height: 17)
        let image = NSImage(size: size, flipped: false) { _ in
            let inset = NSRect(x: 1.2, y: 1.0, width: size.width - 2.4, height: size.height - 2.6)
            let glass = glassPath(in: inset)

            if active {
                // Juice fills the lower part of the glass.
                NSGraphicsContext.saveGraphicsState()
                glass.addClip()
                let level = inset.minY + inset.height * 0.62
                NSColor.black.setFill()
                NSBezierPath(rect: NSRect(x: inset.minX - 1, y: inset.minY - 1,
                                          width: inset.width + 2, height: level - inset.minY + 1)).fill()
                NSGraphicsContext.restoreGraphicsState()
            }

            NSColor.black.setStroke()
            glass.lineWidth = 1.3
            glass.stroke()

            // Straw, angled out of the glass.
            let straw = NSBezierPath()
            straw.move(to: NSPoint(x: inset.midX + inset.width * 0.10, y: inset.minY + inset.height * 0.34))
            straw.line(to: NSPoint(x: inset.midX + inset.width * 0.34, y: inset.maxY + 1.4))
            straw.lineWidth = 1.5
            straw.lineCapStyle = .round
            straw.stroke()

            return true
        }
        image.isTemplate = true
        return image
    }

    /// Tapered tumbler: wider at the rim than the base, with a rounded bottom.
    private static func glassPath(in rect: NSRect) -> NSBezierPath {
        let topInset = rect.width * 0.02
        let bottomInset = rect.width * 0.20
        let radius = rect.width * 0.16

        let path = NSBezierPath()
        path.move(to: NSPoint(x: rect.minX + topInset, y: rect.maxY))
        path.line(to: NSPoint(x: rect.minX + bottomInset, y: rect.minY + radius))
        path.appendArc(from: NSPoint(x: rect.minX + bottomInset, y: rect.minY),
                       to: NSPoint(x: rect.midX, y: rect.minY),
                       radius: radius)
        path.line(to: NSPoint(x: rect.maxX - bottomInset - radius, y: rect.minY))
        path.appendArc(from: NSPoint(x: rect.maxX - bottomInset, y: rect.minY),
                       to: NSPoint(x: rect.maxX - bottomInset, y: rect.minY + radius),
                       radius: radius)
        path.line(to: NSPoint(x: rect.maxX - topInset, y: rect.maxY))
        path.close()
        return path
    }
}
