import AppKit
import SwiftUI

///
///
///
///
///
///
enum AgentTypeface: Equatable, Hashable {
    case system
    case named(String)

    ///
    func font(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        switch self {
        case .system:
            return .system(size: size, weight: weight)
        case .named:
            return Font(nsFont(size: size, weight: Self.nsWeight(weight)) as CTFont)
        }
    }

    ///
    func codeBlock(size: CGFloat) -> Font {
        switch self {
        case .system: .system(size: size - 1.5, weight: .medium, design: .monospaced)
        case .named: font(size: size)
        }
    }

    func codeBlockFont(size: CGFloat) -> NSFont {
        switch self {
        case .system: .monospacedSystemFont(ofSize: size - 1.5, weight: TerminalFont.paneWeight)
        case .named: nsFont(size: size)
        }
    }

    func nsFont(
        size: CGFloat, weight: NSFont.Weight = .regular, italic: Bool = false
    ) -> NSFont {
        switch self {
        case .system:
            let font = NSFont.systemFont(ofSize: size, weight: weight)
            return italic ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : font
        case .named(let family):
            return Self.face(family, size: size, weight: weight, italic: italic)
        }
    }

    func monoBlock(size: CGFloat, weight: NSFont.Weight = .regular, italic: Bool = false) -> NSFont {
        guard case .system = self, weight == .regular else { return inlineCode(size: size, weight: weight, italic: italic) }
        return inlineCode(size: size, weight: TerminalFont.paneWeight, italic: italic)
    }

    func inlineCode(size: CGFloat, weight: NSFont.Weight = .regular, italic: Bool = false) -> NSFont {
        switch self {
        case .system:
            let font = NSFont.monospacedSystemFont(ofSize: size, weight: weight)
            return italic ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : font
        case .named:
            return nsFont(size: size, weight: weight, italic: italic)
        }
    }

    ///
    func gridded(
        _ text: String, size: CGFloat, weight: Font.Weight = .regular, italic: Bool = false
    ) -> AttributedString? {
        guard case .named = self else { return nil }
        return AgentGrid.attributed(
            text,
            font: nsFont(size: size, weight: Self.nsWeight(weight), italic: italic),
            cell: TerminalFont.cellWidth
        )
    }

    var cell: CGFloat? {
        guard case .named = self else { return nil }
        return TerminalFont.cellWidth
    }

    private static func face(
        _ family: String, size: CGFloat, weight: NSFont.Weight, italic: Bool
    ) -> NSFont {
        let bold = weight.rawValue >= NSFont.Weight.medium.rawValue
        if !bold, !italic, let plain = NSFont(name: family, size: size) { return plain }

        var traits: NSFontDescriptor.SymbolicTraits = []
        if bold { traits.insert(.bold) }
        if italic { traits.insert(.italic) }
        let wanted = NSFontDescriptor(fontAttributes: [.family: family])
            .withSymbolicTraits(traits)
        if let font = NSFont(descriptor: wanted, size: size),
           font.fontDescriptor.symbolicTraits.isSuperset(of: traits) {
            return font
        }
        let fallback = NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        return italic
            ? NSFontManager.shared.convert(fallback, toHaveTrait: .italicFontMask)
            : fallback
    }

    static func nsWeight(_ weight: Font.Weight) -> NSFont.Weight {
        switch weight {
        case .ultraLight: .ultraLight
        case .thin: .thin
        case .light: .light
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        case .black: .black
        default: .regular
        }
    }
}
