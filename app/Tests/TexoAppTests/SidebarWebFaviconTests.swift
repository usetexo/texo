import AppKit
import Foundation
import Testing
import TexoCore
@testable import TexoApp

@MainActor
@Suite(.serialized, AppKitTestScope())
struct SidebarWebFaviconTests {
    private struct IconPixels {
        let visible: Int
        let orange: Int
        let maxChroma: Double
    }

    private static func solidOrangeIcon() throws -> FaviconStore.Icon {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 32 * 4, bitsPerPixel: 32
        ))
        rep.size = NSSize(width: 32, height: 32)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(srgbRed: 1.0, green: 0.45, blue: 0.0, alpha: 1.0).setFill()
        NSRect(x: 0, y: 0, width: 32, height: 32).fill()
        NSGraphicsContext.restoreGraphicsState()
        let png = try #require(rep.representation(using: .png, properties: [:]))
        return try #require(FaviconStore.decode(png))
    }

    private static func makeWebRowView(url: String) throws -> (view: SidebarNativeRowView, item: SidebarNativeItem) {
        let session = try #require(ProbeSupport.fakeSession(
            id: "web-favicon-test",
            socket: "/tmp/texo-web-favicon-test.sock",
            pid: 0,
            kind: .webPage(url),
            title: "Favicon Test"
        ))
        let snapshot = SidebarRowSnapshot(
            row: Tree.Row(node: .session(session), depth: 0),
            note: "",
            showsOpenedChange: false,
            selected: false,
            changeCount: 0,
            pendingCount: 0,
            expanded: false,
            inRightColumn: false,
            session: .empty,
            machineLabel: nil,
            folder: nil
        )
        let view = SidebarNativeRowView(frame: NSRect(x: 0, y: 0, width: 260, height: SidebarNativeMetrics.row))
        view.appearance = NSAppearance(named: .darkAqua)
        return (view, .row(snapshot))
    }

    private static func renderIconPixels(_ view: SidebarNativeRowView) throws -> IconPixels {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / max(1, view.bounds.width)
        let iconRect = CGRect(
            x: SidebarNativeMetrics.inset + SidebarNativeMetrics.lead,
            y: SidebarNativeMetrics.row / 2 - 8,
            width: 16,
            height: 16
        )
        var visible = 0
        var orange = 0
        var maxChroma = 0.0
        for py in Int(iconRect.minY * scale)..<Int(iconRect.maxY * scale) {
            for px in Int(iconRect.minX * scale)..<Int(iconRect.maxX * scale) {
                guard let color = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB),
                      color.alphaComponent > 0.1 else { continue }
                visible += 1
                let r = Double(color.redComponent)
                let g = Double(color.greenComponent)
                let b = Double(color.blueComponent)
                maxChroma = max(maxChroma, max(r, g, b) - min(r, g, b))
                if r - b > 0.25 { orange += 1 }
            }
        }
        return IconPixels(visible: visible, orange: orange, maxChroma: maxChroma)
    }

    @Test("AppKit 侧栏网页行有 favicon 时画站点图标并切圆角，无 favicon 时退回单色地球仪")
    func webRowDrawsSiteFaviconAndFallsBackToGlobe() throws {
        let orangeIcon = try Self.solidOrangeIcon()
        #expect(orangeIcon.isFilledSquare)
        let (view, item) = try Self.makeWebRowView(url: "https://favicon-test.example/")

        // 1. No favicon -> monochrome globe fallback (dark SidebarInk.muted #A3ABB8 has ~0.08-0.10 cool-slate chroma).
        var extras = SidebarRowExtras()
        extras.favicon = nil
        view.configure(item, extras: extras)
        let fallbackPixels = try Self.renderIconPixels(view)
        #expect(fallbackPixels.visible > 0)
        #expect(fallbackPixels.orange == 0)
        #expect(fallbackPixels.maxChroma < 0.12)

        // 2. Filled-square favicon -> saturated orange pixels with rounded corners clipped.
        extras.favicon = orangeIcon
        view.configure(item, extras: extras)
        let clippedPixels = try Self.renderIconPixels(view)
        #expect(clippedPixels.orange > 20)

        extras.favicon = FaviconStore.Icon(image: orangeIcon.image, isFilledSquare: false)
        view.configure(item, extras: extras)
        let fullPixels = try Self.renderIconPixels(view)
        #expect(clippedPixels.orange < fullPixels.orange)
        #expect(Double(clippedPixels.orange) > Double(fullPixels.orange) * 0.80)

        // 3. Clearing favicon -> falls back to monochrome globe again.
        extras.favicon = nil
        view.configure(item, extras: extras)
        let revertedPixels = try Self.renderIconPixels(view)
        #expect(revertedPixels.visible > 0)
        #expect(revertedPixels.orange == 0)
        #expect(revertedPixels.maxChroma < 0.12)
    }
}
