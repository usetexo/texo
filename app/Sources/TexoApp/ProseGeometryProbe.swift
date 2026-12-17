import AppKit

/// An already laid-out long chat message must not query every code block's
/// glyph bounds again when only its viewport changes.
enum ProseGeometryProbe {
    @MainActor static func run() -> Bool {
        var ok = true
        func check(_ value: Bool, _ label: String) {
            print("\(value ? "PASS" : "FAIL") \(label)"); ok = ok && value
        }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 640))
        let text = AgentProseTextView()
        text.isVerticallyResizable = false
        let blocks: [AgentMarkdown.Block] = (0..<80).flatMap { i in
            [.paragraph("代码示例 \(i)"), .code("echo \(i)\n" + String(repeating: "printf '长消息滚动中的代码块'\n", count: i == 0 ? 1000 : 3))]
        }
        text.apply(AgentProse.build(blocks, style: MarkdownDocumentView.style))
        text.frame = NSRect(origin: .zero, size: text.measure(width: 520))
        text.frame.size.width = 520
        scroll.documentView = text
        let window = ProbeSupport.OffscreenWindow(contentRect: scroll.frame.offsetBy(dx: -10000, dy: -10000),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scroll; window.orderFront(nil)
        defer { window.orderOut(nil) }
        scroll.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.2)
        text.needsLayout = true; text.layoutSubtreeIfNeeded()
        func buttons() -> [AgentCodeCopyButton] {
            text.subviews.compactMap { $0 as? AgentCodeCopyButton }.sorted { $0.frame.minY < $1.frame.minY }
        }
        let original = buttons(), frames = buttons().map(\.frame)
        check(original.count == 80, "all nonlazy chat code blocks have copy controls")
        text.setSelectedRange(NSRange(location: 0, length: 5))
        let passes = text.codeGeometryPassCount
        var times: [Double] = []
        for step in 0..<240 {
            let start = ProcessInfo.processInfo.systemUptime
            let y = CGFloat(step < 120 ? step : 239 - step) * 45
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            text.needsLayout = true; scroll.layoutSubtreeIfNeeded()
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        check(buttons().map(ObjectIdentifier.init) == original.map(ObjectIdentifier.init)
              && buttons().map(\.frame) == frames && text.selectedRange() == NSRange(location: 0, length: 5),
              "viewport changes preserve copy controls, geometry and text selection")
        if ProcessInfo.processInfo.environment["TEXO_PROSE_CODE_GEOMETRY_CACHE"] != "0" {
            check(text.codeGeometryPassCount == passes, "viewport changes reuse nonlazy code geometry")
        }
        let sorted = times.sorted()
        print("METRIC prosegeometry " + String(decoding: try! JSONSerialization.data(withJSONObject: [
            "geometryPasses": text.codeGeometryPassCount - passes, "layoutP50MS": sorted[sorted.count / 2],
            "layoutP95MS": sorted[Int(Double(sorted.count - 1) * 0.95)], "layoutMaxMS": sorted.last!,
            "layoutTotalMS": times.reduce(0, +)]), as: UTF8.self))
        let region = NSRect(x: 0, y: 0, width: 520, height: 320)
        guard let bitmap = text.bitmapImageRepForCachingDisplay(in: region) else { return false }
        text.cacheDisplay(in: region, to: bitmap)
        let queries = text.decorationBoundsQueryCount
        let drawStart = ProcessInfo.processInfo.systemUptime
        for step in 0..<120 {
            let strip = region.offsetBy(dx: 0, dy: CGFloat(step % 60) * 25)
            text.setNeedsDisplay(strip, avoidAdditionalLayout: true)
            text.cacheDisplay(in: strip, to: bitmap)
        }
        print("METRIC prosegeometry-draw " + String(decoding: try! JSONSerialization.data(withJSONObject: [
            "drawMS": (ProcessInfo.processInfo.systemUptime - drawStart) * 1000,
            "boundsQueries": text.decorationBoundsQueryCount - queries]), as: UTF8.self))
        if ProcessInfo.processInfo.environment["TEXO_PROSE_CODE_GEOMETRY_CACHE"] != "0" {
            check(text.decorationBoundsQueryCount == queries, "scroll redraws reuse the long code block bounds")
        }
        if let file = ProcessInfo.processInfo.environment["TEXO_PROSE_GEOMETRY_SNAPSHOT"] {
            // Use a fresh bitmap: the timing loop reuses its destination for
            // different document strips and can leave old transparent pixels.
            if let snapshot = text.bitmapImageRepForCachingDisplay(in: region) {
                text.cacheDisplay(in: region, to: snapshot)
                try? snapshot.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
            }
        }
        text.setFrameSize(NSSize(width: 300, height: text.measure(width: 300).height))
        text.layoutSubtreeIfNeeded()
        check(text.codeGeometryPassCount > passes && buttons().first?.frame.minX != frames.first?.minX,
              "width changes recompute code geometry")
        var changed = text.built
        changed.decorations[0].code = "replacement clipboard value"
        text.apply(changed); text.layoutSubtreeIfNeeded()
        check(buttons().first?.code == "replacement clipboard value", "decoration-only updates refresh copy content")
        let smallSecondY = buttons()[1].frame.minY
        var larger = MarkdownDocumentView.style
        larger.bodySize += 4
        text.apply(AgentProse.build(blocks, style: larger))
        text.setFrameSize(NSSize(width: 300, height: text.measure(width: 300).height))
        text.layoutSubtreeIfNeeded()
        check(buttons()[1].frame.minY > smallSecondY, "font changes refresh later code positions")
        let oldX = buttons()[0].frame.minX
        text.textContainerInset.width += 8
        text.needsLayout = true; text.layoutSubtreeIfNeeded()
        check(buttons()[0].frame.minX != oldX, "container inset changes refresh copy positions")
        let beforeBackingChange = text.codeGeometryPassCount
        text.viewDidChangeBackingProperties(); text.layoutSubtreeIfNeeded()
        check(text.codeGeometryPassCount > beforeBackingChange, "backing change notification invalidates cached geometry")
        let lazyTarget = (buttons().dropFirst().first?.frame.minY ?? 2000) - 20
        text.lazyLayout = true
        text.needsLayout = true; text.layoutSubtreeIfNeeded()
        let lazyPasses = text.codeGeometryPassCount
        scroll.contentView.scroll(to: NSPoint(x: 0, y: lazyTarget))
        text.needsLayout = true; text.layoutSubtreeIfNeeded()
        check(text.codeGeometryPassCount > lazyPasses && !buttons().isEmpty && buttons().count < 80,
              "lazy documents still create controls for the newly visible range")
        return ok
    }
}
