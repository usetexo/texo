import AppKit
import SwiftUI

///
///
///
/// |---|---|---|
///
///
///
///
///
///
enum AgentGrid {
    static func cells(_ scalar: Unicode.Scalar) -> CGFloat {
        let v = scalar.value
        for (lo, hi) in wide where v >= lo && v <= hi { return 2 }
        return 1
    }

    private static let wide: [(UInt32, UInt32)] = [
        (0x1100, 0x115F),      // Hangul Jamo
        (0x2E80, 0x303E),      // CJK Radicals Supplement, Kangxi Radicals and CJK Symbols (excluding U+303F)
        (0x3041, 0x33FF),      // Hiragana, Katakana, Bopomofo, Hangul Compatibility Jamo and CJK compatibility symbols
        (0x3400, 0x4DBF),      // CJK Unified Ideographs Extension A
        (0x4E00, 0x9FFF),      // Basic CJK Unified Ideographs
        (0xA000, 0xA4CF),      // Yi
        (0xAC00, 0xD7A3),      // Hangul syllables
        (0xF900, 0xFAFF),      // CJK Compatibility Ideographs
        (0xFE10, 0xFE19),      // Vertical punctuation
        (0xFE30, 0xFE6F),      // CJK Compatibility Forms and Small Form Variants
        (0xFF00, 0xFF60),      // Fullwidth ASCII and punctuation, including commas, periods, exclamation marks and question marks
        (0xFFE0, 0xFFE6),      // Fullwidth currency symbols
        (0x1F300, 0x1F64F),    // Emoji symbols and people
        (0x1F900, 0x1F9FF),    // Supplemental emoji symbols and people
        (0x20000, 0x3FFFD),    // CJK Extension B and later extensions
    ]

    struct Run {
        let text: String
        let font: NSFont
        let kern: CGFloat
    }

    ///
    static func runs(_ text: String, font: NSFont, cell: CGFloat) -> [Run] {
        var out: [Run] = []
        var buffer = ""
        var current: (font: NSFont, kern: CGFloat)?

        for scalar in text.unicodeScalars {
            let piece = String(scalar)
            let drawn = resolved(font, for: piece)
            let kern = cells(scalar) * cell - advance(of: piece, in: drawn)
            if let current, current.font === drawn, abs(current.kern - kern) < 0.001 {
                buffer.unicodeScalars.append(scalar)
                continue
            }
            if let current, !buffer.isEmpty {
                out.append(Run(text: buffer, font: current.font, kern: current.kern))
            }
            buffer = piece
            current = (drawn, kern)
        }
        if let current, !buffer.isEmpty {
            out.append(Run(text: buffer, font: current.font, kern: current.kern))
        }
        return out
    }

    static func append(
        _ text: String, to out: NSMutableAttributedString,
        font: NSFont, cell: CGFloat, attributes: [NSAttributedString.Key: Any]
    ) {
        for run in runs(text, font: font, cell: cell) {
            var attrs = attributes
            attrs[.font] = run.font
            attrs[.kern] = run.kern
            out.append(NSAttributedString(string: run.text, attributes: attrs))
        }
    }

    static func attributed(_ text: String, font: NSFont, cell: CGFloat) -> AttributedString {
        var out = AttributedString()
        for run in runs(text, font: font, cell: cell) {
            var piece = AttributedString(run.text)
            piece.font = Font(run.font as CTFont)
            piece.kern = run.kern
            out.append(piece)
        }
        return out
    }

    private static func resolved(_ font: NSFont, for piece: String) -> NSFont {
        let ct = CTFontCreateForString(
            font as CTFont, piece as CFString,
            CFRange(location: 0, length: (piece as NSString).length)
        )
        return ct as NSFont
    }

    private static func advance(of piece: String, in font: NSFont) -> CGFloat {
        var chars = Array(piece.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: chars.count)
        CTFontGetGlyphsForCharacters(font as CTFont, &chars, &glyphs, chars.count)
        var size = CGSize.zero
        CTFontGetAdvancesForGlyphs(font as CTFont, .horizontal, &glyphs, &size, 1)
        return size.width
    }
}

///
struct AgentPlainText: View {
    let text: String
    let typeface: AgentTypeface
    let size: CGFloat
    var weight: Font.Weight = .regular
    var mono: Bool = false

    var body: some View {
        if let gridded = typeface.gridded(text, size: size, weight: weight) {
            Text(gridded)
        } else {
            Text(text).font(font)
        }
    }

    private var font: Font {
        guard mono else { return typeface.font(size: size, weight: weight) }
        let ns = typeface.inlineCode(size: size, weight: AgentTypeface.nsWeight(weight))
        return Font(ns as CTFont)
    }
}
