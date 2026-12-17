import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=files app/.build/debug/Context
/// ```
///
///
enum FilesProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let box = ProbeSupport.probeScratch("files-probe")
        let sub = box.appendingPathComponent("src")
        defer { try? FileManager.default.removeItem(at: box) }
        do {
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            try "# notes\n".write(
                to: box.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8
            )
            try "secret\n".write(
                to: box.appendingPathComponent(".env"), atomically: true, encoding: .utf8
            )
            try "fn main() {}\n".write(
                to: sub.appendingPathComponent("main.rs"), atomically: true, encoding: .utf8
            )
        } catch {
            print("✗ 造不出探针目录：\(error)")
            return false
        }

        let browser = FileBrowser(path: box.path)
        var newTerminalIn: String?
        let view = FilesView(browser: browser) { newTerminalIn = $0 }

        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 620, height: 520),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let hosting = NSHostingView(rootView: view)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        pump(0.2)
        check(
            hosting.fittingSize.width > 0 && hosting.fittingSize.height > 0,
            "文件面板摆得出来", "fittingSize=\(hosting.fittingSize)"
        )

        await_ { await browser.refresh() }
        pump(0.2)
        check(browser.failure == nil, "读得动这个目录", browser.failure ?? "")
        check(
            browser.entries.contains { $0.name == "src" && $0.isDirectory },
            "子目录列出来了", browser.entries.map(\.name).description
        )
        check(
            browser.entries.contains { $0.name == "notes.md" },
            "文件列出来了", browser.entries.map(\.name).description
        )
        check(
            !browser.entries.contains { $0.name == ".env" },
            "隐藏文件默认不出现", browser.entries.map(\.name).description
        )

        hosting.layoutSubtreeIfNeeded()
        pump(0.1)
        let atRoot = pixels(hosting)
        check(
            (atRoot.map { colorCount($0) } ?? 0) > 3,
            "面板真的画出了东西，不是一片空白",
            "颜色数=\(atRoot.map { colorCount($0) } ?? 0)"
        )

        guard let src = browser.entries.first(where: { $0.name == "src" }) else {
            print("✗ 没有 src 可进")
            return false
        }
        await_ { await browser.open(src) }
        pump(0.2)
        hosting.layoutSubtreeIfNeeded()
        pump(0.1)
        check(Files.normalize(browser.directory) == Files.normalize(sub.path), "进得去子目录")
        check(browser.canGoUp, "进去之后能往上回")
        let inSub = pixels(hosting)
        check(
            atRoot?.representation(using: .png, properties: [:])
                != inSub?.representation(using: .png, properties: [:]),
            "进子目录之后画面真的跟着变了"
        )

        await_ { await browser.goUp() }
        pump(0.2)
        check(Files.normalize(browser.directory) == Files.normalize(box.path), "回得到上一级")
        check(!browser.canGoUp, "回到根之后不再往上", browser.directory)

        await_ { await browser.open(src) }
        pump(0.1)
        view.onNewTerminal(browser.directory)
        check(
            newTerminalIn.map { Files.normalize($0) } == Files.normalize(sub.path),
            "在这儿新建终端给的是当前目录", newTerminalIn ?? "nil"
        )


        if let rs = browser.entries.first(where: { $0.name == "main.rs" }) {
            await_ { await browser.open(rs) }
            hosting.layoutSubtreeIfNeeded()
            pump(0.2)
            check(
                prose(in: hosting).isEmpty, "源码走等宽原文，不按 markdown 渲染",
                "树里有 \(prose(in: hosting).count) 只正文视图"
            )
        } else {
            check(false, "src 里没有 main.rs")
        }

        browser.closeViewing()
        hosting.layoutSubtreeIfNeeded()
        pump(0.3)
        check(
            prose(in: hosting).isEmpty && browser.viewing == nil,
            "关掉之后回到目录列表，正文视图让位了",
            "树里还剩 \(prose(in: hosting).count) 只"
        )

        await_ { await browser.goUp() }
        pump(0.2)
        if let notes = browser.entries.first(where: { $0.name == "notes.md" }) {
            await_ { await browser.open(notes) }
            hosting.layoutSubtreeIfNeeded()
            pump(0.3)
            let views = prose(in: hosting)
            check(views.count == 1, "markdown 交给了面板那套正文渲染器", "树里有 \(views.count) 只")
            check(browser.viewing == notes.path, "点开一份文件之后，面板画的就是它",
                  "viewing=\(String(describing: browser.viewing))")
            let rendered = views.first?.string ?? ""
            check(
                rendered.contains("notes") && !rendered.contains("#"),
                "标题真的渲染成了标题（画出来的是「\(rendered.prefix(20))」）", rendered
            )
        } else {
            check(false, "根目录里没有 notes.md")
        }

        ok = DocumentTabProbe.run() && ok
        ok = ConfirmSheetProbe.run() && ok
        ok = ProjectProbe.run() && ok
        return ok
    }

    ///
    @MainActor
    private static func prose(in view: NSView) -> [AgentProseTextView] {
        var out: [AgentProseTextView] = []
        if let text = view as? AgentProseTextView { out.append(text) }
        for sub in view.subviews { out.append(contentsOf: prose(in: sub)) }
        return out
    }

    @MainActor
    private static func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(seconds))
    }

    ///
    @MainActor
    private static func await_(_ operation: @escaping @MainActor () async -> Void) {
        var done = false
        Task { await operation(); done = true }
        let deadline = Date().addingTimeInterval(10)
        while !done, Date() < deadline { pump(0.02) }
    }

    ///
    @MainActor
    private static func pixels(_ view: NSView) -> NSBitmapImageRep? {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private static func colorCount(_ rep: NSBitmapImageRep, cap: Int = 64) -> Int {
        guard let data = rep.bitmapData else { return 0 }
        var seen = Set<UInt32>()
        let total = rep.bytesPerRow * rep.pixelsHigh
        var i = 0
        while i + 3 < total {
            seen.insert(
                UInt32(data[i]) << 16 | UInt32(data[i + 1]) << 8 | UInt32(data[i + 2])
            )
            if seen.count >= cap { return seen.count }
            i += 4
        }
        return seen.count
    }
}
