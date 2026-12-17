import AppKit
import TexoCore
import Foundation
import ObjectiveC
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=agentlink app/.build/debug/Context
/// ```
///
///
///
///
enum AgentLinkProbe {

    @MainActor
    private final class CursorWindow: ProbeSupport.OffscreenWindow {
        var proseCursorInvalidations = 0

        override func invalidateCursorRects(for view: NSView) {
            if view is AgentProseTextView { proseCursorInvalidations += 1 }
            super.invalidateCursorRects(for: view)
        }
    }

    @MainActor
    private final class TextHost: NSView {
        var hitTests = 0
        var mouseMoves = 0
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? {
            hitTests += 1
            return super.hitTest(point)
        }
        override func mouseMoved(with event: NSEvent) { mouseMoves += 1 }
    }

    @MainActor
    private final class DeckSelection: ObservableObject {
        @Published var showsLink = true
    }

    private struct CursorDeck: View {
        @ObservedObject var selection: DeckSelection
        let linked: AgentProse.Built
        let plain: AgentProse.Built

        var body: some View {
            ZStack(alignment: .topLeading) {
                AgentProseView(built: linked)
                    .opacity(selection.showsLink ? 1 : 0)
                    .allowsHitTesting(selection.showsLink)
                    .zIndex(selection.showsLink ? 1 : 0)
                AgentProseView(built: plain)
                    .opacity(selection.showsLink ? 0 : 1)
                    .allowsHitTesting(!selection.showsLink)
                    .zIndex(selection.showsLink ? 0 : 1)
            }
        }
    }

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
            let note = condition ? "" : "  —— \(detail())"
            print(condition ? "✓ \(name)" : "✗ \(name)\(note)")
            ok = ok && condition
        }

        ok = AgentTextWeightProbe.run() && ok


        func links(_ source: String) -> [(text: String, url: String)] {
            let attributed = AgentMarkdown.inline(source)
            return attributed.runs.compactMap { run in
                guard let url = run.link else { return nil }
                return (String(attributed[run.range].characters), url.absoluteString)
            }
        }

        func inlines(_ source: String) -> [(text: String, bold: Bool, italic: Bool, code: Bool, link: String?)] {
            let attributed = AgentMarkdown.inline(source)
            return attributed.runs.map { run in
                let intent = run.inlinePresentationIntent ?? []
                return (String(attributed[run.range].characters),
                        intent.contains(.stronglyEmphasized), intent.contains(.emphasized),
                        intent.contains(.code), run.link?.absoluteString)
            }
        }

        let bare = links("见 https://example.com/a?b=1。剩下的话")
        check("中文标点不被吃进网址（\(bare.map(\.text))）",
              bare.map(\.text) == ["https://example.com/a?b=1"], "认出来的是 \(bare)")

        let cjk = links("见 https://zh.wikipedia.org/wiki/中文。后面还有话")
        check("网址自己带的汉字留着（\(cjk.map(\.text))）",
              cjk.map(\.text) == ["https://zh.wikipedia.org/wiki/中文"], "认出来的是 \(cjk)")

        let quoted = links("见「https://example.com/a」这条")
        check("前后的中文引号不算网址（\(quoted.map(\.text))）",
              quoted.map(\.text) == ["https://example.com/a"], "认出来的是 \(quoted)")

        let tail = links("见 https://example.com/x. 或者 (https://example.com/y) 都行")
        check("结尾的标点不算网址的一部分", tail.map(\.text) == ["https://example.com/x", "https://example.com/y"],
              "认出来的是 \(tail)")

        let wiki = links("https://en.wikipedia.org/wiki/Cat_(disambiguation) 这条")
        check("网址自己带的括号留着", wiki.map(\.text) == ["https://en.wikipedia.org/wiki/Cat_(disambiguation)"],
              "认出来的是 \(wiki)")

        let files = links("改 app/Sources/main.rs 和 demo.conf，再看 README.md")
        check("文件名不认成网址", files.isEmpty, "认出来的是 \(files)")

        let code = links("行内码里的 `https://example.com` 不算")
        check("行内码里的不认", code.isEmpty, "认出来的是 \(code)")

        let written = links("[文档](https://docs.example.com/x) 照旧")
        check("markdown 写法的链接照旧",
              written.map(\.text) == ["文档"] && written.map(\.url) == ["https://docs.example.com/x"],
              "认出来的是 \(written)")

        let inWord = links("xhttps://example.com 这种不算")
        check("词中间的不认", inWord.isEmpty, "认出来的是 \(inWord)")


        let eaten = inlines("服务已启动：**http://127.0.0.1:8137/index.html**（根目录 /Users/demo/mario）")
        check("粗体网址后紧跟中文括号，正文里不留星号（\(eaten.map(\.text).joined())）",
              !eaten.contains { $0.text.contains("*") }, "解析出来的是 \(eaten)")
        check("粗体补回到网址上，链接是摘干净的地址",
              eaten.contains {
                  $0.text == "http://127.0.0.1:8137/index.html" && $0.bold
                      && $0.link == "http://127.0.0.1:8137/index.html"
              }, "解析出来的是 \(eaten)")
        check("后面那半截中文不再算链接",
              eaten.last?.link == nil && eaten.last?.text.hasPrefix("（根目录") == true,
              "解析出来的是 \(eaten)")

        let italic = inlines("见 *https://example.com/a*中文")
        check("斜体网址后紧跟汉字，斜体照样补回来",
              italic.contains { $0.text == "https://example.com/a" && $0.italic }
                  && !italic.contains { $0.text.contains("*") },
              "解析出来的是 \(italic)")

        let underscoreCjk = inlines("见 __https://example.com/a__中文")
        check("`__网址__中文` 不补 —— CommonMark 判它不是强调",
              underscoreCjk.contains { $0.text.contains("__") },
              "解析出来的是 \(underscoreCjk)")
        let underscorePunct = inlines("见 __https://example.com/a__（中文）")
        check("`__网址__（中文）` 是强调，得补回来",
              underscorePunct.contains { $0.text == "https://example.com/a" && $0.bold }
                  && !underscorePunct.contains { $0.text.contains("_") },
              "解析出来的是 \(underscorePunct)")

        let twice = inlines("**https://a.example/x**中文、还有 **https://b.example/y**中文")
        check("一行里两处都被吃掉，两处都补（\(twice.filter(\.bold).count) 处粗体）",
              twice.filter(\.bold).count == 2 && !twice.contains { $0.text.contains("*") },
              "解析出来的是 \(twice)")

        let lead = inlines("**见图 https://example.com/a**中文")
        check("强调段里还有前导文字时整段补（\(lead.filter(\.bold).map(\.text).joined())）",
              lead.filter(\.bold).map(\.text).joined() == "见图 https://example.com/a",
              "解析出来的是 \(lead)")

        let codeGuard = inlines("行内码 `**` 和 https://example.com/a**中文")
        check("行内码里的 `**` 不当分隔符用",
              codeGuard.contains { $0.text == "**" && $0.code } && !codeGuard.contains { $0.bold },
              "解析出来的是 \(codeGuard)")
        let paired = inlines("**要点**：见 https://example.com/a?b=1。")
        check("已配对的 `**要点**` 不受影响，后面的裸网址照旧",
              paired.contains { $0.text == "要点" && $0.bold }
                  && paired.contains { $0.text == "https://example.com/a?b=1" && !$0.bold }
                  && !paired.contains { $0.text.contains("*") },
              "解析出来的是 \(paired)")

        // CJK punctuation next to a strong delimiter is intentionally accepted
        // even when CommonMark's flanking rule would leave literal asterisks.
        let dateSource = "按**昨天 (11 月 2 日，北京时间)**归类，最明显的结果是："
        let date = inlines(dateSource)
        check("中文日期末尾括号后紧接汉字，星号被转换",
              date.map(\.text).joined() == "按昨天 (11 月 2 日，北京时间)归类，最明显的结果是：")
        check("只给日期加粗，后续正文保持原样",
              date.filter(\.bold).map(\.text).joined() == "昨天 (11 月 2 日，北京时间)")
        let quotedStrong = inlines("按**“昨天”**和**“今天”**归类")
        check("中文引号两侧的相邻粗体分别转换",
              quotedStrong.map(\.text).joined() == "按“昨天”和“今天”归类"
                  && quotedStrong.filter(\.bold).map(\.text).joined() == "“昨天”“今天”")
        let literalStrong = inlines(#"按\*\*昨天）\*\*归类，`**“代码”**`"#)
        check("转义星号和行内代码保持字面内容",
              literalStrong.map(\.text).joined() == "按**昨天）**归类，**“代码”**"
                  && !literalStrong.contains { $0.bold })


        let sample = "**要点**：见 https://example.com/a?b=1。也可以看 [文档](https://docs.example.com/x)，"
            + "或者 `curl https://example.com` 自己跑一趟。" + dateSource
        var opened: [String] = []
        let style = AgentPaneStyle.current
        let size = NSSize(width: 520, height: 260)
        let hosting = NSHostingView(
            rootView: AgentMarkdownView(
                text: sample, bodySize: style.bodySize, lineSpacing: style.lineSpacing,
                blockSpacing: style.blockSpacing, itemSpacing: style.itemSpacing,
                foreground: style.foreground, strongWeight: style.strongWeight,
                typeface: style.typeface, strongForeground: style.strongForeground
            )
            .frame(width: size.width, alignment: .leading)
            .environment(\.openURL, OpenURLAction { url in
                opened.append(url.absoluteString)
                return .handled
            })
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = CursorWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        defer { window.orderOut(nil) }
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.5)

        guard let text = bodyTextViews(in: hosting).first else {
            print("✗ 正文没走 AppKit 那支 —— 树里一只 AgentProseTextView 都没有")
            return false
        }
        check("正文交给了 AppKit", true)
        check("选得中", text.isSelectable)
        let invalidations = window.proseCursorInvalidations
        for _ in 0..<60 { text.setFrameSize(text.frame.size) }
        check("相同尺寸的重复布局不作废链接光标",
              window.proseCursorInvalidations == invalidations,
              "重复作废了 \(window.proseCursorInvalidations - invalidations) 次")
        check("链接上挂的是手型光标",
              (text.linkTextAttributes?[.cursor] as? NSCursor) === NSCursor.pointingHand,
              "挂的是 \(String(describing: text.linkTextAttributes?[.cursor]))")

        let marked = linkRanges(in: text)
        check("两条链接都落到了字上（\(marked.map(\.text))）",
              marked.map(\.text) == ["https://example.com/a?b=1", "文档"],
              "落到的是 \(marked)")
        check("`curl https://example.com` 那条在行内码里，没被认走",
              !marked.contains { $0.text.contains("curl") })

        check("粗体真的是粗的", fontWeight(in: text, for: "要点").map { $0 >= NSFont.Weight.semibold.rawValue } ?? false,
              "字重是 \(String(describing: fontWeight(in: text, for: "要点")))")
        check("行内码真的是等宽的", isMonospaced(in: text, for: "curl"))
        check("中文相邻粗体在 AppKit 落实为真实字重",
              fontWeight(in: text, for: "昨天").map { $0 >= NSFont.Weight.bold.rawValue } ?? false)
        check("AppKit 正文没有留下日期粗体标记",
              text.string.contains("按昨天 (11 月 2 日，北京时间)归类") && !text.string.contains("**"))

        text.setSelectedRange(NSRange(location: 0, length: (text.string as NSString).length))
        let board = NSPasteboard.withUniqueName()
        board.declareTypes(text.writablePasteboardTypes, owner: nil)
        let wrote = text.writeSelection(to: board, types: text.writablePasteboardTypes)
        let copied = board.string(forType: .string) ?? ""
        check("整段抄得走（\(copied.count) 个字）",
              wrote && copied.contains("https://example.com/a?b=1") && copied.contains("要点"),
              "写没写成 \(wrote)，抄出来的是「\(copied.prefix(40))」")

        if let first = marked.first {
            text.clicked(onLink: first.url, at: first.range.location)
        }
        check("点链接走 app 自己的 openURL（收到 \(opened)）",
              opened == ["https://example.com/a?b=1"], "收到的是 \(opened)")

        let cursorRects = text.linkCursorRects()
        check("链接分成了布局区域（\(cursorRects.count) 块）",
              cursorRects.count >= marked.count,
              "两条链接，矩形只有 \(cursorRects.count) 块")
        if let manager = text.layoutManager, let container = text.textContainer {
            func box(_ range: NSRange) -> NSRect {
                let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                return manager.boundingRect(forGlyphRange: glyphs, in: container)
            }
            for link in marked {
                let target = box(link.range)
                let covered = cursorRects.contains { $0.intersects(target.insetBy(dx: 2, dy: 2)) }
                check("「\(link.text.prefix(12))」那几个字在链接布局区域里", covered,
                      "字在 \(target)，矩形是 \(cursorRects)")
            }
            if let plain = text.string.range(of: "要点") {
                let location = text.string.distance(from: text.string.startIndex, to: plain.lowerBound)
                let target = box(NSRange(location: location, length: 2))
                check("普通正文不在链接布局区域内",
                      !cursorRects.contains { $0.intersects(target.insetBy(dx: 2, dy: 2)) },
                      "「要点」在 \(target)，矩形是 \(cursorRects)")

                func cursor(at point: NSPoint) -> NSCursor? {
                    guard let event = NSEvent.mouseEvent(
                        with: .mouseMoved, location: text.convert(point, to: nil),
                        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                        clickCount: 0, pressure: 0
                    ) else { return nil }
                    NSCursor.arrow.set()
                    text.cursorUpdate(with: event)
                    return NSCursor.current
                }
                let onLink = box(marked[0].range)
                check("停在链接上问出来的是手型",
                      cursor(at: NSPoint(x: onLink.midX, y: onLink.midY)) === NSCursor.pointingHand,
                      "问出来的是 \(String(describing: cursor(at: NSPoint(x: onLink.midX, y: onLink.midY))))")
                check("停在普通正文上问出来的不是手型",
                      cursor(at: NSPoint(x: target.midX, y: target.midY)) !== NSCursor.pointingHand)
                check("链接右边的空白不是手型",
                      cursor(at: NSPoint(x: text.bounds.maxX - 4, y: onLink.midY)) !== NSCursor.pointingHand)

                func movingCursor(at point: NSPoint, expected: NSCursor) -> Bool {
                    guard let event = NSEvent.mouseEvent(
                        with: .mouseMoved, location: text.convert(point, to: nil),
                        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                        clickCount: 0, pressure: 0
                    ) else { return false }
                    NSCursor.arrow.set()
                    text.mouseMoved(with: event)
                    guard NSCursor.current === expected else { return false }
                    for _ in 0..<60 {
                        text.cursorUpdate(with: event)
                        text.mouseMoved(with: event)
                        text.setFrameSize(text.frame.size)
                        if NSCursor.current !== expected { return false }
                    }
                    return true
                }
                check("连续移动及重复布局后链接保持手型",
                      movingCursor(at: NSPoint(x: onLink.midX, y: onLink.midY), expected: .pointingHand))
                check("离开链接移到正文恢复 I 型",
                      movingCursor(at: NSPoint(x: target.midX, y: target.midY), expected: .iBeam))
                check("移到链接右侧空白恢复 I 型",
                      movingCursor(at: NSPoint(x: text.bounds.maxX - 4, y: onLink.midY), expected: .iBeam))

                let linkPoint = NSPoint(x: onLink.midX, y: onLink.midY)
                let linkEvent = NSEvent.mouseEvent(
                    with: .mouseMoved, location: text.convert(linkPoint, to: nil),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                    clickCount: 0, pressure: 0)!
                let rebuilt = AgentLinkCursorTrace.capture(for: text) {
                    for _ in 0..<30 {
                        window.invalidateCursorRects(for: text)
                        window.resetCursorRects()
                    }
                }
                check("重建光标区域不再给链接叠加 I 型矩形",
                      !rebuilt.rects.contains { $0.cursor === NSCursor.iBeam && $0.rect.contains(linkPoint) },
                      "系统注册了 \(rebuilt.rects.map { $0.rect })")
                let flicker = AgentLinkCursorTrace.capture(for: text) {
                    NSCursor.iBeam.set()
                    NSCursor.pointingHand.set()
                }
                check("光标记录能识别先 I 型再手型的错误闪变",
                      flicker.sets.count == 2 && flicker.sets.first === NSCursor.iBeam
                          && flicker.sets.last === NSCursor.pointingHand)
                // Give the trace an explicit starting state.
                NSCursor.arrow.set()
                let moves = AgentLinkCursorTrace.capture(for: text) {
                    for _ in 0..<60 {
                        text.cursorUpdate(with: linkEvent)
                    }
                }
                // Native mouseMoved consults physical pointer/window state that
                // an off-screen synthetic event cannot reproduce. Its final
                // result is covered above; native intermediate flicker requires
                // real hovering. Do not claim that as an off-screen assertion.
                check("自定义链接光标回调每次都是手型",
                      !moves.sets.isEmpty && moves.sets.allSatisfy { $0 === NSCursor.pointingHand },
                      "记录 \(moves.sets.count) 次，前 12 次：\(moves.sets.prefix(12).map { $0 === NSCursor.pointingHand ? "hand" : $0 === NSCursor.iBeam ? "ibeam" : String(describing: $0) })")
                check("原生 URL 提示仍启用", text.displaysLinkToolTips)

                if let parent = text.superview {
                    let cover = NSView(frame: text.frame)
                    parent.addSubview(cover, positioned: .above, relativeTo: text)
                    NSCursor.crosshair.set()
                    let covered = AgentLinkCursorTrace.capture(for: text) {
                        text.cursorUpdate(with: linkEvent)
                        text.mouseMoved(with: linkEvent)
                    }
                    check("被其他面板盖住的正文不修改前台光标",
                          covered.sets.isEmpty && NSCursor.current === NSCursor.crosshair)
                    cover.removeFromSuperview()
                    check("遮挡移除后链接恢复手型",
                          movingCursor(at: linkPoint, expected: .pointingHand))

                    text.isHidden = true
                    NSCursor.crosshair.set()
                    let hidden = AgentLinkCursorTrace.capture(for: text) {
                        text.cursorUpdate(with: linkEvent)
                        text.mouseMoved(with: linkEvent)
                    }
                    check("隐藏正文收到旧事件也不修改光标",
                          hidden.sets.isEmpty && NSCursor.current === NSCursor.crosshair)
                    text.isHidden = false
                }

                let original = text.built
                let area = text.trackingAreas.first {
                    $0.options.contains(.mouseMoved) && $0.options.contains(.inVisibleRect)
                }
                var stable = true
                for i in 0..<60 {
                    var next = original
                    let updated = NSMutableAttributedString(attributedString: original.text)
                    updated.append(NSAttributedString(string: "\n补充 \(i)", attributes: [
                        .font: NSFont.systemFont(ofSize: style.bodySize),
                    ]))
                    next.text = updated
                    text.apply(next)
                    text.layoutSubtreeIfNeeded()
                    stable = movingCursor(at: NSPoint(x: onLink.midX, y: onLink.midY), expected: .pointingHand) && stable
                }
                check("流式更新后连续移动仍保持链接手型", stable)
                check("正文更新保留同一个鼠标跟踪区",
                      area != nil && text.trackingAreas.contains { $0 === area })
                text.apply(original)
                hosting.layoutSubtreeIfNeeded()
            }
        }

        let deckSelection = DeckSelection()
        let proseStyle = AgentProseStyle(
            bodySize: style.bodySize, lineSpacing: style.lineSpacing,
            blockSpacing: style.blockSpacing, itemSpacing: style.itemSpacing,
            foreground: style.foreground, strongWeight: style.strongWeight, typeface: .system)
        let linked = AgentProse.build(
            [.paragraph("构建 #744，[release #43](https://example.com/release/43) 已通过。")], style: proseStyle)
        let plain = AgentProse.build([.paragraph("构建 #744，release #43 已通过。")], style: proseStyle)
        let deckHost = NSHostingView(rootView: CursorDeck(selection: deckSelection, linked: linked, plain: plain)
            .frame(width: size.width, height: size.height, alignment: .topLeading))
        deckHost.frame = NSRect(origin: .zero, size: size)
        window.contentView = deckHost
        deckHost.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.1)
        let deckViews = bodyTextViews(in: deckHost)
        check("会话切换保留两块原生正文", deckViews.count == 2)
        if let linkView = deckViews.first(where: { !linkRanges(in: $0).isEmpty }),
           let plainView = deckViews.first(where: { linkRanges(in: $0).isEmpty }),
           let manager = linkView.layoutManager, let container = linkView.textContainer {
            let range = linkRanges(in: linkView)[0].range
            let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let box = manager.boundingRect(forGlyphRange: glyphs, in: container)
            let point = NSPoint(x: box.midX + linkView.textContainerOrigin.x,
                                y: box.midY + linkView.textContainerOrigin.y)
            let location = linkView.convert(point, to: nil)
            let event = NSEvent.mouseEvent(
                with: .mouseMoved, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
            var foregroundStable = true
            var backgroundSilent = true
            for i in 0..<12 {
                let showsLink = i.isMultiple(of: 2)
                deckSelection.showsLink = showsLink
                deckHost.layoutSubtreeIfNeeded()
                ProbeSupport.settle(0.05)
                let foreground = showsLink ? linkView : plainView
                let background = showsLink ? plainView : linkView
                let expected = showsLink ? NSCursor.pointingHand : NSCursor.iBeam
                let moves = AgentLinkCursorTrace.capture(for: foreground) {
                    foreground.cursorUpdate(with: event)
                    foreground.mouseMoved(with: event)
                }
                foregroundStable = !moves.sets.isEmpty && moves.sets.allSatisfy { $0 === expected } && foregroundStable
                let ignored = AgentLinkCursorTrace.capture(for: background) {
                    background.cursorUpdate(with: event)
                    background.mouseMoved(with: event)
                }
                backgroundSilent = ignored.sets.isEmpty && NSCursor.current === expected && backgroundSilent
            }
            check("反复切换会话后前台链接与正文光标正确", foregroundStable)
            check("透明的后台会话不覆盖前台光标", backgroundSilent)
        } else {
            check("能取得会话切换的原生正文", false)
        }

        let wrapWindow = CursorWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 220, height: 320),
            styleMask: [.titled], backing: .buffered, defer: false)
        defer { wrapWindow.orderOut(nil) }
        let wrapHost = TextHost(frame: NSRect(x: 0, y: 0, width: 220, height: 320))
        let wrapped = AgentProseTextView()
        wrapped.frame = NSRect(x: 20, y: 40, width: 160, height: 260)
        wrapHost.addSubview(wrapped)
        wrapWindow.contentView = wrapHost
        wrapWindow.makeKeyAndOrderFront(nil)
        let wrappedSource = NSMutableAttributedString(
            string: "普通 [发布链接文字覆盖两行并且包含中文以及 release #43 的说明内容] 后面正文",
            attributes: [.font: NSFont.systemFont(ofSize: 14)])
        let wrappedRange = (wrappedSource.string as NSString).range(
            of: "发布链接文字覆盖两行并且包含中文以及 release #43 的说明内容")
        wrappedSource.addAttribute(.link, value: URL(string: "https://example.com/release/43")!, range: wrappedRange)
        wrapped.apply(AgentProse.Built(text: wrappedSource, decorations: []))
        wrapHost.layoutSubtreeIfNeeded()
        if let manager = wrapped.layoutManager, let container = wrapped.textContainer {
            let glyphs = manager.glyphRange(forCharacterRange: wrappedRange, actualCharacterRange: nil)
            func move(to point: NSPoint) -> NSCursor? {
                guard let event = NSEvent.mouseEvent(
                    with: .mouseMoved, location: wrapped.convert(point, to: nil),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: wrapWindow.windowNumber, context: nil, eventNumber: 0,
                    clickCount: 0, pressure: 0
                ) else { return nil }
                NSCursor.arrow.set()
                wrapped.mouseMoved(with: event)
                return NSCursor.current
            }
            var allGlyphsUseHand = true
            for glyph in glyphs.location..<NSMaxRange(glyphs) {
                let rect = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
                let origin = wrapped.textContainerOrigin
                allGlyphsUseHand = move(to: NSPoint(x: rect.midX + origin.x, y: rect.midY + origin.y)) === NSCursor.pointingHand && allGlyphsUseHand
            }
            let rects = wrapped.linkCursorRects()
            check("长链接确实折成多行", rects.count > 1)
            check("非零原点下每行链接字形都保持手型", allGlyphsUseHand)
            let first = manager.boundingRect(forGlyphRange: NSRange(location: glyphs.location, length: 1), in: container)
            let firstPoint = NSPoint(x: first.midX + wrapped.textContainerOrigin.x,
                                     y: first.midY + wrapped.textContainerOrigin.y)
            let hitTests = wrapHost.hitTests
            let pointerStart = ProcessInfo.processInfo.systemUptime
            for _ in 0..<100 { _ = move(to: firstPoint) }
            let pointerHits = wrapHost.hitTests - hitTests
            check("每次鼠标移动只从窗口命中一次", pointerHits == 100, "100 次移动触发 \(pointerHits) 次命中")
            print("METRIC prose-pointer events=100 rootHitTests=\(pointerHits) milliseconds=\((ProcessInfo.processInfo.systemUptime - pointerStart) * 1000)")
            let plainGlyph = manager.glyphIndexForCharacter(at: 0)
            let plainBox = manager.boundingRect(forGlyphRange: NSRange(location: plainGlyph, length: 1), in: container)
            let plainPoint = NSPoint(x: plainBox.midX + wrapped.textContainerOrigin.x,
                                     y: plainBox.midY + wrapped.textContainerOrigin.y)
            let leaveLink = AgentLinkCursorTrace.capture(for: wrapped) { _ = move(to: plainPoint) }
            check("离开链接仍交给原生控件清理 URL 提示", leaveLink.nativeMouseMoves == 1)
            let baseline = ProcessInfo.processInfo.environment["TEXO_HOVER_EXPECT_BASELINE"] == "1"
            let plainStart = ProcessInfo.processInfo.systemUptime
            let parentMoves = wrapHost.mouseMoves
            let plainHits = wrapHost.hitTests
            let plainTrace = AgentLinkCursorTrace.capture(for: wrapped) {
                for _ in 0..<1_000 { _ = move(to: plainPoint) }
            }
            let plainMilliseconds = (ProcessInfo.processInfo.systemUptime - plainStart) * 1000
            check("普通正文移动不重复进入原生链接提示处理",
                  plainTrace.nativeMouseMoves == (baseline ? 1_000 : 0), "native=\(plainTrace.nativeMouseMoves)")
            check("普通正文仍向父响应者转发鼠标移动", baseline || wrapHost.mouseMoves - parentMoves == 1_000)
            check("普通正文每次只做一次窗口命中", wrapHost.hitTests - plainHits == 1_000)
            print("METRIC prose-plain-hover events=1000 native=\(plainTrace.nativeMouseMoves) forwarded=\(wrapHost.mouseMoves - parentMoves) milliseconds=\(plainMilliseconds)")
            let reenter = AgentLinkCursorTrace.capture(for: wrapped) { _ = move(to: firstPoint) }
            check("重新进入链接保留原生 URL 提示与手型", reenter.nativeMouseMoves == 1 && NSCursor.current === NSCursor.pointingHand)
            let gaps = rects.map { NSPoint(x: $0.maxX - 1, y: $0.midY) }
                .filter { wrapped.linkRange(at: $0) == nil }
            check("换行链接的行尾空白保持 I 型",
                  !gaps.isEmpty && gaps.allSatisfy { move(to: $0) === NSCursor.iBeam })

            wrapped.setFrameSize(NSSize(width: 120, height: wrapped.frame.height))
            manager.ensureLayout(for: container)
            let resized = manager.glyphRange(forCharacterRange: wrappedRange, actualCharacterRange: nil)
            let origin = wrapped.textContainerOrigin
            var resizedLinkUsesHand = resized.length > 0
            for glyph in resized.location..<NSMaxRange(resized) {
                let rect = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
                let point = NSPoint(x: rect.midX + origin.x, y: rect.midY + origin.y)
                resizedLinkUsesHand = move(to: point) === NSCursor.pointingHand && resizedLinkUsesHand
            }
            check("实际缩窄后每行链接字形仍是手型", resizedLinkUsesHand)
        } else {
            check("换行链接的 TextKit 布局可用", false)
        }

        let wide = text.measure(width: 520).height
        let narrow = text.measure(width: 220).height
        check("窄了会换行、跟着变高（520 点 \(Int(wide))，220 点 \(Int(narrow))）",
              wide > 0 && narrow > wide)


        //
        let scratch = ProbeSupport.probeScratch("agentlink")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let awkward = ["截图#1.html", "my file.html"]
        for name in awkward {
            try? "<meta charset=utf-8><title>\(name)</title>"
                .write(to: scratch.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let notes = scratch.appendingPathComponent("my file.md")
        try? "# Agent link".write(to: notes, atomically: true, encoding: .utf8)
        let report = scratch.appendingPathComponent("reports/preview.html")
        try? FileManager.default.createDirectory(at: report.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? "<title>Preview</title>".write(to: report, atomically: true, encoding: .utf8)
        let guide = scratch.appendingPathComponent("reports/guide.md")
        try? "# Guide".write(to: guide, atomically: true, encoding: .utf8)
        let paths = awkward.map {
            scratch.appendingPathComponent($0).path.replacingOccurrences(of: " ", with: "%20")
        }

        opened.removeAll()
        let fileHosting = NSHostingView(
            rootView: AgentMarkdownView(text: "证据在 [截图](\(paths[0])) 和 [另一张](\(paths[1]))，"
                + "以及 [对比](reports/preview.html)、[指南](reports/guide.md) 和 [相对路径](./my%20file.md)。")
                .frame(width: size.width, alignment: .leading)
                .environment(\.openURL, OpenURLAction { url in
                    opened.append(url.absoluteString)
                    return .handled
                })
        )
        fileHosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = fileHosting
        fileHosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.4)

        if let fileText = bodyTextViews(in: fileHosting).first {
            let fileLinks = linkRanges(in: fileText)
            check("本机路径写成 markdown 链接，五条都认出来了（\(fileLinks.map(\.text))）",
                  fileLinks.map(\.text) == ["截图", "另一张", "对比", "指南", "相对路径"], "认出来的是 \(fileLinks)")
            for link in fileLinks {
                fileText.clicked(onLink: link.url, at: link.range.location)
            }
        } else {
            check("本机路径那段正文走了 AppKit", false, "树里一只 AgentProseTextView 都没有")
        }

        check("五条都点出去了，而且都还没有 scheme（\(opened)）",
              opened.count == 5 && opened.allSatisfy { URL(string: $0)?.scheme == nil },
              "收到的是 \(opened)")
        for raw in opened {
            let normalized = WebAddress.normalizePaneLink(raw, directory: scratch.path) ?? ""
            let url = URL(string: normalized)
            check("补出来的是 file:// 而不是 https（\(normalized)）",
                  url?.isFileURL == true, "补出来的是 \(normalized)")
            check("补出来的地址指得回真文件",
                  url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false,
                  "指到的是 \(String(describing: url?.path))")
        }

        if let raw = opened.last, raw == "./my%20file.md",
           let guideLink = opened.first(where: { $0 == "reports/guide.md" }),
           let owner = ProbeSupport.fakeSession(id: "lnk001", socket: "/tmp/texo-probe-link.sock", pid: 1,
                                                kind: .agentStream(cwd: scratch.path)) {
            let home = ProbeSupport.claimProbeRoot("agentlink")
            defer { ProbeSupport.releaseProbeRoot(home) }
            let model = WorkspaceModel()
            model.ingestForProbe([owner])
            model.selection = DragPayload.session(owner.id).text
            defer { model.peek.close() }
            for (link, file) in [(raw, notes), (guideLink, guide)] {
                model.openLinkFromPane(link, session: owner.id)
                let viewing = ProbeSupport.waitFor(timeout: 5) { model.peek.browser?.viewing == file.path }
                check("相对链接 \(link) 在来源会话的文件浮窗里打开 Markdown",
                      viewing && model.peek.pane == nil && model.peek.origin.owner == owner.id,
                      "打开的是 \(model.peek.browser?.viewing ?? "nil")")
            }
        } else {
            check("收到相对地址并建立来源会话", false, "收到的是 \(opened)")
        }


        let plainHosting = NSHostingView(
            rootView: AgentMarkdownView(text: "这一段没有网址，只有字。\n\n- 列表项一条\n- 列表项两条")
                .frame(width: size.width, alignment: .leading)
        )
        plainHosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = plainHosting
        plainHosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.4)
        check("没链接的正文也是一整片（一只 text view）",
              bodyTextViews(in: plainHosting).count == 1,
              "建了 \(bodyTextViews(in: plainHosting).count) 只")


        let reported = "服务已启动并确认跨命令存活："
            + "**http://127.0.0.1:8137/index.html**（根目录 /Users/demo/texo-test/mario，返回 200）。"
        let reportedHosting = NSHostingView(
            rootView: AgentMarkdownView(
                text: reported, bodySize: style.bodySize, lineSpacing: style.lineSpacing,
                blockSpacing: style.blockSpacing, itemSpacing: style.itemSpacing,
                foreground: style.foreground, strongWeight: style.strongWeight,
                typeface: style.typeface
            )
            .frame(width: size.width, alignment: .leading)
        )
        reportedHosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = reportedHosting
        reportedHosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.4)

        if let reportedText = bodyTextViews(in: reportedHosting).first {
            let drawn = reportedText.string
            check("画出来的正文里没有星号（\(drawn)）", !drawn.contains("*"), "画出来的是 \(drawn)")
            let urls = linkRanges(in: reportedText).map(\.url.absoluteString)
            check("链接是摘干净的地址（\(urls)）",
                  urls == ["http://127.0.0.1:8137/index.html"], "认出来的是 \(urls)")
            let heavy = fontWeight(in: reportedText, for: "index.html")
            let plain = fontWeight(in: reportedText, for: "服务已启动")
            check("网址那一截是粗的，旁边的正文不是",
                  (heavy ?? 0) >= NSFont.Weight.semibold.rawValue
                      && (plain ?? 1) < NSFont.Weight.semibold.rawValue,
                  "字重 \(String(describing: heavy)) 对 \(String(describing: plain))")
        } else {
            check("这段正文走了 AppKit", false, "树里一只 AgentProseTextView 都没有")
        }

        return ok
    }


    @MainActor
    private static func bodyTextViews(in view: NSView) -> [AgentProseTextView] {
        var out: [AgentProseTextView] = []
        if let text = view as? AgentProseTextView { out.append(text) }
        for sub in view.subviews { out.append(contentsOf: bodyTextViews(in: sub)) }
        return out
    }

    @MainActor
    private static func linkRanges(
        in text: NSTextView
    ) -> [(text: String, url: URL, range: NSRange)] {
        guard let storage = text.textStorage else { return [] }
        var out: [(String, URL, NSRange)] = []
        storage.enumerateAttribute(
            .link, in: NSRange(location: 0, length: storage.length)
        ) { value, range, _ in
            let url = (value as? URL) ?? (value as? String).flatMap { URL(string: $0) }
            guard let url else { return }
            out.append((storage.attributedSubstring(from: range).string, url, range))
        }
        return out
    }

    @MainActor
    private static func font(in text: NSTextView, for piece: String) -> NSFont? {
        guard let storage = text.textStorage,
              let range = storage.string.range(of: piece) else { return nil }
        let location = storage.string.distance(
            from: storage.string.startIndex, to: range.lowerBound)
        return storage.attribute(.font, at: location, effectiveRange: nil) as? NSFont
    }

    @MainActor
    private static func fontWeight(in text: NSTextView, for piece: String) -> CGFloat? {
        guard let font = font(in: text, for: piece) else { return nil }
        let traits = font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]
        guard let weight = (traits?[.weight] as? NSNumber)?.doubleValue else { return nil }
        return CGFloat(weight)
    }

    @MainActor
    private static func isMonospaced(in text: NSTextView, for piece: String) -> Bool {
        guard let font = font(in: text, for: piece) else { return false }
        return font.fontDescriptor.symbolicTraits.contains(.monoSpace)
            || font.fontName.lowercased().contains("mono")
    }
}

