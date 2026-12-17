import AppKit
import TexoCore
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=mdbig app/.build/debug/Context
/// ```
///
enum MarkdownDocumentProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let text: String
        let own = ProcessInfo.processInfo.environment["TEXO_MDBIG"] != nil
        if let path = ProcessInfo.processInfo.environment["TEXO_MDBIG"] {
            guard let s = try? String(contentsOfFile: path, encoding: .utf8) else {
                print("✗ 读不了 \(path)")
                return false
            }
            text = s
        } else {
            text = sample(sections: 1500)
        }
        let bytes = text.utf8.count
        print("  · 文档 \(Files.humanSize(bytes))")
        check(bytes > Files.previewLimit, "比普通文本的上限大", "\(bytes)")
        check(bytes <= Files.markdownPreviewLimit, "在 markdown 的上限以内", "\(bytes)")

        var t = Date()
        let built = MarkdownDocumentView.build(text)
        let buildTime = Date().timeIntervalSince(t)
        print("  · 生成属性串 \(ms(buildTime))（后台）")
        check(built.text.length > 0, "生成出了东西")
        if !own { check(built.decorations.contains { $0.kind == .rule }, "分隔线排进来了") }
        var tableCells = 0
        built.text.enumerateAttribute(
            .paragraphStyle, in: NSRange(location: 0, length: min(built.text.length, 200_000))
        ) { value, _, _ in
            if let p = value as? NSParagraphStyle, p.textBlocks.first is NSTextTableBlock {
                tableCells += 1
            }
        }
        if !own { check(tableCells > 0, "表格排成了 NSTextTable") }

        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 720, height: 800),
            styleMask: [.titled], backing: .buffered, defer: false)
        let hosting = NSHostingView(
            rootView: MarkdownDocumentView(text: text)
                .frame(width: 720, height: 800)
                .background(AppTheme.canvas))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()

        guard let scroll = find(NSScrollView.self, in: hosting),
              let doc = scroll.documentView as? AgentProseTextView
        else {
            print("✗ 找不到文档那只 text view")
            return false
        }
        let deadline = Date().addingTimeInterval(30)
        while doc.textStorage?.length != built.text.length, Date() < deadline { pump(0.02) }
        check(doc.textStorage?.length == built.text.length, "内容摆上去了",
              "\(doc.textStorage?.length ?? -1) vs \(built.text.length)")

        t = Date()
        doc.textStorage?.setAttributedString(NSAttributedString())
        doc.apply(.empty)
        doc.apply(built)
        hosting.layoutSubtreeIfNeeded()
        hosting.display()
        let firstFrame = Date().timeIntervalSince(t)
        print("  · 摆上去到画完第一屏 \(ms(firstFrame))（主线程）")
        check(firstFrame < 0.5, "第一屏不卡", ms(firstFrame))
        shoot(hosting, "/tmp/mdbig-top.png")

        for (name, fraction) in [("mid", 0.5), ("end", 1.0)] {
            t = Date()
            let reach = max(0, doc.frame.height - scroll.contentView.bounds.height)
            doc.scroll(NSPoint(x: 0, y: reach * fraction))
            hosting.display()
            let took = Date().timeIntervalSince(t)
            print("  · 滚到 \(name) \(ms(took))，文档高 \(Int(doc.frame.height))")
            check(took < 1.0, "滚到 \(name) 不卡", ms(took))
            shoot(hosting, "/tmp/mdbig-\(name).png")
        }
        check(doc.frame.height > 10_000, "文档撑得出高度", "\(doc.frame.height)")
        window.orderOut(nil)
        return ok
    }

    static func sample(sections: Int) -> String {
        var out = "# 大文档探针\n\n"
        for i in 1 ... sections {
            out += """
            ## 第 \(i) 节 · 调查记录

            这是第 \(i) 段正文，带 **粗体**、*斜体*、`行内码` 和一条[链接](https://example.com/\(i))。\
            中文和 English 混排，一行写得长一点好看折行效果：TextKit 只排看得见的那一屏，滚到哪儿排到哪儿。

            - 第一条要点
            - 第二条要点，带 `code`
            1. 有序一
            2. 有序二

            > 引用一段话，第 \(i) 节。

            ```swift
            func section\(i)() -> Int {
                return \(i) * 2
            }
            ```

            | 指标 | 数值 | 说明 |
            |---|---|---|
            | 延迟 | \(i) ms | `p50` |
            | 吞吐 | \(i * 10) | **峰值** |

            ---


            """
        }
        return out
    }

    private static func ms(_ t: TimeInterval) -> String { "\(Int(t * 1000)) ms" }

    @MainActor
    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let v = view as? T { return v }
        for sub in view.subviews { if let f = find(type, in: sub) { return f } }
        return nil
    }

    @MainActor
    private static func shoot(_ view: NSView, _ path: String) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
        print("  · 画在 \(path)")
    }

    @MainActor
    private static func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(seconds))
    }
}
