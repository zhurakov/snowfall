import AppKit

/// Minimalist rounded-cap status-bar glyph matching the glassmorphic app icon.
enum SnowflakeIcon {
    static func statusImage() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            let cx = rect.midX
            let cy = rect.midY
            let innerGap: CGFloat = 1.9
            let outerR: CGFloat = 6.7

            for i in 0..<6 {
                let a = CGFloat(i) * (CGFloat.pi / 3.0) + CGFloat.pi * 0.5
                ctx.setLineWidth(1.35)
                ctx.move(to: CGPoint(x: cx + cos(a) * innerGap, y: cy + sin(a) * innerGap))
                ctx.addLine(to: CGPoint(x: cx + cos(a) * outerR, y: cy + sin(a) * outerR))
                ctx.strokePath()

                let ox = cx + cos(a) * 4.1
                let oy = cy + sin(a) * 4.1
                let bl: CGFloat = 1.85
                ctx.setLineWidth(1.15)
                for side: CGFloat in [-1.0, 1.0] {
                    let ba = a + side * (CGFloat.pi / 3.0)
                    ctx.move(to: CGPoint(x: ox, y: oy))
                    ctx.addLine(to: CGPoint(x: ox + cos(ba) * bl, y: oy + sin(ba) * bl))
                    ctx.strokePath()
                }
            }

            let dotR: CGFloat = 0.85
            ctx.fillEllipse(in: CGRect(x: cx - dotR, y: cy - dotR, width: dotR * 2, height: dotR * 2))
            return true
        }
        image.isTemplate = true
        return image
    }
}
