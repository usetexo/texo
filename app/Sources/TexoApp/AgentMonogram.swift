import AppKit
import CoreText

/// Offline fallback for third-party agents.
enum AgentMonogram {
    static func letters(program: String) -> String? {
        switch program {
        case "claude": "CC"
        case "codex": "CX"
        case "opencode": "OC"
        case "deepseek": "DS"
        case "kimi": "KM"
        case "grok": "GR"
        case "antigravity": "AG"
        case "minimax": "MM"
        default: nil
        }
    }

    static func letters(_ agent: MenuIcon.Agent) -> String? {
        switch agent {
        case .claude: letters(program: "claude")
        case .codex: letters(program: "codex")
        case .opencode: letters(program: "opencode")
        case .deepseek: letters(program: "deepseek")
        case .kimi: letters(program: "kimi")
        case .grok: letters(program: "grok")
        case .antigravity: letters(program: "antigravity")
        case .minimax: letters(program: "minimax")
        case .ctxAgent: nil
        }
    }

    @MainActor
    static func draw(_ letters: String, filled: Bool, in rect: CGRect, context ctx: CGContext) {
        let tile = rect.insetBy(dx: 0.5, dy: 0.5)
        let path = CGPath(roundedRect: tile, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
        ctx.saveGState()
        if filled {
            ctx.setFillColor(SidebarInk.text.withAlphaComponent(0.14).cgColor)
            ctx.addPath(path)
            ctx.fillPath()
        } else {
            ctx.setStrokeColor(SidebarInk.text.withAlphaComponent(0.45).cgColor)
            ctx.setLineWidth(1)
            ctx.addPath(path)
            ctx.strokePath()
        }
        ctx.restoreGState()
        // All fallback badges are two ASCII initials. Draw their glyphs in the
        // flipped image context without re-entering AppKit paragraph layout.
        let font = NSFont.monospacedSystemFont(ofSize: MacType.micro, weight: .bold) as CTFont
        let chars = Array(letters.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: chars.count)
        guard !chars.isEmpty, CTFontGetGlyphsForCharacters(font, chars, &glyphs, chars.count) else { return }
        var advances = [CGSize](repeating: .zero, count: chars.count)
        let width = CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, chars.count)
        var x = rect.midX - CGFloat(width) / 2
        let baseline = -CTFontGetCapHeight(font) / 2
        let points = advances.map { advance in
            defer { x += advance.width }
            return CGPoint(x: x, y: baseline)
        }
        ctx.saveGState()
        ctx.translateBy(x: 0, y: rect.midY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.setFillColor(SidebarInk.text.cgColor)
        CTFontDrawGlyphs(font, glyphs, points, chars.count, ctx)
        ctx.restoreGState()
    }
}
