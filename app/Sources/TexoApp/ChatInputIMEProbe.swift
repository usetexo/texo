import AppKit
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=imeplaceholder app/.build/debug/Context
/// ```
///
///
enum ChatInputIMEProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10_000, y: -10_000),
                                size: NSSize(width: 420, height: 60)),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let draft = IMEDraft()
        let hosting = NSHostingView(rootView: IMEHarness(draft: draft))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        ProbeSupport.settle(0.4)

        guard let field = textView(in: hosting) else {
            check(false, "找得到输入框", "窗口里没有 NSTextView")
            return false
        }
        window.makeFirstResponder(field)
        let none = NSRange(location: NSNotFound, length: 0)

        func placeholderInk() -> Int {
            ProbeSupport.settle(0.2)
            return inkRightOf(80, in: hosting)
        }

        let empty = placeholderInk()
        check(empty > 50, "空框时灰字画出来了（右半边 \(empty) 个墨点）", "右半边没墨，这把尺子量不出东西")

        field.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
        let composing = placeholderInk()
        check(field.hasMarkedText() && draft.text.isEmpty, "选字中：拼音在框里、没进 text", "marked=\(field.hasMarkedText()) text=\(draft.text)")
        check(composing == 0, "选字中灰字让位了", "右半边还有 \(composing) 个墨点")

        field.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: none)
        field.unmarkText()
        let cancelled = placeholderInk()
        check(cancelled > 50, "选字取消（清空拼音）后灰字回来了", "右半边 \(cancelled) 个墨点")

        field.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
        field.insertText("你", replacementRange: none)
        let committed = placeholderInk()
        check(draft.text == "你", "确认候选后字进了 text", "text=\(draft.text)")
        check(committed == 0, "有字时没有灰字", "右半边 \(committed) 个墨点")

        draft.text = ""
        let cleared = placeholderInk()
        check(cleared > 50, "发送清空后灰字回来了", "右半边 \(cleared) 个墨点")

        window.orderOut(nil)
        return ok
    }

    @MainActor
    private static func inkRightOf(_ x: CGFloat, in view: NSView) -> Int {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return -1 }
        view.cacheDisplay(in: view.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / view.bounds.width
        guard let bg = rep.colorAt(x: rep.pixelsWide - 1, y: rep.pixelsHigh - 1) else { return -1 }
        var count = 0
        for py in 0 ..< rep.pixelsHigh {
            for px in Int(x * scale) ..< rep.pixelsWide {
                guard let c = rep.colorAt(x: px, y: py) else { continue }
                let d = abs(c.redComponent - bg.redComponent) + abs(c.greenComponent - bg.greenComponent)
                    + abs(c.blueComponent - bg.blueComponent)
                if d > 0.1 { count += 1 }
            }
        }
        return count
    }

    @MainActor
    private static func textView(in view: NSView) -> NSTextView? {
        if let found = view as? NSTextView { return found }
        for sub in view.subviews { if let found = textView(in: sub) { return found } }
        return nil
    }
}

@MainActor
private final class IMEDraft: ObservableObject {
    @Published var text = ""
}

private struct IMEHarness: View {
    @ObservedObject var draft: IMEDraft

    var body: some View {
        ChatInput(text: $draft.text, placeholder: "这一行灰字写得很长很长，好让右半边一定有墨", onSubmit: {})
            .frame(width: 400, height: 40)
            .padding(10)
            .background(Color.black)
    }
}
