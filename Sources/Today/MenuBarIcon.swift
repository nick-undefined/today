import AppKit

/// The menu bar glyph: a sun rising over three shortening lines (a ranked list).
/// It's a template image, so macOS draws it black or white to match the menu bar, like system icons.
enum MenuBarIcon {
    static let image: NSImage = {
        let size = NSSize(width: 18, height: 16)
        let img = NSImage(size: size, flipped: false) { _ in
            let path = NSBezierPath()
            path.lineWidth = 1.5
            path.lineCapStyle = .round

            // Sun: upper half-circle sitting on the horizon.
            path.appendArc(withCenter: NSPoint(x: 9, y: 7), radius: 4, startAngle: 180, endAngle: 0, clockwise: true)

            // Horizon and the list lines below it, each shorter than the last.
            for (x1, x2, y) in [(1.0, 17.0, 7.0), (3, 15, 4), (5.5, 12.5, 1)] {
                path.move(to: NSPoint(x: x1, y: y))
                path.line(to: NSPoint(x: x2, y: y))
            }

            // Three short rays above the sun.
            for (a, b) in [((9.0, 14.8), (9.0, 13.2)), ((3.6, 12.6), (4.7, 11.5)), ((14.4, 12.6), (13.3, 11.5))] {
                path.move(to: NSPoint(x: a.0, y: a.1))
                path.line(to: NSPoint(x: b.0, y: b.1))
            }

            NSColor.black.setStroke()
            path.stroke()
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "Today"
        return img
    }()
}
