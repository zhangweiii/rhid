import AppKit

enum AppMark {
    static func image(size: CGFloat, template: Bool = false) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            c.saveGState()
            defer { c.restoreGState() }
            c.scaleBy(x: rect.width / 64, y: rect.height / 64)
            if !template {
                let tile = CGPath(roundedRect: CGRect(x: 3, y: 3, width: 58, height: 58),
                                  cornerWidth: 14, cornerHeight: 14, transform: nil)
                c.saveGState()
                c.addPath(tile)
                c.clip()
                let colors = [CGColor(srgbRed: 0.16, green: 0.34, blue: 0.32, alpha: 1),
                              CGColor(srgbRed: 0.045, green: 0.105, blue: 0.13, alpha: 1)]
                let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                          colors: colors as CFArray, locations: [0, 1])!
                c.drawLinearGradient(gradient, start: CGPoint(x: 5, y: 59), end: CGPoint(x: 56, y: 5), options: [])
                c.restoreGState()
            } else {
                c.translateBy(x: -9, y: -9)
                c.scaleBy(x: 1.30, y: 1.30)
            }
            let ink = template ? NSColor.black : NSColor.white
            c.setFillColor(ink.cgColor)
            c.move(to: CGPoint(x: 15, y: 48))
            for (x,y) in [(23,16),(28,24),(34,15),(40,19),(33,29),(43,32)] {
                c.addLine(to: CGPoint(x: x, y: y))
            }
            c.closePath()
            c.fillPath()
            let mint = template ? NSColor.black : NSColor(srgbRed: 0.49, green: 0.96, blue: 0.73, alpha: 1)
            c.setStrokeColor(mint.cgColor)
            c.setLineWidth(3.4)
            c.setLineCap(.round)
            c.setLineJoin(.round)
            c.move(to: CGPoint(x: 32, y: 41))
            c.addLine(to: CGPoint(x: 38, y: 47))
            c.addLine(to: CGPoint(x: 46, y: 47))
            c.strokePath()
            c.setFillColor(mint.cgColor)
            c.fillEllipse(in: CGRect(x: 43, y: 43, width: 8, height: 8))
            return true
        }
        image.isTemplate = template
        return image
    }
}
