import AppKit
import TexoCore
import SwiftUI

///
///
///
///
struct TagGlyphs: View {
    let tags: Set<String>
    var colors: [String: SidebarLayout.TagColor] = [:]

    private static let shown = 2

    var body: some View {
        if !tags.isEmpty {
            let sorted = tags.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            HStack(spacing: DesignTokens.Space.tight) {
                ForEach(sorted.prefix(Self.shown), id: \.self) { tag in
                    chip(Text(tag), color: colors[tag])
                }
                if sorted.count > Self.shown {
                    chip(Text("+\(sorted.count - Self.shown)"))
                }
            }
            .help(help(sorted))
        }
    }

    private func chip(_ text: Text, color: SidebarLayout.TagColor? = nil) -> some View {
        let tint = AppTheme.tagTint(color)
        return text
            .font(.system(size: MacType.footnote, weight: .medium))
            .foregroundStyle(color == nil ? AppTheme.mutedText : AppTheme.text)
            .lineLimit(1)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: MacRadius.small)
                    .fill(color == nil ? Color.clear : tint.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: MacRadius.small)
                    .stroke(tint.opacity(color == nil ? 0.35 : 0.5), lineWidth: 1)
            )
    }

    private func help(_ sorted: [String]) -> String {
        sorted.count <= Self.shown
            ? "Tags:" + sorted.joined(separator: "、")
            : L10n.tr("Tags (%lld): ", sorted.count) + sorted.joined(separator: "、")
    }
}

struct TagMenuLabel: View {
    let tag: String
    let color: SidebarLayout.TagColor?

    var body: some View {
        Label {
            Text(tag)
        } icon: {
            Image(nsImage: Self.swatch(color)).renderingMode(.original)
        }
    }

    static func swatch(_ color: SidebarLayout.TagColor?) -> NSImage {
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            NSColor(AppTheme.tagTint(color)).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 2, dy: 2)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }
}