@MainActor
private enum AgentLinkCursorTrace {
    struct Rect {
        let rect: NSRect
        let cursor: NSCursor
    }
    struct Snapshot {
        var sets: [NSCursor] = []
        var rects: [Rect] = []
        var nativeMouseMoves = 0
    }
    static var target: AgentProseTextView?
    static var snapshot = Snapshot()

    static func capture(for view: AgentProseTextView, _ body: () -> Void) -> Snapshot {
        let set = class_getInstanceMethod(NSCursor.self, #selector(NSCursor.set))!
        let tracedSet = class_getInstanceMethod(NSCursor.self, #selector(NSCursor.agentLinkProbeSet))!
        let addRect = class_getInstanceMethod(NSView.self, #selector(NSView.addCursorRect(_:cursor:)))!
        let tracedRect = class_getInstanceMethod(NSView.self, #selector(NSView.agentLinkProbeAddCursorRect(_:cursor:)))!
        let move = class_getInstanceMethod(NSTextView.self, #selector(NSTextView.mouseMoved(with:)))!
        let tracedMove = class_getInstanceMethod(NSTextView.self, #selector(NSTextView.agentLinkProbeMouseMoved(with:)))!
        snapshot = Snapshot()
        target = view
        method_exchangeImplementations(set, tracedSet)
        method_exchangeImplementations(addRect, tracedRect)
        method_exchangeImplementations(move, tracedMove)
        defer {
            method_exchangeImplementations(move, tracedMove)
            method_exchangeImplementations(addRect, tracedRect)
            method_exchangeImplementations(set, tracedSet)
            target = nil
        }
        body()
        return snapshot
    }
}

private extension NSTextView {
    @MainActor @objc func agentLinkProbeMouseMoved(with event: NSEvent) {
        if self === AgentLinkCursorTrace.target { AgentLinkCursorTrace.snapshot.nativeMouseMoves += 1 }
        agentLinkProbeMouseMoved(with: event)
    }
}

private extension NSCursor {
    @MainActor @objc func agentLinkProbeSet() {
        if AgentLinkCursorTrace.target != nil { AgentLinkCursorTrace.snapshot.sets.append(self) }
        agentLinkProbeSet()
    }
}

private extension NSView {
    @objc func agentLinkProbeAddCursorRect(_ rect: NSRect, cursor: NSCursor) {
        if self === AgentLinkCursorTrace.target {
            AgentLinkCursorTrace.snapshot.rects.append(.init(rect: rect, cursor: cursor))
        }
        agentLinkProbeAddCursorRect(rect, cursor: cursor)
    }
}

extension AgentLinkProbe {
    @MainActor static func http() -> Bool {
        guard ProbeSupport.prepareBrowserProbeHost(), let server = FloatingBrowserProbeServer() else { return false }
        defer { server.stop() }
        WebEngine.bootstrap()
        guard WebEngine.chromiumAvailable, ProbeSupport.waitFor({ server.port != 0 }),
              let owner = ProbeSupport.fakeSession(id: "http01", socket: "/tmp/texo-probe-http.sock", pid: 1,
                                                   kind: .agentStream(cwd: Paths.root())) else { return false }
        let host = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1100, height: 760),
                                               styleMask: [.titled], backing: .buffered, defer: false)
        host.makeKeyAndOrderFront(nil)
        defer { host.orderOut(nil) }
        let model = WorkspaceModel()
        model.ingestForProbe([owner])
        model.selection = DragPayload.session(owner.id).text
        let peek = model.peek
        defer { peek.close() }
        let first = "http://127.0.0.1:\(server.port)/?x=1#section"
        let second = "http://localhost:\(server.port)/two"
        var released: (() -> Bool)?
        let loaded = autoreleasepool {
            peek.present(url: first, origin: .init(profile: UUID().uuidString.lowercased(), owner: owner.id))
            guard peek.pane?.chromiumView?.hasBrowser == false else { return false }
            released = { [weak view = peek.pane?.chromiumView] in view == nil }
            for (source, expected, title) in [("[测试](\(first))", first, "临时浏览器"), ("**\(second)**（本机）", second, "第二页")] {
                guard let url = AgentMarkdown.inline(source).runs.compactMap({ $0.link }).first else {
                    print("✗ Markdown \(source)")
                    return false
                }
                print("Markdown \(url.absoluteString)")
                model.openLinkFromPane(url.absoluteString, session: owner.id)
                guard ProbeSupport.waitFor(timeout: 12, {
                    peek.pane?.chromiumView?.title == title && peek.pane?.currentURL == expected
                }), peek.origin.owner == owner.id else {
                    print("✗ \(expected) actual=\(peek.pane?.currentURL ?? "nil") title=\(peek.pane?.chromiumView?.title ?? "nil") error=\(peek.pane?.failure ?? "nil")")
                    return false
                }
                print("✓ HTTP \(expected) \(title)")
            }
            return true
        }
        guard loaded, let released else { return false }
        guard ProbeSupport.waitFor(timeout: 5, released) else {
            print("✗ 旧预览未释放")
            return false
        }
        print("✓ 创建中替换预览后释放旧视图")
        return true
    }
}
