import AppKit
import SwiftUI

/// Exercise the final TextKit raster, including Chinese fallback fonts. A font
/// descriptor alone cannot detect an extra smoothing pass thickening body text.
enum AgentTextWeightProbe {
    private final class SmoothedTextView: NSTextView {
        override func draw(_ dirtyRect: NSRect) {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current?.cgContext.setAllowsFontSmoothing(true)
            NSGraphicsContext.current?.cgContext.setShouldSmoothFonts(true)
            super.draw(dirtyRect)
        }
    }

    private final class SmoothedField: NSTextField {
        override func draw(_ dirtyRect: NSRect) {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current?.cgContext.setAllowsFontSmoothing(true)
            NSGraphicsContext.current?.cgContext.setShouldSmoothFonts(true)
            super.draw(dirtyRect)
        }
    }

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ passed: Bool) {
            print("\(passed ? "PASS" : "FAIL") \(name)")
            ok = passed && ok
        }
        let phrase = "按昨天（北京时间）归类，魔兽世界和剑网 3 的访问 ABC 123。"
        let style = AgentPaneStyle.current
        func attributed(_ strong: Bool) -> NSAttributedString {
            AgentProse.inline(AgentMarkdown.inline(strong ? "**\(phrase)**" : phrase),
                size: style.bodySize, weight: .regular, strongWeight: style.strongWeight,
                color: NSColor(style.foreground), paragraph: .default, typeface: style.typeface, strongColor: NSColor(style.strongForeground))
        }
        let plain = attributed(false), strong = attributed(true)
        let body = AgentProseTextView(), bold = AgentProseTextView()
        body.apply(.init(text: plain, decorations: []))
        bold.apply(.init(text: strong, decorations: []))
        let oldStorage = NSTextStorage()
        let oldLayout = NSLayoutManager()
        oldStorage.addLayoutManager(oldLayout)
        let oldContainer = NSTextContainer(size: NSSize(width: 700, height: 50))
        oldLayout.addTextContainer(oldContainer)
        let old = SmoothedTextView(frame: .zero, textContainer: oldContainer)
        old.drawsBackground = false
        old.isRichText = false
        old.textContainerInset = .zero
        old.textContainer?.lineFragmentPadding = 0
        old.textStorage?.setAttributedString(plain)
        let label = AgentTableTextField(wrappingLabelWithString: "")
        label.attributedStringValue = plain
        let oldLabel = SmoothedField(wrappingLabelWithString: "")
        oldLabel.attributedStringValue = plain

        let bodyRaster = raster(body), boldRaster = raster(bold), oldRaster = raster(old)
        let labelRaster = raster(label), oldLabelRaster = raster(oldLabel)
        let bodyInk = ink(bodyRaster), boldInk = ink(boldRaster), oldInk = ink(oldRaster)
        check("body text avoids extra smoothing weight", bodyInk > 0 && bodyInk < oldInk * 0.95)
        check("Markdown bold has visible raster contrast", boldInk > bodyInk * 1.50)
        check("plain table cells avoid the same extra smoothing weight",
              ink(labelRaster) > 0 && ink(labelRaster) < ink(oldLabelRaster) * 0.95)
        check("only strong text receives the bright emphasis color",
              (plain.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor) == NSColor(style.foreground)
                  && (strong.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor) == NSColor(style.strongForeground))
        check("Chinese body fallback stays Regular", abs(weight(body)) < 0.05)
        check("Chinese strong uses the approved Bold weight",
              abs(weight(bold) - NSFont.Weight.bold.rawValue) < 0.01)
        check("font smoothing does not change body glyph layout",
              used(body) == used(old) && body.string == old.string)
        check("text remains selectable with its original content",
              body.isSelectable && !body.isEditable && body.string == phrase && bold.string == phrase)
        check("grayscale antialiasing remains enabled", antialiasedPixels(bodyRaster) > 100)
        print(String(format: "TEXT WEIGHT body %.0f, smoothed %.0f, bold %.0f; bold/body %.3f",
                     bodyInk, oldInk, boldInk, boldInk / max(1, bodyInk)))
        return ok
    }

    @MainActor
    private static func raster(_ view: NSView) -> NSBitmapImageRep {
        let size = NSSize(width: 700, height: 50)
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(AppTheme.canvas).cgColor
        view.frame = root.bounds
        root.addSubview(view)
        view.layoutSubtreeIfNeeded()
        if let text = view as? NSTextView, let container = text.textContainer {
            text.layoutManager?.ensureLayout(for: container)
        }
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1400, pixelsHigh: 100,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = size
        root.cacheDisplay(in: root.bounds, to: bitmap)
        return bitmap
    }

    private static func ink(_ bitmap: NSBitmapImageRep) -> Double {
        guard let bytes = bitmap.bitmapData else { return 0 }
        let background = Int(bytes[0]) + Int(bytes[1]) + Int(bytes[2])
        var sum = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                let i = y * bitmap.bytesPerRow + x * bitmap.samplesPerPixel
                sum += max(0, Int(bytes[i]) + Int(bytes[i + 1]) + Int(bytes[i + 2]) - background)
            }
        }
        return Double(sum)
    }

    private static func antialiasedPixels(_ bitmap: NSBitmapImageRep) -> Int {
        guard let bytes = bitmap.bitmapData else { return 0 }
        var count = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                let i = y * bitmap.bytesPerRow + x * bitmap.samplesPerPixel
                if bytes[i] > 40 && bytes[i] < 190 { count += 1 }
            }
        }
        return count
    }

    @MainActor
    private static func weight(_ view: NSTextView) -> CGFloat {
        guard let font = view.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont,
              let traits = font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any],
              let value = traits[.weight] as? NSNumber else { return -10 }
        return CGFloat(value.doubleValue)
    }

    @MainActor
    private static func used(_ view: NSTextView) -> NSRect? {
        guard let manager = view.layoutManager, let container = view.textContainer else { return nil }
        manager.ensureLayout(for: container)
        return manager.usedRect(for: container)
    }
}
