import SwiftUI

///
///
/// |---|---|
///
///
///
///
///
struct AgentPaneStyle {
    let columnWidth: CGFloat = 720
    let bodySize: CGFloat = 14
    ///
    let smallSize: CGFloat = 12
    let tinySize: CGFloat = 11
    let typeface: AgentTypeface = .system
    let lineSpacing: CGFloat = 6
    /// T3 uses `p / ul / ol / pre { margin: 0.65rem 0 }` ≈ 10.
    let blockSpacing: CGFloat = 10
    let componentSpacing = AgentContentSpacing.component
    let itemSpacing: CGFloat = 4
    let turnGap: CGFloat = 20

    let canvas = AppTheme.canvas
    /// Stem weight is controlled by the real font face and AgentTextDrawing,
    /// rather than compensating with color.
    /// Same value as the terminal's foreground (`AppTheme.readingInk`, v2.6:
    /// one step brighter than the earlier `#D6D6D6`, on the deeper canvas).
    let foreground = AppTheme.readingInk
    /// Keep Markdown emphasis visible without making long highlighted phrases
    /// dominate the reply. Headings and table headers keep their own weight.
    let strongWeight: Font.Weight = .bold
    let strongForeground = AppTheme.strongText
    let muted = AppTheme.mutedText
    /// User bubble: a clean neutral lift (v2.6), not the blue-gray `source`
    /// tint, which read muddy on the deeper canvas.
    let messageSurface = AppTheme.text.opacity(0.07)
    let card = AppTheme.text.opacity(0.03)
    let inset = AppTheme.insetFill.opacity(0.25)
    let border = AppTheme.text.opacity(0.06)
    let ring = AppTheme.text.opacity(0.07)
    let hover = AppTheme.text.opacity(0.07)
    let primary = AppTheme.controlPrimary
    let destructive = AppTheme.stateFailed

    ///
    ///
    ///
    ///
    let attention = AppTheme.stateWaiting

    let radius: CGFloat = 10
    let bubbleRadius: CGFloat = 18
    let composerRadius: CGFloat = 20

    var body: Font { font(bodySize) }
    var small: Font { font(smallSize) }
    var tiny: Font { font(tinySize) }
    var mono: Font { typeface.codeBlock(size: bodySize) }
    var monoSize: CGFloat { bodySize - 1.5 }

    ///
    func gridded(_ text: String, size: CGFloat? = nil, weight: Font.Weight = .regular) -> AttributedString {
        typeface.gridded(text, size: size ?? bodySize, weight: weight) ?? AttributedString(text)
    }

    func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        typeface.font(size: size, weight: weight)
    }

    static let current = AgentPaneStyle()
}

enum AgentContentSpacing {
    static let component: CGFloat = 16

    static func isComponent(_ block: AgentMarkdown.Block) -> Bool {
        switch block {
        case .code, .flowchart, .image, .fileCitation, .visualization, .details, .table, .rule: true
        default: false
        }
    }
}
