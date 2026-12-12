import AppKit

/// Icône de la barre des menus : une enceinte qui rayonne des deux côtés.
/// En contour au repos, pleine pendant la lecture. Image « template » : macOS la teinte selon la barre.
enum MenuBarImage {
    static let idle = draw(playing: false)
    static let playing = draw(playing: true)

    private static func draw(playing: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 22, height: 16), flipped: false) { _ in
            NSColor.black.set()

            // Haut-parleur et tweeter.
            let drivers = NSBezierPath(ovalIn: NSRect(x: 9.1, y: 3.2, width: 3.8, height: 3.8))
            drivers.append(NSBezierPath(ovalIn: NSRect(x: 10, y: 10.2, width: 2, height: 2)))
            if playing {
                let body = NSBezierPath(roundedRect: NSRect(x: 7.5, y: 1, width: 7, height: 14), xRadius: 3, yRadius: 3)
                body.append(drivers)
                body.windingRule = .evenOdd
                body.fill()
            } else {
                let outline = NSBezierPath(roundedRect: NSRect(x: 8, y: 1.5, width: 6, height: 13), xRadius: 2.6, yRadius: 2.6)
                outline.lineWidth = 1.2
                outline.stroke()
                drivers.fill()
            }

            // Ondes.
            for (radius, width) in [(CGFloat(6), CGFloat(1.3)), (9.2, 1.2)] {
                for angle in [CGFloat(0), 180] {
                    let wave = NSBezierPath()
                    wave.appendArc(withCenter: NSPoint(x: 11, y: 8), radius: radius, startAngle: angle - 32, endAngle: angle + 32)
                    wave.lineWidth = width
                    wave.lineCapStyle = .round
                    wave.stroke()
                }
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
