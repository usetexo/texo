import AppKit
import SwiftUI

@MainActor
enum WebIcon {
    private static var cache: [CGFloat: NSImage] = [:]
    private static let backPath = SVGPath.parse("M224,56V96H32V56a8,8,0,0,1,8-8H216A8,8,0,0,1,224,56Z")
    private static let frontPath = SVGPath.parse("M216,40H40A16,16,0,0,0,24,56V200a16,16,0,0,0,16,16H216a16,16,0,0,0,16-16V56A16,16,0,0,0,216,40Zm0,16V88H40V56Zm0,144H40V104H216v96Z")

    static func nsImage(size: CGFloat = 14) -> NSImage {
        if let cached = cache[size] { return cached }
        let height = size * 176 / 208
        let imgSize = NSSize(width: size, height: height)
        let image = NSImage(size: imgSize, flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let scale = min(rect.width / 208, rect.height / 176)
            var transform = CGAffineTransform(
                translationX: (rect.width - 208 * scale) / 2 - 24 * scale,
                y: (rect.height - 176 * scale) / 2 - 40 * scale
            ).scaledBy(x: scale, y: scale)
            if let cgBack = Self.backPath.cgPath.copy(using: &transform) {
                ctx.setFillColor(gray: 0, alpha: 0.2)
                ctx.addPath(cgBack)
                ctx.fillPath()
            }
            if let cgFront = Self.frontPath.cgPath.copy(using: &transform) {
                ctx.setFillColor(gray: 0, alpha: 1)
                ctx.addPath(cgFront)
                ctx.fillPath()
            }
            return true
        }
        image.isTemplate = true
        cache[size] = image
        return image
    }

    static func image(size: CGFloat = 14) -> Image {
        Image(nsImage: nsImage(size: size))
    }
}
