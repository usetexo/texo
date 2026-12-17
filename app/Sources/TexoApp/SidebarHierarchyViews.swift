import TexoCore
import SwiftUI

enum SidebarRowMetrics {
    static let height: CGFloat = 30
    @MainActor static let badgeHeight = SidebarText.lineHeight(SidebarText.font(MacType.footnote, .medium)) + MacSpace.x2
    static let indent: CGFloat = DesignTokens.Space.treeIndent
    static let metadataHeight: CGFloat = 14
    static let titlePriority: Double = 1
}

/// Shared by the real session row and isolated production-component previews.
/// The title keeps its existing editing, priority, truncation and color rules.
struct SidebarSessionTitle<Title: View>: View {
    let count: Int
    let expanded: Bool
    let toggle: () -> Void
    @ViewBuilder let title: () -> Title

    var body: some View {
        HStack(spacing: count > 0 ? 2 : 0) {
            title().layoutPriority(SidebarRowMetrics.titlePriority)
            DocumentDisclosureBadge(count: count, expanded: expanded, toggle: toggle)
        }
        .layoutPriority(SidebarRowMetrics.titlePriority)
    }
}

struct SidebarHierarchyGuides: View {
    let guides: [Tree.SessionGuide]

    var body: some View {
        SidebarHierarchyPath(guides: guides)
            .stroke(AppTheme.faintText.opacity(0.6), lineWidth: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Columns are shared tree indentation slots. End before the child icon,
/// and connect at the main line's center even when a row has a second note line.
struct SidebarHierarchyPath: Shape {
    let guides: [Tree.SessionGuide]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let y = SidebarRowMetrics.height / 2
        for guide in guides {
            let x = CGFloat(guide.depth) * SidebarRowMetrics.indent + 10
            if guide.connection == .start {
                // Leave the parent's main line/icon clear; only its note area
                // needs a lead-in to the first child's connector.
                guard rect.height > SidebarRowMetrics.height else { continue }
                path.move(to: CGPoint(x: x, y: rect.minY + SidebarRowMetrics.height - 0.5))
                path.addLine(to: CGPoint(x: x, y: rect.maxY + 0.5))
                continue
            }
            path.move(to: CGPoint(x: x, y: rect.minY - 0.5))
            if guide.connection == .last {
                path.addLine(to: CGPoint(x: x, y: y - 4))
                path.addQuadCurve(to: CGPoint(x: x + 4, y: y), control: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x + 8, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: rect.maxY + 0.5))
                if guide.connection == .branch {
                    path.move(to: CGPoint(x: x, y: y))
                    path.addLine(to: CGPoint(x: x + 8, y: y))
                }
            }
        }
        return path
    }
}
