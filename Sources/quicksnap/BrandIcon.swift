import AppKit

/// The app's mark (viewfinder corners around a flash burst) as a menu-bar template image.
/// Mirrors Resources/AppIcon.icon, simplified so it stays crisp at 18pt.
enum BrandIcon {
    static let menuBar: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.setStrokeColor(NSColor.black.cgColor)

            // Viewfinder corners.
            let lo: CGFloat = 1.75, hi = rect.width - 1.75, arm: CGFloat = 4.5, radius: CGFloat = 2.25
            let corners = CGMutablePath()
            for (pt, dx, dy) in [(CGPoint(x: lo, y: hi), 1.0, -1.0), (CGPoint(x: hi, y: hi), -1, -1),
                                 (CGPoint(x: hi, y: lo), -1, 1), (CGPoint(x: lo, y: lo), 1, 1)] {
                corners.move(to: CGPoint(x: pt.x, y: pt.y + dy * arm))
                corners.addArc(tangent1End: pt, tangent2End: CGPoint(x: pt.x + dx * arm, y: pt.y), radius: radius)
                corners.addLine(to: CGPoint(x: pt.x + dx * arm, y: pt.y))
            }
            ctx.addPath(corners)
            ctx.setLineWidth(1.6)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.strokePath()

            // Flash burst: four long and four short spikes from a solid core.
            let c = CGPoint(x: rect.midX, y: rect.midY)
            let burst = CGMutablePath()
            for i in 0..<8 {
                let a = CGFloat.pi / 2 + 0.05 + CGFloat(i) * .pi / 4
                let len: CGFloat = i % 2 == 0 ? 5.6 : 3.3, w: CGFloat = i % 2 == 0 ? 0.95 : 0.75
                let dx = cos(a), dy = sin(a)
                burst.move(to: CGPoint(x: c.x - dy * w, y: c.y + dx * w))
                burst.addLine(to: CGPoint(x: c.x + dx * len, y: c.y + dy * len))
                burst.addLine(to: CGPoint(x: c.x + dy * w, y: c.y - dx * w))
                burst.closeSubpath()
            }
            ctx.addPath(burst)
            ctx.fillPath()
            ctx.fillEllipse(in: CGRect(x: c.x - 1.6, y: c.y - 1.6, width: 3.2, height: 3.2))
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "QuickSnap"
        return image
    }()
}
