import AppKit

enum MetricTypography {
    static func font(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
    }

    static func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular) -> AttributedString {
        AttributedString(NSAttributedString(string: text, attributes: [.font: font(size: size, weight: weight)]))
    }
}
