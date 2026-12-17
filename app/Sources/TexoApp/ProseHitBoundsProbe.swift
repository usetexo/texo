import AppKit

/// Reproduce unclipped NSTextView visible rectangles without opening a window
/// or injecting system input. Exercises the real cursor routing entry point.
enum ProseHitBoundsProbe {
    @MainActor private final class Root: NSView {
        var hits = 0
        weak var lastHit: NSView?
        override func hitTest(_ point: NSPoint) -> NSView? {
            hits += 1
            let hit = super.hitTest(point)
            lastHit = hit
            return hit
        }
    }

    @MainActor static func run() -> Bool {
        let root = Root(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        let window = ProbeSupport.OffscreenWindow(contentRect: root.frame.offsetBy(dx: -10000, dy: -10000),
            styleMask: [], backing: .buffered, defer: false)
        window.contentView = root
        let scroll = NSScrollView(frame: NSRect(x: 300, y: 20, width: 600, height: 650))
        root.addSubview(scroll)
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 3000))
        scroll.documentView = document
        let row = NSView(frame: NSRect(x: 0, y: 100, width: 600, height: 100))
        document.addSubview(row)
        let text = AgentProseTextView()
        text.isVerticallyResizable = false
        text.frame = NSRect(x: 70, y: 10, width: 460, height: 80)
        row.addSubview(text)
        func cursor(at point: NSPoint) {
            let event = NSEvent.mouseEvent(with: .mouseMoved, location: text.convert(point, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
            root.hits = 0; root.lastHit = nil
            text.cursorUpdate(with: event)
        }
        var ok = true
        func check(_ name: String, _ passed: Bool) {
            print("\(passed ? "PASS" : "FAIL") \(name)"); ok = ok && passed
        }
        let outside = NSPoint(x: text.bounds.midX, y: text.bounds.maxY + 50)
        check("fixture exposes visible space outside the prose bounds",
              text.visibleRect.contains(outside) && !text.bounds.contains(outside))
        cursor(at: outside)
        check("cursor events over a different row skip whole-window hit testing", root.hits == 0)
        let inside = NSPoint(x: text.bounds.midX, y: text.bounds.midY)
        cursor(at: inside)
        check("cursor events inside prose retain exact window routing", root.hits == 1 && root.lastHit === text)
        let button = NSButton(frame: NSRect(x: text.frame.midX - 10, y: text.frame.midY - 10, width: 20, height: 20))
        row.addSubview(button)
        cursor(at: inside)
        check("an overlapping control still wins the window hit test", root.hits == 1 && root.lastHit === button)
        row.isHidden = true
        cursor(at: inside)
        check("hidden prose skips whole-window hit testing", root.hits == 0)
        NSCursor.arrow.set()
        return ok
    }
}
