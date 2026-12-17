import AppKit
import Foundation
import SwiftUI

///
/// ```sh
/// ```
///
enum AgentProseProbe {

    static let sample = """
        ## 发布前的三件事

        **要点**：构建树一律用 `scripts/prepare.sh --tree` 产出，别在原目录里编。细节见
        https://example.com/release/notes?v=2 这一条，或者 [部署手册](https://docs.example.com/deploy)。

        - 第一条：先 `git pull --rebase`，别从落后的原目录复制副本——这一句故意写长一点，
          好让它折行，看看第二行有没有跟第一行的文字对齐
        - 第二条：短的

        1. **加锁**：同一时刻只许一个 session 发同一个项目
        2. **校验**：工作区干净、HEAD 就是远端那条分支、CHANGELOG 里有待发布条目，这一条
           也故意写长，用来看序号那一列的悬挂缩进
        3. 收尾

        > 反过来会发出没进主分支的代码，线上和主分支就脱节了。

        ```sh
        BUILD=$(./scripts/prepare.sh texo --tree) && cd "$BUILD" && ./scripts/install.sh
        ```

        | 步骤 | 谁来做 |
        |---|---|
        | 构建 | `build.sh` |
        | 收尾 | 人 |

        ---

        收尾那一步谁也替不了。
        """

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
            print(condition ? "✓ \(name)" : "✗ \(name) —— \(detail())")
            ok = ok && condition
        }

        let style = AgentPaneStyle.current
        let size = NSSize(width: 520, height: 700)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }

        func render(_ markdown: String) -> [AgentProseTextView] {
            let hosting = NSHostingView(
                rootView: AgentMarkdownView(
                    text: markdown, bodySize: style.bodySize, lineSpacing: style.lineSpacing,
                    blockSpacing: style.blockSpacing, itemSpacing: style.itemSpacing,
                    foreground: style.foreground, strongWeight: style.strongWeight,
                    strongForeground: style.strongForeground
                ).frame(width: size.width, alignment: .topLeading))
            hosting.frame = NSRect(origin: .zero, size: size)
            window.contentView = hosting
            window.makeKeyAndOrderFront(nil)
            hosting.layoutSubtreeIfNeeded()
            ProbeSupport.settle(0.4)
            return proseViews(in: hosting)
        }

        let plain = """
            ## 标题这一行

            一段话，里面有 **粗体**、`行内码`，还有 https://example.com/x 一条网址。

            - 列表项甲
            - 列表项乙

            1. 有序的第一条
            2. 有序的第二条

            > 引用这一句

            ```sh
            echo 代码这一行
            ```

            收尾这一段。
            """
        let views = render(plain)
        check("没有表格的一条回复 = 一片文本（建了 \(views.count) 只）", views.count == 1,
              "建了 \(views.count) 只，跨块就选不过去了")
        guard let text = views.first else { return false }

        text.setSelectedRange(NSRange(location: 0, length: (text.string as NSString).length))
        let board = NSPasteboard.withUniqueName()
        board.declareTypes(text.writablePasteboardTypes, owner: nil)
        let wrote = text.writeSelection(to: board, types: text.writablePasteboardTypes)
        let copied = board.string(forType: .string) ?? ""
        let wanted = ["标题这一行", "粗体", "行内码", "列表项甲", "列表项乙",
                      "有序的第一条", "引用这一句", "echo 代码这一行", "收尾这一段。"]
        let missing = wanted.filter { !copied.contains($0) }
        check("一次拖过去，每一块的字都抄得出来（\(copied.count) 个字）",
              wrote && missing.isEmpty, "少了 \(missing)")
        check("抄出来的是真换行，不是把几行黏成一行",
              copied.components(separatedBy: "\n").count >= 8,
              "只有 \(copied.components(separatedBy: "\n").count) 行")
        check("列表的记号跟着一起走（粘出去仍看得出是列表）", copied.contains("•"))

        check("竖线和底色没被抄进去", !copied.contains("│") && !copied.contains("▌"))

        let managedFrame = text.frame
        let original = text.built
        let grown = AgentProse.build([.paragraph(String(repeating: "正文增量不能抢走宿主的尺寸控制权。\n", count: 160))],
                                     style: MarkdownDocumentView.style)
        text.apply(grown)
        check("正文更新不会自行改写 SwiftUI 分配的尺寸", text.frame == managedFrame)
        check("正文更新将原生全量排版留到宿主布局时", text.layoutManager.map {
            $0.firstUnlaidCharacterIndex() < grown.text.length
        } ?? false)
        let grownSize = text.measure(width: managedFrame.width)
        check("独立测量仍能报告增长后的完整高度", grownSize.height > managedFrame.height + 200)
        text.setFrameSize(NSSize(width: managedFrame.width, height: grownSize.height))
        if let manager = text.layoutManager, let container = text.textContainer {
            manager.ensureLayout(for: container)
            check("宿主应用新高度后末行不会被裁切", manager.usedRect(for: container).maxY
                  + text.textContainerOrigin.y <= text.bounds.maxY + 2)
        } else { check("宿主应用新高度后末行不会被裁切", false) }
        text.apply(original)
        text.setFrameSize(managedFrame.size)

        let code = "printf '%s\\n' \"$HOME/中文👋\"\n\n\t  echo '**literal**'  "
        let codeViews = render("正文。\n\n```sh\n\(code)\n```\n\n```\necho second\n```\n\n结尾。")
        guard let codeView = codeViews.first else { return false }
        func buttons() -> [AgentCodeCopyButton] {
            codeView.subviews.compactMap { $0 as? AgentCodeCopyButton }
                .sorted { $0.frame.minY < $1.frame.minY }
        }
        check("每块代码各有一个复制按钮", buttons().count == 2)
        func codeAreas() -> [NSTrackingArea] {
            codeView.trackingAreas.filter { $0.userInfo?["codeStart"] is Int }
        }
        codeView.updateTrackingAreas()
        let stableAreas = codeAreas()
        for _ in 0..<20 { codeView.updateTrackingAreas() }
        check("几何不变时复用代码悬停区域", !stableAreas.isEmpty
              && Set(stableAreas.map(ObjectIdentifier.init)) == Set(codeAreas().map(ObjectIdentifier.init)))
        if let first = buttons().first, let second = buttons().last {
            first.pasteboard = board
            second.pasteboard = board
            codeView.setSelectedRange(NSRange(location: 0, length: 3))
            first.performClick(nil)
            check("点击只复制本块原文，保留空白与 Unicode", board.string(forType: .string) == code)
            check("仅点击的按钮显示成功勾", first.isCopied && !second.isCopied && first.title.isEmpty)
            check("复制代码不改变原有正文选区", codeView.selectedRange() == NSRange(location: 0, length: 3))
            check("复制标签不混入正文", !codeView.string.contains("复制"))
            second.performClick(nil)
            check("第二块不会复制第一块或围栏", board.string(forType: .string) == "echo second")
            ProbeSupport.settle(2.2)
            check("成功反馈自动复原", !first.isCopied && !second.isCopied)

            codeView.setFrameSize(NSSize(width: 240, height: codeView.measure(width: 240).height))
            codeView.layoutSubtreeIfNeeded()
            check("窄窗口下按钮仍在代码块内", buttons().allSatisfy {
                $0.frame.minX >= 0 && $0.frame.maxX <= 240 && $0.frame.minY >= 0
            })
            check("尺寸改变后悬停区域仍按可见范围裁切", !codeAreas().isEmpty && codeAreas().allSatisfy { area in
                guard let start = area.userInfo?["codeStart"] as? Int,
                      let button = buttons().first(where: { $0.hoverRegion.intersection(codeView.visibleRect) == area.rect })
                else { return false }
                return codeView.built.decorations.contains { $0.range.location == start && $0.code == button.code }
            })
            if let manager = codeView.layoutManager, let container = codeView.textContainer {
                let start = codeView.built.decorations.first { $0.code != nil }!.range.location
                let glyphs = manager.glyphRange(forCharacterRange: NSRange(location: start, length: 1),
                                                actualCharacterRange: nil)
                let glyphBox = manager.boundingRect(forGlyphRange: glyphs, in: container)
                check("按钮不遮住代码首行", !first.frame.intersects(
                    glyphBox.offsetBy(dx: codeView.textContainerOrigin.x, dy: codeView.textContainerOrigin.y)))
                first.setHovered(true)
                let point = NSPoint(x: first.frame.midX, y: first.frame.midY)
                check("按钮所在位置可直接点击", codeView.hitTest(codeView.convert(point, to: codeView.superview)) === first)
            }

            codeView.apply(AgentProse.build(AgentMarkdown.parse("```sh\necho streaming\n"),
                                           style: MarkdownDocumentView.style))
            codeView.layoutSubtreeIfNeeded()
            check("流式更新移除旧块按钮", buttons().count == 1)
            buttons().first?.pasteboard = board
            buttons().first?.performClick(nil)
            check("未闭合代码块复制最新内容", board.string(forType: .string) == "echo streaming\n")
            codeView.apply(AgentProse.build([.paragraph("只有正文")], style: MarkdownDocumentView.style))
            codeView.layoutSubtreeIfNeeded()
            check("代码块消失后没有残留按钮", buttons().isEmpty)
            check("代码块消失后没有残留悬停区域", codeAreas().isEmpty)
        }

        let standalone = render("```\necho standalone\n```").first
        let standaloneButton = standalone?.subviews.compactMap { $0 as? AgentCodeCopyButton }.first
        check("消息直接以代码块开头时按钮不被裁掉",
              standaloneButton.map { $0.frame.minY >= 0 && $0.frame.maxY <= standalone!.bounds.height } ?? false,
              "按钮位置 \(String(describing: standaloneButton?.frame))")

        let withTable = "上半段。\n\n| 甲 | 乙 |\n|---|---|\n| 1 | 2 |\n\n下半段。"
        let split = render(withTable)
        check("表格把一条回复切成两片（上下各一片）", split.count == 2,
              "切成了 \(split.count) 片")

        board.releaseGlobally()
        return ok
    }

    @MainActor
    static func shot() -> Bool {
        let style = AgentPaneStyle.current
        let view = AgentMarkdownView(
            text: sample, bodySize: style.bodySize, lineSpacing: style.lineSpacing,
            blockSpacing: style.blockSpacing, itemSpacing: style.itemSpacing,
            foreground: style.foreground, strongWeight: style.strongWeight,
            strongForeground: style.strongForeground
        )
        .frame(width: 520, alignment: .topLeading)
        .padding(24)
        .background(style.canvas)
        .preferredColorScheme(.dark)

        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 568, height: 860)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.6)
        for text in proseViews(in: hosting) {
            for button in text.subviews.compactMap({ $0 as? AgentCodeCopyButton }) {
                button.setHovered(true)
            }
        }
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            print("✗ 画不出来")
            return false
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            print("✗ 编不出 PNG")
            return false
        }
        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-prose.png"
        try? data.write(to: URL(fileURLWithPath: path))
        print("✓ 对照样本画在 \(path)")
        return true
    }

    @MainActor
    private static func proseViews(in view: NSView) -> [AgentProseTextView] {
        var out: [AgentProseTextView] = []
        if let text = view as? AgentProseTextView { out.append(text) }
        for sub in view.subviews { out.append(contentsOf: proseViews(in: sub)) }
        return out
    }
}
