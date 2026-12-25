import AppKit

enum TunnelIcon {
    static func menuImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 22, height: 20), flipped: false) { _ in
            NSColor.black.setStroke()
            let placement = NSAffineTransform()
            placement.translateX(by: 11, yBy: 10)
            placement.scale(by: 0.85)
            placement.rotate(byDegrees: 38)
            placement.concat()

            // Opposing open links leave a clear gap at menu-bar scale.
            let link = NSBezierPath()
            link.lineWidth = 2.2
            link.lineCapStyle = .round
            link.move(to: NSPoint(x: 1.9, y: -3.6))
            link.line(to: NSPoint(x: 6.3, y: -3.6))
            link.appendArc(withCenter: NSPoint(x: 6.3, y: 0), radius: 3.6,
                           startAngle: -90, endAngle: 90)
            link.line(to: NSPoint(x: 1.9, y: 3.6))
            link.stroke()
            link.transform(using: AffineTransform(rotationByDegrees: 180))
            link.stroke()

            let bridge = NSBezierPath()
            bridge.lineWidth = 2.2
            bridge.lineCapStyle = .round
            bridge.move(to: NSPoint(x: -4.6, y: 0))
            bridge.line(to: NSPoint(x: 4.6, y: 0))
            bridge.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "SSHTunnel"
        return image
    }
}
