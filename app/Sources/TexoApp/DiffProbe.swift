import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=diff app/.build/debug/Context
/// ```
///
enum DiffProbe {
    private static let patch = """
    diff --git a/app/x.swift b/app/x.swift
    index 4d038aa..90ab400 100644
    --- a/app/x.swift
    +++ b/app/x.swift
    @@ -10,5 +10,6 @@ func load() {
         let dir = session.directory
    -    let files = changesByDir[dir]
    +    let files = SessionChanges.visible(dir)
    +    log("中文也要对得齐", files.count)
         return files
     }
    @@ -60,3 +61,3 @@ func save() {
         write()
    -    done(false)
    +    done(true)
    """

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let files = UnifiedDiff.parse(patch)
        check(files.count == 1 && files[0].hunks.count == 2, "那份 patch 解得开")
        let built = DiffRenderer.build(files)

        let size = NSSize(width: 720, height: 460)
        var copied: String?
        //
        let feed = Feed(built: built)
        let host = NSHostingView(rootView: AnyView(
            ProbeHost(feed: feed).frame(width: size.width, height: size.height)
        ))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.3))
        feed.built = built
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.4))

        guard let text = find(SelectableTextView.self, in: host),
              let gutter = find(DiffGutter.self, in: host)
        else {
            check(false, "摆得出正文和行号槽")
            return false
        }

        //
        if let layout = text.layoutManager, let container = text.textContainer {
            let lines = built.rows.count
            var worst: (row: Int, drift: CGFloat) = (0, 0)
            let ns = built.body.string as NSString
            var index = 0
            for row in 0 ..< lines {
                let range = ns.lineRange(for: NSRange(location: index, length: 0))
                let rect = layout.boundingRect(
                    forGlyphRange: layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil),
                    in: container
                )
                let expected = CGFloat(row) * DiffRenderer.lineHeight
                let drift = abs(rect.minY - expected)
                if drift > worst.drift { worst = (row, drift) }
                index = NSMaxRange(range)
                if index >= ns.length { break }
            }
            check(
                worst.drift < 1,
                "\(lines) 行下来，行号和正文一行都没错开",
                "第 \(worst.row) 行差了 \(String(format: "%.1f", worst.drift)) 点"
            )
        } else {
            check(false, "问得到 TextKit 的行位置")
        }

        //
        check(
            text.string.contains("SessionChanges.visible"),
            "内容真的进到 text view 里了",
            "text view 里现在有 \(text.string.count) 个字符"
        )

        //
        let body = built.body.string
        check(
            !body.contains("\n10 ") && !body.contains("11  12"),
            "行号没混进正文 —— 复制出去的是干净的 patch"
        )
        //
        let signed = body.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.hasPrefix("+") || $0.hasPrefix("-") }
        check(
            signed.isEmpty,
            "正文里没有 + / − 前缀 —— 拖选圈不进去",
            "还有 \(signed.count) 行带着，例如「\(signed.first ?? "")」"
        )
        check(
            body.contains("\n    let files = SessionChanges.visible(dir)"),
            "去掉前缀之后，代码的缩进一格没少"
        )
        let marks = built.rows.filter { $0.sign != nil }
        check(marks.count == 5, "增删那几行的记号交给了行号槽", "槽里记着 \(marks.count) 个")

        if let shot = Bitmap(view: host) {
            let path = "/tmp/texo-diff.png"
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                    print("  （这一屏画在 \(path)）")
                }
            }
            let removedRow = built.rows.firstIndex { $0.oldNumber == 11 } ?? 0
            let addedRow = built.rows.firstIndex { $0.newNumber == 11 } ?? 0
            let x = Int((DiffTextView.gutterWidth + 40) * shot.scale)
            func tint(_ row: Int) -> NSColor {
                let y = Int((8 + (CGFloat(row) + 0.5) * DiffRenderer.lineHeight) * shot.scale)
                let raw = shot.pixel(x: x, y: min(max(y, 0), shot.height - 1))
                return raw.usingColorSpace(.deviceRGB) ?? raw
            }
            let removed = tint(removedRow)
            let added = tint(addedRow)
            check(
                removed.redComponent > removed.greenComponent,
                "删掉那行的底是偏红的",
                String(format: "rgb(%.2f, %.2f, %.2f)", removed.redComponent, removed.greenComponent, removed.blueComponent)
            )
            check(
                added.greenComponent > added.redComponent,
                "新增那行的底是偏绿的",
                String(format: "rgb(%.2f, %.2f, %.2f)", added.redComponent, added.greenComponent, added.blueComponent)
            )
        } else {
            check(false, "这一屏画得出来")
        }

        //
        text.setSelectedRange(NSRange(location: 0, length: text.string.count))
        //
        let previous = NSPasteboard.general.string(forType: .string)
        defer {
            NSPasteboard.general.clearContents()
            if let previous { NSPasteboard.general.setString(previous, forType: .string) }
        }
        text.copy(nil)
        let copiedAll = NSPasteboard.general.string(forType: .string) ?? ""
        let copiedLines = copiedAll.split(separator: "\n", omittingEmptySubsequences: false)
        let dirty = copiedLines.filter { $0.hasPrefix("+") || $0.hasPrefix("-") }
        check(
            dirty.isEmpty,
            "复制出去的每一行都不带 + / − 前缀",
            "还有 \(dirty.count) 行带着，例如「\(dirty.first ?? "")」"
        )
        check(
            !copiedAll.contains("中间还有"),
            "「中间还有 N 行」那条不会被复制出去"
        )
        check(
            !copiedAll.contains("@@"),
            "`@@` 段头不会被复制出去",
            "复制出来里还有：\(copiedAll.split(separator: "\n").first { $0.contains("@@") } ?? "")"
        )
        check(
            copiedAll.contains("\n\n"),
            "跳过段头之后补了一个空行，两段代码不会粘在一起"
        )
        check(
            copiedAll.contains("    let files = SessionChanges.visible(dir)"),
            "剥掉前缀之后，代码本身完好（缩进也在）"
        )
        if let mid = text.string.range(of: "log(\"中文") {
            let offset = text.string.distance(from: text.string.startIndex, to: mid.lowerBound)
            text.setSelectedRange(NSRange(location: offset, length: 6))
            text.copy(nil)
            let partial = NSPasteboard.general.string(forType: .string) ?? ""
            check(
                partial.hasPrefix("log("),
                "从半行中间选起时，不会把人家的第一个字符吃掉",
                "选出来的是「\(partial)」"
            )
        }

        //
        text.setSelectedRange(NSRange(location: 0, length: min(120, body.count)))
        copied = text.attributedSubstring(forProposedRange: text.selectedRange(), actualRange: nil)?.string
        check(
            (copied?.contains("\n") ?? false),
            "拖一次能选中好几行（不是一行一个选区）",
            "选出来的是「\(copied ?? "")」"
        )

        if let rep = gutter.bitmapImageRepForCachingDisplay(in: gutter.bounds) {
            gutter.cacheDisplay(in: gutter.bounds, to: rep)
            let background = rep.colorAt(x: 2, y: 2)
            var inked = 0
            for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
                for x in stride(from: 0, to: rep.pixelsWide, by: 2) {
                    if let c = rep.colorAt(x: x, y: y), let bg = background,
                       abs(c.brightnessComponent - bg.brightnessComponent) > 0.06
                    {
                        inked += 1
                    }
                }
            }
            check(inked > 50, "行号槽上真的有数字", "只数到 \(inked) 个不是底色的点")
        } else {
            check(false, "行号槽画得出来")
        }

        //
        check(
            body.contains("中间还有"),
            "两段之间画了「中间还有 N 行」"
        )
        check(
            built.rows.contains { $0.isGap },
            "那一条在行号表里也占一格 —— 不占的话它后面每一行的号都会错一位"
        )

        return ok
    }

    ///
    @MainActor
    static func endToEnd() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let repo = ProbeSupport.probeScratch("diff-e2e")
        try? FileManager.default.removeItem(at: repo)
        try? FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }

        func git(_ args: [String]) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = repo
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            var env = ProcessInfo.processInfo.environment
            env["GIT_AUTHOR_NAME"] = "t"; env["GIT_AUTHOR_EMAIL"] = "t@t"
            env["GIT_COMMITTER_NAME"] = "t"; env["GIT_COMMITTER_EMAIL"] = "t@t"
            p.environment = env
            try? p.run()
            p.waitUntilExit()
        }
        let file = repo.appendingPathComponent("x.swift")
        try? "let a = 1\nlet b = 2\nlet c = 3\n".write(to: file, atomically: true, encoding: .utf8)
        git(["init", "-q", "."])
        git(["add", "."])
        git(["commit", "-qm", "init"])
        try? "let a = 1\nlet b = 22222\nlet c = 3\nlet d = 4\n"
            .write(to: file, atomically: true, encoding: .utf8)

        let model = DiffModel(cwd: repo.path, client: LocalGit())
        let change = FileChange(path: "x.swift", status: .modified, repoRoot: repo.path)
        let size = NSSize(width: 700, height: 420)
        let host = NSHostingView(rootView: AnyView(
            DiffView(model: model, file: change, cwd: repo.path, session: "probe")
                .frame(width: size.width, height: size.height)
        ))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        for _ in 0 ..< 40 {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
            if let text = find(SelectableTextView.self, in: host), !text.string.isEmpty { break }
        }

        guard let text = find(SelectableTextView.self, in: host) else {
            check(false, "端到端：摆得出正文")
            return false
        }
        check(
            text.string.contains("22222"),
            "端到端：走完 DiffModel 之后，内容进到了 text view",
            "text view 里只有 \(text.string.count) 个字符"
        )
        if let shot = Bitmap(view: host) {
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: "/tmp/texo-diff-e2e.png"))
                    print("  （端到端这一屏画在 /tmp/texo-diff-e2e.png）")
                }
            }
            //
            let background = shot.pixel(x: 4, y: shot.height - 4)
            var inked = 0
            let left = Int((DiffTextView.gutterWidth + 6) * shot.scale)
            let top = Int(40 * shot.scale)
            for y in stride(from: top, to: shot.height, by: 3) {
                for x in stride(from: left, to: shot.width, by: 3) {
                    if shot.pixel(x: x, y: y).brightnessComponent
                        - background.brightnessComponent > 0.08 { inked += 1 }
                }
            }
            check(inked > 60, "端到端：正文那半边真的画了东西", "只数到 \(inked) 个亮点")
        }
        return ok
    }

    @MainActor private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let hit = view as? T { return hit }
        for sub in view.subviews {
            if let hit = find(type, in: sub) { return hit }
        }
        return nil
    }
}


@MainActor
private final class Feed: ObservableObject {
    @Published var built: DiffRenderer.Built
    init(built: DiffRenderer.Built) {
        self.built = DiffRenderer.Built(body: NSAttributedString(), rows: [])
        _ = built
    }
}

private struct ProbeHost: View {
    @ObservedObject var feed: Feed

    var body: some View {
        DiffTextView(built: feed.built, expand: {}, copyReference: { _ in }, openInEditor: { _ in })
    }
}
