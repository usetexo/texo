import AppKit
import Foundation
import Testing
@testable import TexoApp

@MainActor
@Suite(.serialized, AppKitTestScope())
struct ToolGroupHeaderIconTests {
    private struct IconMetrics {
        let visibleCount: Int
        let minPx: Int
        let maxPx: Int
        let minPy: Int
        let maxPy: Int
        let borderHits: Int
        let leftWallRows: Int
        let rightWallRows: Int
    }

    private static func makeBitmap(widthPt: Int, heightPt: Int, scale: Int = 2) throws -> NSBitmapImageRep {
        let pxW = widthPt * scale
        let pxH = heightPt * scale
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxW,
            pixelsHigh: pxH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: pxW * 4,
            bitsPerPixel: 32
        ))
        rep.size = NSSize(width: widthPt, height: heightPt)
        return rep
    }

    private static func renderKind(_ kind: SidebarGlyphs.Kind, pointSize: Int, scale: Int = 2) throws -> NSBitmapImageRep {
        let rep = try makeBitmap(widthPt: pointSize, heightPt: pointSize, scale: scale)
        let raw = try #require(NSGraphicsContext(bitmapImageRep: rep))
        let cg = raw.cgContext
        cg.saveGState()
        cg.translateBy(x: 0, y: CGFloat(pointSize))
        cg.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        SidebarGlyphs.drawKind(
            kind,
            in: CGRect(x: 0, y: 0, width: pointSize, height: pointSize),
            color: .white,
            context: cg
        )
        NSGraphicsContext.restoreGraphicsState()
        cg.restoreGState()
        return rep
    }

    private static func measure(
        rep: NSBitmapImageRep,
        xRange: Range<Int>,
        yRange: Range<Int>,
        alphaThreshold: CGFloat = 0.05
    ) -> IconMetrics? {
        var visibleCount = 0
        var minPx = Int.max
        var maxPx = Int.min
        var minPy = Int.max
        var maxPy = Int.min
        var borderHits = 0
        var hits: [(Int, Int)] = []

        for py in yRange {
            for px in xRange {
                guard let color = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB),
                      color.alphaComponent > alphaThreshold else { continue }
                visibleCount += 1
                minPx = min(minPx, px)
                maxPx = max(maxPx, px)
                minPy = min(minPy, py)
                maxPy = max(maxPy, py)
                hits.append((px, py))
                if px == xRange.lowerBound || px == xRange.upperBound - 1
                    || py == yRange.lowerBound || py == yRange.upperBound - 1 {
                    borderHits += 1
                }
            }
        }
        guard visibleCount > 0 else { return nil }
        let scale = max(1, Int((CGFloat(rep.pixelsWide) / max(1, rep.size.width)).rounded()))
        let wallWidth = max(1, 2 * scale)
        let leftRows = Set(hits.filter { $0.0 < minPx + wallWidth }.map(\.1)).count
        let rightRows = Set(hits.filter { $0.0 > maxPx - wallWidth }.map(\.1)).count
        return IconMetrics(
            visibleCount: visibleCount,
            minPx: minPx,
            maxPx: maxPx,
            minPy: minPy,
            maxPy: maxPy,
            borderHits: borderHits,
            leftWallRows: leftRows,
            rightWallRows: rightRows
        )
    }

    private static func makeStyle() -> TranscriptProseStyle {
        let pane = AgentPaneStyle.current
        let prose = AgentProseStyle(
            bodySize: pane.bodySize,
            lineSpacing: pane.lineSpacing,
            blockSpacing: pane.blockSpacing,
            itemSpacing: pane.itemSpacing,
            foreground: pane.foreground,
            strongWeight: pane.strongWeight,
            typeface: pane.typeface,
            componentSpacing: AgentContentSpacing.component,
            strongForeground: pane.strongForeground
        )
        return TranscriptProseStyle(
            prose: prose,
            columnWidth: pane.columnWidth,
            margin: 16,
            inset: 4,
            gap: pane.componentSpacing
        )
    }

    @Test("SidebarGlyphs.drawKind 按目标 rect 等比缩放，13pt 无裁切且 16pt 侧栏几何不变")
    func drawKindScalesInside13ptRectAndKeeps16ptSidebarGeometry() throws {
        let kinds: [SidebarGlyphs.Kind] = [.terminal, .agent, .web, .document]
        for kind in kinds {
            let rep13 = try Self.renderKind(kind, pointSize: 13, scale: 2)
            let metrics = try #require(
                Self.measure(rep: rep13, xRange: 0..<26, yRange: 0..<26),
                "Expected non-empty pixels for \(kind) in 13x13"
            )
            #expect(metrics.visibleCount > 20)
            #expect(metrics.borderHits == 0, "Kind \(kind) clipped outer 1px border of 13pt bitmap")
            if kind == .terminal {
                let leftMargin = metrics.minPx
                let rightMargin = 25 - metrics.maxPx
                #expect(abs(leftMargin - rightMargin) <= 1)
                #expect(metrics.leftWallRows >= 10)
                #expect(metrics.rightWallRows >= 10)
                #expect(abs(metrics.leftWallRows - metrics.rightWallRows) <= 2)
            }
        }

        let rep16 = try Self.renderKind(.terminal, pointSize: 16, scale: 2)
        let metrics16 = try #require(Self.measure(rep: rep16, xRange: 0..<32, yRange: 0..<32))
        #expect(metrics16.borderHits == 0)
        #expect(abs(metrics16.minPx - (31 - metrics16.maxPx)) <= 1)
        #expect(metrics16.leftWallRows >= 12)
        #expect(metrics16.rightWallRows >= 12)
        #expect(abs(metrics16.leftWallRows - metrics16.rightWallRows) <= 2)
    }

    @Test("展开与收起的命令组标题都完整绘制 13pt 终端图标且无右/下边裁切")
    func toolGroupHeaderViewsRenderComplete13ptTerminalIcon() throws {
        let style = Self.makeStyle()
        let headline = "Reasoning steps: 1 · Commands run: 2"
        let width: CGFloat = 400

        let groupView = TranscriptToolGroupView(frame: NSRect(x: 0, y: 0, width: width, height: 32))
        groupView.appearance = NSAppearance(named: .darkAqua)
        let group = TranscriptRowSnapshot.ToolGroup(
            key: 1,
            expanded: true,
            headline: headline,
            hasCommand: true,
            failed: 0,
            active: false,
            current: nil,
            entries: []
        )
        let groupHeight = groupView.configure(group: group, style: style, callbacks: TranscriptRowCallbacks(), width: width)
        groupView.frame = NSRect(x: 0, y: 0, width: width, height: groupHeight)
        groupView.layoutSubtreeIfNeeded()

        let collapsedHeader = TranscriptCollapsedToolHeader()
        collapsedHeader.appearance = NSAppearance(named: .darkAqua)
        let collapsedHeight = collapsedHeader.configure(headline: headline, hasCommand: group.hasCommand, failed: 0, style: style) {}
        collapsedHeader.frame = NSRect(x: 0, y: 0, width: width, height: collapsedHeight)
        collapsedHeader.layoutSubtreeIfNeeded()

        for (label, view, rowHeight) in [
            ("TranscriptToolGroupView", groupView as NSView, groupHeight),
            ("TranscriptCollapsedToolHeader", collapsedHeader as NSView, collapsedHeight),
        ] {
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            let scale = CGFloat(rep.pixelsWide) / max(1, view.bounds.width)
            let stripStart = max(0, Int(floor(4 * scale)))
            let stripEnd = min(rep.pixelsWide, Int(ceil(22 * scale)))
            let rowEnd = min(rep.pixelsHigh, Int(ceil(rowHeight * scale)))
            let metrics = try #require(
                Self.measure(rep: rep, xRange: stripStart..<stripEnd, yRange: 0..<rowEnd, alphaThreshold: 0.15),
                "Missing icon pixels in \(label)"
            )
            let minXPt = Double(metrics.minPx) / Double(scale)
            let maxXPt = Double(metrics.maxPx + 1) / Double(scale)
            #expect(minXPt >= 4.0, "\(label) icon spilled left of 4pt: \(minXPt)")
            #expect(maxXPt <= 17.0, "\(label) icon spilled past 13pt slot [4, 17]: \(maxXPt)")
            let leftMarginPt = minXPt - 4.0
            let rightMarginPt = 17.0 - maxXPt
            #expect(abs(leftMarginPt - rightMarginPt) <= 1.0, "\(label) icon asymmetric in 13pt slot: L=\(leftMarginPt) R=\(rightMarginPt)")
            #expect(metrics.leftWallRows > 0 && metrics.rightWallRows > 0)
            let minWall = min(metrics.leftWallRows, metrics.rightWallRows)
            let maxWall = max(metrics.leftWallRows, metrics.rightWallRows)
            #expect(Double(minWall) >= Double(maxWall) * 0.75, "\(label) wall mismatch: left=\(metrics.leftWallRows) right=\(metrics.rightWallRows)")
        }
    }
}
