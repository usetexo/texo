import AppKit

/// Keep grayscale antialiasing, but avoid Core Graphics' extra stem thickening.
/// This changes pixels only; font faces, glyph advances and selection stay intact.
enum AgentTextDrawing {
    @MainActor
    static func withoutFontSmoothing(_ draw: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        if let context = NSGraphicsContext.current?.cgContext {
            context.setAllowsFontSmoothing(false)
            context.setShouldSmoothFonts(false)
        }
        draw()
    }
}
