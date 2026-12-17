import AppKit
import TexoCore
import SwiftUI

struct AgentFileCard: NSViewRepresentable {
    let citation: AgentFileCitation
    @Environment(\.openURL) private var openURL

    func makeNSView(context: NSViewRepresentableContext<Self>) -> AgentFileCardButton {
        AgentFileCardButton(citation: citation)
    }

    func updateNSView(_ view: AgentFileCardButton, context: NSViewRepresentableContext<Self>) {
        view.citation = citation
        view.onOpen = { openURL($0) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AgentFileCardButton,
                      context: NSViewRepresentableContext<Self>) -> CGSize? {
        AgentFileCardButton.size(width: proposal.width ?? AgentFileCardButton.width)
    }
}

final class AgentFileCardButton: NSButton {
    nonisolated static let width: CGFloat = 420
    nonisolated static let height: CGFloat = 72
    var citation: AgentFileCitation { didSet { updateLabel(); needsDisplay = true } }
    var onOpen: @MainActor (URL) -> Void = { _ in }
    private var hovered = false

    init(citation: AgentFileCitation) {
        self.citation = citation
        super.init(frame: NSRect(origin: .zero, size: Self.size(width: Self.width)))
        setButtonType(.momentaryChange)
        isBordered = false
        target = self
        action = #selector(openFile)
        updateLabel()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { Self.size(width: Self.width) }
    nonisolated static func size(width: CGFloat) -> NSSize { NSSize(width: min(Self.width, max(1, width)), height: height) }

    private var kind: String {
        switch citation.url.pathExtension.lowercased() {
        case "doc", "docx": "Word Document"
        case "pdf": "PDF Document"
        case "xls", "xlsx", "csv": "Spreadsheet"
        case "ppt", "pptx": "Presentation"
        default: "Files"
        }
    }

    private func updateLabel() {
        title = citation.name
        toolTip = citation.path
        setAccessibilityLabel(L10n.tr("Preview %@: %@", kind, citation.name))
    }

    @objc private func openFile() { onOpen(citation.url) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                      owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func draw(_ dirtyRect: NSRect) {
        let active = hovered || isHighlighted
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: MacRadius.large, yRadius: MacRadius.large)
        NSColor(active ? AppTheme.surfaceHover : AppTheme.surface).setFill()
        border.fill()
        NSColor(active ? AppTheme.accent.opacity(0.65) : AppTheme.hairline).setStroke()
        border.stroke()

        let icon = NSRect(x: 14, y: 16, width: 36, height: 40)
        NSColor(AppTheme.accent.opacity(0.16)).setFill()
        NSBezierPath(roundedRect: icon, xRadius: MacRadius.medium, yRadius: MacRadius.medium).fill()
        let word = ["doc", "docx"].contains(citation.url.pathExtension.lowercased())
        if word {
            ("W" as NSString).draw(in: NSRect(x: 21, y: 24, width: 24, height: 25), withAttributes: [
                .font: NSFont.systemFont(ofSize: AppTheme.IconSize.glyph, weight: .bold), .foregroundColor: NSColor(AppTheme.accentSoft),
            ])
        } else if let symbol = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil) {
            symbol.withSymbolConfiguration(.init(paletteColors: [NSColor(AppTheme.accentSoft)]))?
                .draw(in: icon.insetBy(dx: 7, dy: 8))
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        (citation.name as NSString).draw(in: NSRect(x: 62, y: 17, width: max(0, bounds.width - 100), height: 20), withAttributes: [
            .font: NSFont.systemFont(ofSize: MacType.list, weight: .semibold), .foregroundColor: NSColor(AppTheme.text),
            .paragraphStyle: paragraph,
        ])
        (L10n.tr("%@ · Click to preview", kind) as NSString).draw(in: NSRect(x: 62, y: 39, width: max(0, bounds.width - 100), height: 17), withAttributes: [
            .font: NSFont.systemFont(ofSize: MacType.caption), .foregroundColor: NSColor(AppTheme.mutedText),
            .paragraphStyle: paragraph,
        ])
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: bounds.width - 24, y: 31))
        arrow.line(to: NSPoint(x: bounds.width - 19, y: 36))
        arrow.line(to: NSPoint(x: bounds.width - 24, y: 41))
        arrow.lineWidth = 1.5
        NSColor(active ? AppTheme.accentSoft : AppTheme.mutedText).setStroke()
        arrow.stroke()
    }
}

final class AgentFileCardAttachment: NSTextAttachment {
    let citation: AgentFileCitation

    init(citation: AgentFileCitation) {
        self.citation = citation
        super.init(data: nil, ofType: nil)
        image = Self.render(citation, width: AgentFileCardButton.width)
        bounds = NSRect(origin: .zero, size: image!.size)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func render(_ citation: AgentFileCitation, width: CGFloat) -> NSImage {
        MainActor.assumeIsolated {
            let button = AgentFileCardButton(citation: citation)
            button.frame.size = AgentFileCardButton.size(width: width)
            let image = NSImage(size: button.bounds.size)
            image.lockFocusFlipped(true)
            button.draw(button.bounds)
            image.unlockFocus()
            image.accessibilityDescription = L10n.tr("Preview file: %@", citation.name)
            return UncheckedSendableBox(image)
        }.value
    }

    override func attachmentBounds(for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
                                   textContainer: NSTextContainer?, proposedLineFragment: NSRect, position: NSPoint) -> NSRect {
        NSRect(origin: .zero, size: AgentFileCardButton.size(width: proposedLineFragment.width - position.x))
    }

    override func image(for imageBounds: NSRect, attributes: [NSAttributedString.Key: Any],
                        location: any NSTextLocation, textContainer: NSTextContainer?) -> NSImage? {
        if image?.size != imageBounds.size { image = Self.render(citation, width: imageBounds.width) }
        return image
    }
}
