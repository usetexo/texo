import AppKit
import TexoCore
import Foundation
import GhosttyTerminal
import CEFBridge
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=peek app/.build/debug/Context
/// ```
///
///
///
enum WebPeekProbe {
    @MainActor
    static func run() -> Bool {
        let log = Checker()

        guard let pages = writePages() else {
            print("✗ 写不出探针页面")
            return false
        }
        defer { try? FileManager.default.removeItem(at: pages.opener.deletingLastPathComponent()) }

        //
        openerRoutesToCallback(pages, log)
        panelFlags(pages, log)
        escapeAndPromote(pages, log)
        terminalLink(log)
        terminalLinkThroughGhostty(log)
        filePeek(log)
        followsOwnerTab(pages, log)
        fileLinePeek(log)
        return log.ok
    }


    @MainActor
    private static func followsOwnerTab(_ pages: Pages, _ log: Checker) {
        func note(_ passed: Bool, _ what: String, _ detail: String = "") {
            log.check(passed, what, detail)
        }
        func settle() {
            for _ in 0 ..< 3 { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
        }
        func webSession(_ id: String) -> Session? {
            let json = """
            {"id":"\(id)","title":"\(id)","kind":"web",
             "url":"about:blank","state":"idle","liveness":"restorable"}
            """
            return try? JSONDecoder().decode(Session.self, from: Data(json.utf8))
        }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }
        let host = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 1200, height: 800),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        host.contentView = NSHostingView(rootView: Color.black)
        host.makeKeyAndOrderFront(nil)
        defer { host.orderOut(nil) }

        let model = WorkspaceModel()
        model.workspaces = Workspaces(list: [Workspace(id: "probe-peek", name: "浮窗")])
        guard let a = webSession("peekowna"), let b = webSession("peekownb") else {
            note(false, "造得出两条会话")
            return
        }
        model.ingestForProbe([a, b])
        model.selection = DragPayload.session(a.id).text
        settle()

        let peek = model.peek
        defer { peek.close() }
        model.peekWeb(pages.target.absoluteString, from: a.id, engine: nil)
        settle()
        let pane = peek.pane
        note(peek.isVisible && pane != nil, "从 A 点出来，浮窗摆出来了")
        note(peek.origin.owner == a.id, "浮窗记住了来源 tab", peek.origin.owner ?? "nil")

        model.selection = DragPayload.session(b.id).text
        settle()
        note(!peek.isVisible, "切到 B，浮窗收起来了")
        note(peek.window?.parent == nil, "收起来时不再挂在主窗下面（否则主窗一上前它就跟着出来）")
        note(peek.pane != nil && peek.pane === pane, "收起来不是关掉：那只面板还在")
        note(!model.peekIsKey, "收起来之后 ⌘W 不再当它在")

        model.selection = DragPayload.session(a.id).text
        settle()
        note(peek.isVisible, "切回 A，浮窗原样摆回来了")
        note(peek.pane === pane, "摆回来的是同一只面板（没重载）")
        note(peek.window?.parent === host, "摆回来重新挂在主窗下面")
        note(peek.window?.alphaValue == 1, "摆回来是不透明的", "alpha=\(peek.window?.alphaValue ?? -1)")

        model.pinToRightColumn(a)
        model.selection = DragPayload.session(b.id).text
        settle()
        note(peek.isVisible, "A 钉在右栏里仍看得见，浮窗不收", "left=\(model.leftSession?.id ?? "nil") right=\(model.rightSession?.id ?? "nil")")

        model.removeForProbe(a.id)
        settle()
        note(!peek.isVisible, "A 关掉了，浮窗跟着关")
        note(
            ProbeSupport.waitFor(timeout: 3) { peek.pane == nil },
            "A 关掉之后那一页也放掉了（是关，不是收）"
        )

        model.peekWeb(pages.target.absoluteString, from: nil, engine: nil)
        model.selection = DragPayload.session(b.id).text
        settle()
        model.selection = nil
        settle()
        note(peek.isVisible, "没有来源 tab 的浮窗不跟着选中走")
    }

    @MainActor
    final class Checker {
        private(set) var ok = true

        func check(_ passed: Bool, _ what: String, _ detail: String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail)")
            ok = ok && passed
        }
    }


    @MainActor
    private static func openerRoutesToCallback(_ pages: Pages, _ log: Checker) {
        func note(_ passed: Bool, _ what: String, _ detail: String = "") {
            log.check(passed, what, detail)
        }

        let pane = WebPane(sessionID: "peek-opener", url: pages.opener.absoluteString)
        var opened: [String] = []
        pane.onOpenNewWindow = { opened.append($0) }
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(rootView: WebPaneView(pane: pane))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        pane.start()
        note(
            ProbeSupport.waitFor(timeout: 20) {
                pane.chromiumView?.isLoading == false && pane.currentURL.hasSuffix("opener.html")
            },
            "起点那一页加载完了", pane.currentURL
        )

        pane.chromiumView?.evaluateJavaScript("document.getElementById('blank').click()")
        note(
            ProbeSupport.waitFor(timeout: 5) { !opened.isEmpty },
            "target=_blank 的链接点下去，走到了 onOpenNewWindow", "一条都没收到"
        )
        note(
            opened.first?.hasSuffix("target.html") ?? false,
            "报上来的是链接指向的那个地址", opened.first ?? "无"
        )
        ProbeSupport.settle(0.6)
        note(
            pane.currentURL.hasSuffix("opener.html"),
            "开新窗口没把当前这一页顶掉", pane.currentURL
        )
        pane.discard()
    }


    @MainActor
    private static func panelFlags(_ pages: Pages, _ log: Checker) {
        func note(_ passed: Bool, _ what: String, _ detail: String = "") {
            log.check(passed, what, detail)
        }

        let peek = WebPeek()
        defer { peek.close() }
        note(!peek.isVisible, "还没 present 时没有窗")

        let split = SplitHarnessState(sidebar: 250)
        let host = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 1200, height: 800),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        host.contentView = NSHostingView(rootView: SplitHarness(peek: peek, state: split))
        host.makeKeyAndOrderFront(nil)
        defer { host.orderOut(nil) }
        host.contentView?.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.3)

        peek.present(url: pages.target.absoluteString, origin: WebPeek.Origin())
        guard let panel = peek.window as? WebPeekPanel else {
            note(false, "浮窗是一扇 WebPeekPanel", "拿到的是 \(String(describing: peek.window))")
            return
        }
        note(peek.isVisible, "present 之后窗摆出来了")
        note(panel.canBecomeKey, "这扇窗成得了 key window（地址栏要能打字）")
        note(!panel.hidesOnDeactivate, "切到别的 App 也不会消失（NSPanel 默认是会的）")
        note(!panel.isReleasedWhenClosed, "关掉不释放（第二次打开不是野指针）")
        note(
            panel.collectionBehavior.contains(.fullScreenAuxiliary),
            "主窗进全屏时浮窗跟得过去"
        )
        note(
            !panel.collectionBehavior.contains(.canJoinAllSpaces),
            "不跟到别的 Space 上去（它是主窗的孩子）"
        )
        note(panel.parent === host, "挂成了主窗的孩子", "parent=\(String(describing: panel.parent))")
        note(
            host.childWindows?.contains(where: { $0 === panel }) ?? false,
            "主窗那边也认这个孩子（关主窗时它才会跟着走）"
        )


        guard let backdrop = peek.backdropWindow as? WebPeekBackdrop else {
            note(false, "底衬那一层在", "拿到的是 \(String(describing: peek.backdropWindow))")
            return
        }
        //
        let headerAddress = peek.headerView?.address ?? ""
        note(
            headerAddress.hasSuffix("target.html"),
            "刚摆出来（还没导航过）标题栏上就写着地址",
            "标题栏上是 \(headerAddress.isEmpty ? "空的" : headerAddress)"
        )
        note(!backdrop.canBecomeKey, "底衬不抢键盘（抢了浮层里就打不了字）")
        note(backdrop.parent === host, "底衬也挂成了主窗的孩子")
        let kids = host.childWindows ?? []
        let backdropAt = kids.firstIndex { $0 === backdrop }
        let panelAt = kids.firstIndex { $0 === panel }
        note(
            (backdropAt.map { b in panelAt.map { $0 > b } ?? false }) ?? false,
            "浮层压在底衬上面", "底衬在第 \(backdropAt.map(String.init) ?? "?") 位，浮层在第 \(panelAt.map(String.init) ?? "?") 位"
        )

        guard let expected = split.detailOnScreen(in: host) else {
            note(false, "量得出右半边那一块在屏幕上哪儿", "报不上来")
            return
        }
        note(
            close(backdrop.frame, expected),
            "底衬正好铺满网页区那一块", "底衬 \(rect(backdrop.frame)) vs 网页区 \(rect(expected))"
        )
        note(
            panel.frame.minX >= expected.minX,
            "浮层没有压到侧边栏上", "浮层左边 \(Int(panel.frame.minX))，网页区左边 \(Int(expected.minX))"
        )
        note(
            expected.insetBy(dx: -1, dy: -1).contains(panel.frame),
            "浮层整个在网页区里面", "\(rect(panel.frame)) 不在 \(rect(expected)) 里"
        )
        note(
            close(panel.frame, WebPeek.cardFrame(in: expected)),
            "卡片摆在算式说的位置上",
            "\(rect(panel.frame)) vs \(rect(WebPeek.cardFrame(in: expected)))"
        )


        let side = panel.frame.minX - expected.minX
        let top = expected.maxY - panel.frame.maxY
        note(
            abs(side / expected.width - 0.10) < 0.01,
            "左右各留网页区宽度的 10%（照 Arc 量的）",
            "留了 \(Int(side))pt，占 \(Int(side / expected.width * 100))%"
        )
        let bottom = panel.frame.minY - expected.minY
        note(
            abs(top - bottom) < 1.5 && top > 0 && top <= 12,
            "卡片上下各留一线（对称、贴边但不顶死）",
            "上边 \(Int(top))pt，下边 \(Int(bottom))pt"
        )
        note(
            WebPeek.headerHeight == AppTheme.topBarHeight,
            "卡片标题栏和主窗顶栏一样高",
            "标题栏 \(Int(WebPeek.headerHeight))pt vs 顶栏 \(Int(AppTheme.topBarHeight))pt"
        )

        //
        host.contentView?.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.3)
        if let content = panel.contentView, let web = firstWebView(in: content) {
            let inContent = web.convert(web.bounds, to: content)
            let below = content.bounds.height - WebPeek.headerHeight
            note(
                abs(inContent.height - below) < 1,
                "页面铺满标题栏底下那一块：没有别的工具栏占走高度",
                "页面高 \(Int(inContent.height))，标题栏底下 \(Int(below))"
            )
        } else {
            note(false, "卡片里找得到那只 WKWebView", "没找到")
        }

        //
        split.sidebar = 480
        host.contentView?.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.4)
        guard let widened = split.detailOnScreen(in: host) else {
            note(false, "拖完还量得出那一块", "报不上来")
            return
        }
        note(
            close(backdrop.frame, widened),
            "侧栏拖宽之后底衬跟着让开了",
            "底衬 \(rect(backdrop.frame)) vs 网页区 \(rect(widened))"
        )
        note(
            panel.frame.minX >= widened.minX,
            "拖宽之后浮层还是没压到侧栏上",
            "浮层左边 \(Int(panel.frame.minX))，网页区左边 \(Int(widened.minX))"
        )
        split.sidebar = 250
        host.contentView?.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.3)

        note(
            ProbeSupport.waitFor(timeout: 20) {
                peek.pane?.currentURL.hasSuffix("target.html") ?? false
            },
            "浮窗里那一页加载完了", peek.pane?.currentURL ?? "没有面板"
        )

        let first = peek.pane
        let profile = UUID().uuidString
        peek.present(url: pages.target.absoluteString, origin: WebPeek.Origin(profile: profile))
        note(peek.pane !== first, "换一份浏览身份，面板整只换掉")
        note(peek.pane?.profile == profile, "新面板用的是新那份身份", peek.pane?.profile ?? "nil")

        let second = peek.pane
        peek.present(url: pages.opener.absoluteString, origin: WebPeek.Origin(profile: profile))
        note(peek.pane === second, "身份没变时沿用同一只面板，只换页")
        note(
            ProbeSupport.waitFor(timeout: 20) {
                peek.pane?.currentURL.hasSuffix("opener.html") ?? false
            },
            "沿用的那只真的换到了新地址", peek.pane?.currentURL ?? "没有面板"
        )

        //
        guard let header = peek.headerView else {
            note(false, "卡片顶上有标题栏", "headerView 是 nil")
            return
        }
        panel.contentView?.layoutSubtreeIfNeeded()
        let headerInPanel = header.convert(header.bounds, to: nil)
        note(
            abs(headerInPanel.width - panel.frame.width) < 1.5
                && abs(headerInPanel.maxY - (panel.contentView?.bounds.maxY ?? 0)) < 1.5
                && abs(headerInPanel.height - WebPeek.headerHeight) < 1.5,
            "标题栏在卡片里、贴着卡片顶、和卡片同宽（不是另一扇窗压在上面）",
            "标题栏 \(rect(headerInPanel))，卡片 \(rect(panel.frame))"
        )
        let keys = [("🔗", header.copyButton), ("在标签页打开", header.promoteButton), ("✕", header.closeButton)]
        note(
            keys.allSatisfy { header.bounds.contains($0.1.frame) && $0.1.frame.width > 0 && !$0.1.isHidden },
            "三颗键都整颗画在标题栏里（没有被卡片或窗边裁掉）",
            keys.map { "\($0.0) \(rect($0.1.frame))" }.joined(separator: "，")
        )
        note(
            header.copyButton.frame.maxX <= header.promoteButton.frame.minX
                && header.promoteButton.frame.maxX <= header.closeButton.frame.minX
                && header.closeButton.frame.maxX <= header.bounds.maxX - 4,
            "键从左到右是 🔗 → 在标签页打开 → ✕，互不重叠，✕ 在最右",
            keys.map { "\($0.0) \(rect($0.1.frame))" }.joined(separator: "，")
        )
        note(
            header.addressArea.maxX <= header.copyButton.frame.minX,
            "标题和地址不会压到键上", "文字到 \(Int(header.addressArea.maxX))，🔗 从 \(Int(header.copyButton.frame.minX))"
        )
        note(
            header.address == peek.pane?.currentURL,
            "标题栏上写的就是面板此刻停的那一页（整条，不只是域名）",
            "标题栏 \(header.address) vs 面板 \(peek.pane?.currentURL ?? "无")"
        )
        peek.pane?.load(pages.target.absoluteString)
        note(
            ProbeSupport.waitFor(timeout: 20) { header.address.hasSuffix("target.html") },
            "翻一页之后标题栏跟着换了", "还停在 \(header.address)"
        )
        note(
            ProbeSupport.waitFor(timeout: 10) { header.pageTitle == "目标" },
            "页面标题报上来之后写在标题栏上", "标题是 \(header.pageTitle ?? "空的")"
        )
        header.setAddress("https://example.org/a?b=1")
        let stripped = header.displayedAddress
        header.setAddress("http://example.org/a")
        let plain = header.displayedAddress
        header.setAddress(peek.pane?.currentURL ?? "")
        note(
            stripped == "example.org/a?b=1" && plain == "http://example.org/a",
            "地址里省掉 https://，http:// 照写", "https → \(stripped)，http → \(plain)"
        )

        let board = NSPasteboard(name: NSPasteboard.Name("ctx.peek.probe"))
        board.clearContents()
        peek.pasteboard = board
        func click(_ view: NSView) {
            let center = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            if let down = mouseEvent(.leftMouseDown, at: center, in: panel),
               let up = mouseEvent(.leftMouseUp, at: center, in: panel) {
                NSApp.sendEvent(down)
                NSApp.sendEvent(up)
            }
        }
        click(header.copyButton)
        note(
            board.string(forType: .string)?.hasSuffix("target.html") ?? false,
            "点 🔗 把当前这一页的地址拷进了剪贴板",
            "剪贴板里是 \(board.string(forType: .string) ?? "空的")"
        )
        board.clearContents()
        let addressPoint = header.convert(NSPoint(x: header.addressArea.midX, y: header.addressArea.midY), to: nil)
        if let down = mouseEvent(.leftMouseDown, at: addressPoint, in: panel),
           let up = mouseEvent(.leftMouseUp, at: addressPoint, in: panel) {
            NSApp.sendEvent(down)
            NSApp.sendEvent(up)
        }
        note(
            board.string(forType: .string)?.hasSuffix("target.html") ?? false,
            "点标题栏上那行地址也拷得走",
            "剪贴板里是 \(board.string(forType: .string) ?? "空的")"
        )
        board.clearContents()
        if let cmdL = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: "l",
            charactersIgnoringModifiers: "l", isARepeat: false, keyCode: 37
        ) {
            panel.sendEvent(cmdL)
        }
        note(
            board.string(forType: .string)?.hasSuffix("target.html") ?? false,
            "⌘L 也拷得走（浏览器里那颗「去地址栏」的键）",
            "剪贴板里是 \(board.string(forType: .string) ?? "空的")"
        )
        board.clearContents()

        if let content = backdrop.contentView {
            let corner = NSPoint(x: 4, y: 4)
            note(content.hitTest(corner) != nil, "压暗那层吃得到点击（不会点穿到底下那一页）", "hitTest 是 nil")
            if let down = mouseEvent(.leftMouseDown, at: corner, in: backdrop),
               let up = mouseEvent(.leftMouseUp, at: corner, in: backdrop) {
                NSApp.sendEvent(down)
                NSApp.sendEvent(up)
            }
            note(peek.isVisible, "点压暗那层不会把浮层关掉")
        }

        peek.onKeyChanged = { _ in }
        let before = peek.isVisible
        click(header.closeButton)
        note(
            before && !peek.isVisible,
            "✕ 点下去真的把浮层关掉了（事件从 NSApp 一路派发下来）",
            "点完还开着 = \(peek.isVisible)"
        )
    }


    @MainActor
    private static func escapeAndPromote(_ pages: Pages, _ log: Checker) {
        func note(_ passed: Bool, _ what: String, _ detail: String = "") {
            log.check(passed, what, detail)
        }

        let host = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 1200, height: 800),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        host.contentView = NSHostingView(rootView: Color.black)
        host.makeKeyAndOrderFront(nil)
        defer { host.orderOut(nil) }

        let peek = WebPeek()
        var promoted: [(url: String, origin: WebPeek.Origin)] = []
        peek.onPromote = { promoted.append((url: $0, origin: $1)) }
        var keyFlags: [Bool] = []
        peek.onKeyChanged = { keyFlags.append($0) }

        // ---- Esc ----
        peek.present(url: pages.target.absoluteString, origin: WebPeek.Origin())
        guard let panel = peek.window as? WebPeekPanel else {
            note(false, "浮窗摆出来了", "没有 panel")
            return
        }
        peek.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        note(keyFlags == [true], "浮窗拿到键盘时报了一声（⌘W 靠它改判）", "收到 \(keyFlags)")

        panel.sendEvent(escape())
        note(!peek.isVisible, "Esc 把浮窗关掉了")
        note(
            ProbeSupport.waitFor(timeout: 3) { peek.pane == nil },
            "淡出跑完之后那只面板放掉了（浮窗是一次性的）"
        )
        note(panel.parent == nil, "淡出跑完之后不再挂在主窗下面")
        note(panel.alphaValue == 0, "淡出真的把它淡到了 0", "alpha=\(panel.alphaValue)")
        note(keyFlags == [true, false], "关掉之后报了一声「不再收键盘」", "收到 \(keyFlags)")

        //
        let before = peek.animationsFinished
        peek.present(url: pages.target.absoluteString, origin: WebPeek.Origin())
        guard let fresh = peek.window else {
            note(false, "重新摆出来了", "没有 panel")
            return
        }
        note(peek.animationsFinished == before, "刚摆出来时淡入还没跑完")
        note(
            peek.alphaWhenShown == 0,
            "摆出来的那一刻是全透明的（淡入才有得淡）",
            "那一刻 alpha=\(peek.alphaWhenShown)"
        )
        let began = Date()
        note(
            ProbeSupport.waitFor(timeout: 3) { peek.animationsFinished > before },
            "淡入跑完了"
        )
        let took = Date().timeIntervalSince(began)
        note(took > 0.15, "淡入真的花了时间，不是瞬间到位", "用了 \(Int(took * 1000))ms")
        note(fresh.alphaValue >= 1, "淡入之后是不透明的", "alpha=\(fresh.alphaValue)")

        let settled = peek.animationsFinished
        peek.present(url: pages.opener.absoluteString, origin: WebPeek.Origin())
        ProbeSupport.settle(0.4)
        note(
            peek.animationsFinished == settled,
            "换一页不重新淡入一遍", "又跑了 \(peek.animationsFinished - settled) 次"
        )

        var closeFlags: [Bool] = []
        peek.onKeyChanged = { closeFlags.append($0) }
        peek.close()
        note(!peek.isVisible, "刚按下关闭时 isVisible 就是 false（不等动画）")
        note(closeFlags == [false], "关的那一下就告诉了菜单「⌘W 别再指着我」", "收到 \(closeFlags)")

        peek.present(url: pages.target.absoluteString, origin: WebPeek.Origin())
        note(peek.isVisible, "淡出没跑完时再点开，浮层立刻又在了")
        ProbeSupport.settle(0.5)
        note(peek.isVisible, "等上一次的淡出该跑完的那会儿，新浮层还在（回调被作废了）")
        note(peek.pane != nil, "新那只面板也没被上一次的收尾顺手放掉")
        peek.close()
        _ = ProbeSupport.waitFor(timeout: 3) { peek.pane == nil }

        // ---- ⤢ ----
        let origin = WebPeek.Origin(
            folder: "f-probe", parent: "s-probe", profile: "p-probe", profileName: "探针身份"
        )
        peek.present(url: pages.opener.absoluteString, origin: origin)
        note(
            ProbeSupport.waitFor(timeout: 20) {
                peek.pane?.chromiumView?.isLoading == false
                    && (peek.pane?.currentURL.hasSuffix("opener.html") ?? false)
            },
            "展开之前先把起点那一页加载完", peek.pane?.currentURL ?? "没有面板"
        )
        peek.pane?.load(pages.target.absoluteString)
        note(
            ProbeSupport.waitFor(timeout: 20) {
                peek.pane?.currentURL.hasSuffix("target.html") ?? false
            },
            "浮窗里翻到了第二页", peek.pane?.currentURL ?? "没有面板"
        )
        peek.promote()
        note(promoted.count == 1, "⤢ 喊了一次 onPromote", "喊了 \(promoted.count) 次")
        note(
            promoted.first?.url.hasSuffix("target.html") ?? false,
            "展开的是此刻停的那一页，不是当初那个地址", promoted.first?.url ?? "无"
        )
        note(promoted.first?.origin == origin, "分组 / 父会话 / 身份原样带过去了")
        note(!peek.isVisible, "展开之后浮窗自己关掉")

        peek.present(url: WebAddress.blank, origin: WebPeek.Origin())
        peek.promote()
        note(promoted.count == 1, "空白页上按展开不建会话", "又喊了 \(promoted.count - 1) 次")
        peek.close()
    }


    @MainActor
    private static func terminalLink(_ log: Checker) {
        func note(_ passed: Bool, _ what: String, _ detail: String = "") {
            log.check(passed, what, detail)
        }

        guard let session = ProbeSupport.fakeSession(id: "peek-term", socket: "", pid: 0) else {
            note(false, "造得出一条终端会话", "解码失败")
            return
        }
        let pane = TerminalPane(session: session)
        var seen: [String] = []
        pane.onOpenURL = { seen.append($0) }

        note(
            pane.state.onOpenURL != nil,
            "state 接上了面板的 onOpenURL 回调"
        )
        let erased: Any = pane.state
        let delegate = erased as? any TerminalSurfaceOpenURLHandlingDelegate
        note(delegate != nil, "包里那只 state 原生接得住 open_url 这条回调了")
        let handledUnknown = delegate?.terminalShouldHandleOpenURL("https://example.com/x", kind: .unknown) ?? false
        note(handledUnknown, "普通链接返回已接管")
        note(seen.isEmpty, "回调返回那一刻还没开（不在 ghostty 的调用栈里当场开）", "收到 \(seen)")
        note(
            ProbeSupport.waitFor(timeout: 2) { seen == ["https://example.com/x"] },
            "⌘ 点链接下一轮就报到了面板上", "收到 \(seen)"
        )

        let handledOsc8 = delegate?.terminalShouldHandleOpenURL("https://example.com/osc8", kind: .osc8) ?? false
        note(handledOsc8, "OSC 8 超链接返回已接管")
        note(
            ProbeSupport.waitFor(timeout: 2) { seen == ["https://example.com/x", "https://example.com/osc8"] },
            "OSC 8 超链接下一轮也报到了面板上", "收到 \(seen)"
        )

        let handledHTML = delegate?.terminalShouldHandleOpenURL("<h1>hi</h1>", kind: .html) ?? false
        let handledText = delegate?.terminalShouldHandleOpenURL("一段文本", kind: .text) ?? false
        ProbeSupport.settle(0.2)
        note(!handledHTML && !handledText && seen.count == 2, "text / html 那两类原样忽略", "收到 \(seen)")
    }


    ///
    ///
    @MainActor
    private static func terminalLinkThroughGhostty(_ log: Checker) {
        func note(_ passed: Bool, _ what: String, _ detail: String = "") {
            log.check(passed, what, detail)
        }

        guard let session = ProbeSupport.fakeSession(id: "peek-term-live", socket: "", pid: 0) else {
            note(false, "造得出一条终端会话", "解码失败")
            return
        }
        let pane = TerminalPane(session: session)
        let emulator = InMemoryTerminalSession(write: { _ in }, resize: { _ in })
        pane.state.configuration = TerminalSurfaceOptions(backend: .inMemory(emulator))

        let host = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 600),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        host.contentView = NSHostingView(rootView: TerminalSurfaceView(context: pane.state))
        host.makeKeyAndOrderFront(nil)
        defer { host.orderOut(nil) }
        guard ProbeSupport.waitFor(timeout: 5, { pane.state.surface != nil }),
              let view = host.contentView.flatMap(terminalView(in:))
        else {
            note(false, "surface 建起来了", "5 秒内没有")
            return
        }

        let url = "https://example.com/live-link"
        emulator.receive(url + "\r\n")
        note(
            ProbeSupport.waitFor(timeout: 5) { emulator.readViewportText()?.contains(url) == true },
            "链接写进屏幕了", emulator.readViewportText() ?? "读不到"
        )
        host.makeFirstResponder(view)

        let peek = WebPeek()
        peek.onKeyChanged = { _ in }
        var seen: [String] = []
        pane.onOpenURL = { opened in
            seen.append(opened)
            peek.present(url: opened, origin: WebPeek.Origin())
            host.makeFirstResponder(nil)
        }

        let local = NSPoint(x: 12, y: view.bounds.height - 8)
        let inWindow = view.convert(local, to: nil)
        func mouse(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(
                with: type, location: inWindow, modifierFlags: [.command],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: host.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )
        }
        guard let down = mouse(.leftMouseDown), let up = mouse(.leftMouseUp) else {
            note(false, "合成得出鼠标事件")
            return
        }
        view.mouseDown(with: down)
        view.mouseUp(with: up)
        note(
            seen.isEmpty,
            "⌘ 点完 mouseUp 返回那一刻回调还没落地（不在 ghostty 的锁里开）", "收到 \(seen)"
        )
        note(
            ProbeSupport.waitFor(timeout: 3) { seen == [url] },
            "下一轮 run loop 链接报到了面板上，地址原样", "收到 \(seen)"
        )
        note(peek.isVisible, "浮窗开出来了")
        peek.close()
        ProbeSupport.settle(0.3)
    }

    @MainActor
    private static func terminalView(in view: NSView) -> TerminalView? {
        if let found = view as? TerminalView { return found }
        for child in view.subviews {
            if let found = terminalView(in: child) { return found }
        }
        return nil
    }


    @MainActor
    private static func filePeek(_ log: Checker) {
        func note(_ passed: Bool, _ what: String, _ detail: String = "") {
            log.check(passed, what, detail)
        }

        let box = ProbeSupport.probeScratch("peek-file")
        let notes = box.appendingPathComponent("notes.md")
        do {
            try FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
            try "# 调查记录\n\n第一条\n".write(to: notes, atomically: true, encoding: .utf8)
        } catch {
            note(false, "造得出探针目录", "\(error)")
            return
        }
        defer { try? FileManager.default.removeItem(at: box) }

        let host = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 1200, height: 800),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        host.contentView = NSHostingView(rootView: Color.black)
        host.makeKeyAndOrderFront(nil)
        defer { host.orderOut(nil) }

        let peek = WebPeek()
        peek.onKeyChanged = { _ in }
        var promoted: [(path: String, origin: WebPeek.Origin)] = []
        peek.onPromoteFile = { promoted.append((path: $0, origin: $1)) }
        var terminals: [String] = []
        peek.onNewTerminal = { terminals.append($0) }

        peek.present(file: notes.path, origin: WebPeek.Origin(folder: "工作区"))
        note(peek.isVisible, "本机文件也摆得出浮窗")
        note(peek.browser != nil, "浮窗里端的是文件面板")
        note(peek.pane == nil, "端着文件的时候没有网页面板", "pane=\(String(describing: peek.pane))")
        note(
            ProbeSupport.waitFor(timeout: 5) { peek.browser?.selected == notes.path },
            "停在它所在的目录上，并且把它选中了",
            "选中的是 \(String(describing: peek.browser?.selected))"
        )
        note(
            peek.browser?.viewing == notes.path, "一上来画的就是那份文件的内容",
            "viewing=\(String(describing: peek.browser?.viewing))"
        )
        note(
            peek.headerView?.address == WebPeek.displayPath(notes.path),
            "标题栏上写的是那条路径",
            "标题栏是 \(peek.headerView?.address ?? "空的")"
        )
        note(
            peek.headerView?.pageTitle == (notes.path as NSString).lastPathComponent,
            "标题栏上的标题是文件名", "标题是 \(peek.headerView?.pageTitle ?? "空的")"
        )
        note(
            peek.headerView?.displayedAddress == (WebPeek.displayPath(notes.path) as NSString).deletingLastPathComponent,
            "标题后面写的是所在目录（文件名不重复写两遍）",
            "写的是 \(peek.headerView?.displayedAddress ?? "空的")"
        )
        let sameBrowser = peek.browser
        peek.present(file: notes.path, origin: WebPeek.Origin(folder: "工作区"))
        note(peek.browser === sameBrowser, "同一条路径再点一次，面板原样留着")

        if let panel = peek.window, let content = panel.contentView {
            panel.layoutIfNeeded()
            _ = ProbeSupport.waitFor(timeout: 3) { !prose(in: content).isEmpty }
            let rendered = prose(in: content).first?.string ?? ""
            note(!rendered.isEmpty, "浮窗里画出了那份 markdown", "正文视图里是「\(rendered.prefix(20))」")
            note(rendered.contains("调查记录") && !rendered.contains("#"),
                 "markdown 在浮窗里也是渲染过的，不是等宽原文", "画出来的是「\(rendered.prefix(20))」")
        } else {
            note(false, "浮窗有内容视图")
        }


        let board = NSPasteboard.withUniqueName()
        peek.pasteboard = board
        peek.copyURL()
        note(board.string(forType: .string) == notes.path, "🔗 拷走的是真路径",
             "拷到的是 \(board.string(forType: .string) ?? "空的")")

        peek.promote()
        note(promoted.map(\.path) == [notes.path], "⤢ 送出去的是此刻在读的那一份",
             "送出去的是 \(promoted.map(\.path))")
        note(promoted.first?.origin.folder == "工作区", "展开落在点它那条会话的分组里",
             "落在 \(String(describing: promoted.first?.origin.folder))")
        note(!peek.isVisible, "⤢ 之后浮窗关掉了")
        note(
            ProbeSupport.waitFor(timeout: 3) { peek.browser == nil },
            "淡出跑完之后那块文件面板也放掉了"
        )

        peek.present(file: box.path, origin: WebPeek.Origin())
        _ = ProbeSupport.waitFor(timeout: 3) { peek.browser?.entries.isEmpty == false }
        peek.promote()
        note(promoted.count == 2 && promoted.last?.path == box.path,
             "看着列表按 ⤢，落成的是那个目录",
             "送出去的是 \(promoted.map(\.path))")

        peek.present(file: box.path, origin: WebPeek.Origin())
        peek.newTerminal(in: box.path)
        note(terminals == [box.path], "「在这儿起个终端」把当前目录交出去了", "收到 \(terminals)")
        note(!peek.isVisible, "起完终端浮窗关掉了")
    }


    @MainActor
    private static func fileLinePeek(_ log: Checker) {
        func note(_ passed: Bool, _ what: String, _ detail: String = "") {
            log.check(passed, what, detail)
        }

        let box = ProbeSupport.probeScratch("peek-line")
        let page = box.appendingPathComponent("OverviewPage.vue")
        let readme = box.appendingPathComponent("README.md")
        do {
            try FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
            try (1 ... 300).map { "line \($0)" }.joined(separator: "\n")
                .write(to: page, atomically: true, encoding: .utf8)
            try (["# 标题"] + (2 ... 300).map { "段落 \($0)" }).joined(separator: "\n")
                .write(to: readme, atomically: true, encoding: .utf8)
        } catch {
            note(false, "造得出探针目录", "\(error)")
            return
        }
        defer { try? FileManager.default.removeItem(at: box) }

        let host = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 1200, height: 800),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        host.contentView = NSHostingView(rootView: Color.black)
        host.makeKeyAndOrderFront(nil)
        defer { host.orderOut(nil) }

        let peek = WebPeek()
        peek.onKeyChanged = { _ in }
        defer { peek.close() }

        func landed(on line: Int) -> (selected: String, visible: Bool)? {
            guard let content = peek.window?.contentView,
                  let text = codeViews(in: content).first,
                  let manager = text.layoutManager, let container = text.textContainer
            else { return nil }
            let ns = text.string as NSString
            let selected = ns.substring(with: text.selectedRange())
            let want = CodeTextView.range(ofLine: line, in: ns)
            let glyphs = manager.glyphRange(forCharacterRange: want, actualCharacterRange: nil)
            var rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
            rect.origin.y += text.textContainerOrigin.y
            return (selected, text.visibleRect.height > 0 && text.visibleRect.contains(rect))
        }
        func waitLanded(_ line: Int, _ expect: String) -> Bool {
            ProbeSupport.waitFor(timeout: 5) {
                peek.window?.contentView?.layoutSubtreeIfNeeded()
                guard let hit = landed(on: line) else { return false }
                return hit.selected == expect && hit.visible
            }
        }

        let path = page.path + ":180"
        let location = Files.locate(path: path)
        note(location == FileLocation(path: page.path, line: 180), "`…vue:180` 拆成真文件 + 第 180 行",
             "拆出来是 \(location)")

        peek.present(file: location.path, line: location.line, origin: WebPeek.Origin())
        note(waitLanded(180, "line 180"), "浮窗停在第 180 行：选中的是它，而且它在可见区里",
             "此刻 \(String(describing: landed(on: 180)))")

        let same = peek.browser
        peek.present(file: page.path, line: 12, origin: WebPeek.Origin())
        note(peek.browser === same, "同一份文件换一行，面板不重建")
        note(waitLanded(12, "line 12"), "再点第 12 行，滚回去了",
             "此刻 \(String(describing: landed(on: 12)))")

        if let text = peek.window?.contentView.flatMap({ codeViews(in: $0).first }) {
            text.scroll(NSPoint(x: 0, y: text.frame.height))
            text.setSelectedRange(NSRange(location: 0, length: 0))
        }
        peek.present(file: page.path, line: 12, origin: WebPeek.Origin())
        note(waitLanded(12, "line 12"), "滚走之后再点同一行，又回到那一行",
             "此刻 \(String(describing: landed(on: 12)))")

        peek.browser?.closeViewing()
        peek.present(file: page.path, line: 250, origin: WebPeek.Origin())
        note(peek.browser?.viewing == page.path, "退回列表后再点，画的是那份文件",
             "viewing=\(String(describing: peek.browser?.viewing))")
        note(waitLanded(250, "line 250"), "并且停在第 250 行",
             "此刻 \(String(describing: landed(on: 250)))")

        peek.present(file: readme.path, line: 200, origin: WebPeek.Origin())
        note(waitLanded(200, "段落 200"), "`README.md:200` 给的是原文，停在第 200 行",
             "此刻 \(String(describing: landed(on: 200)))")
        peek.present(file: page.path, origin: WebPeek.Origin())
        peek.present(file: readme.path, origin: WebPeek.Origin())
        let rendered = ProbeSupport.waitFor(timeout: 3) {
            peek.window?.contentView.map { !prose(in: $0).isEmpty } ?? false
        }
        note(rendered, "不带行号的 markdown 仍按正文渲染")
    }

    @MainActor
    private static func codeViews(in view: NSView) -> [NSTextView] {
        var out: [NSTextView] = []
        if let text = view as? NSTextView, !(text is AgentProseTextView), text.font == CodeTextView.font {
            out.append(text)
        }
        for sub in view.subviews { out += codeViews(in: sub) }
        return out
    }

    @MainActor
    private static func prose(in view: NSView) -> [AgentProseTextView] {
        var out: [AgentProseTextView] = []
        if let text = view as? AgentProseTextView { out.append(text) }
        for sub in view.subviews { out.append(contentsOf: prose(in: sub)) }
        return out
    }


    ///
    /// ```sh
    /// TEXO_PROBE=peekshot app/.build/debug/Context
    /// ```
    ///
    @MainActor
    static func shot() -> Bool {
        let window = NSSize(width: 1440, height: 900)
        let sidebar: CGFloat = 250
        let area = NSRect(
            x: sidebar, y: 0, width: window.width - sidebar, height: window.height
        )
        let card = WebPeek.cardFrame(in: area)

        let hosting = NSView(frame: NSRect(origin: .zero, size: window))
        let background = NSHostingView(
            rootView: HStack(spacing: 0) {
                FakeSidebar().frame(width: sidebar)
                FakePage()
            }
            .frame(width: window.width, height: window.height)
            .preferredColorScheme(.dark)
        )
        background.frame = hosting.bounds
        hosting.addSubview(background)

        let page = NSHostingView(rootView: FakeCard().preferredColorScheme(.dark))
        page.sizingOptions = []
        let header = WebPeekHeaderView()
        header.set(address: "https://example.org/watch?v=abc", title: "示例视频 - Example", icon: .web)
        let cardView = WebPeekCardView(header: header, content: page)
        cardView.appearance = NSAppearance(named: .darkAqua)
        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = 10
        cardView.layer?.masksToBounds = true
        cardView.frame = card
        hosting.addSubview(cardView)

        let backdrop = WebPeekBackdropContent()
        backdrop.frame = area
        hosting.addSubview(backdrop, positioned: .below, relativeTo: cardView)

        let host = NSWindow(
            contentRect: NSRect(origin: .zero, size: window),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        host.contentView = hosting
        host.makeKeyAndOrderFront(nil)
        defer { host.orderOut(nil) }
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.4)

        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-peek.png"
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            print("✗ 取不到位图")
            return false
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            print("✗ 编不出 PNG")
            return false
        }
        try? png.write(to: URL(fileURLWithPath: path))
        print("✓ 画在 \(path)")
        print("  网页区 \(rect(area))  卡片 \(rect(card))"
            + "  左右各留 \(Int(card.minX - area.minX))pt（\(Int((card.minX - area.minX) / area.width * 100))%）"
            + "  上下各留 \(Int(area.maxY - card.maxY))pt")
        return true
    }


    private static func close(_ a: NSRect, _ b: NSRect, tolerance: CGFloat = 1.5) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }

    @MainActor private static func mouseEvent(
        _ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow
    ) -> NSEvent? {
        NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
        )
    }

    @MainActor private static func firstWebView(in view: NSView) -> CTXChromiumView? {
        if let web = view as? CTXChromiumView { return web }
        for sub in view.subviews {
            if let hit = firstWebView(in: sub) { return hit }
        }
        return nil
    }

    private static func rect(_ r: NSRect) -> String {
        "(\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))×\(Int(r.height)))"
    }


    private static func escape() -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        )!
    }

    private struct Pages {
        let opener: URL
        let target: URL
    }

    private static func writePages() -> Pages? {
        let dir = ProbeSupport.probeScratch("peek-probe")
        let opener = dir.appendingPathComponent("opener.html")
        let target = dir.appendingPathComponent("target.html")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try """
            <meta charset=utf-8><title>起点</title>
            <a id=blank href="target.html" target="_blank">开新窗口</a>
            """.write(to: opener, atomically: true, encoding: .utf8)
            try "<meta charset=utf-8><title>目标</title><h1>target</h1>"
                .write(to: target, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        return Pages(opener: opener, target: target)
    }
}

@MainActor
private final class SplitHarnessState: ObservableObject {
    @Published var sidebar: CGFloat

    init(sidebar: CGFloat) { self.sidebar = sidebar }

    func detailOnScreen(in window: NSWindow) -> NSRect? {
        guard let content = window.contentView else { return nil }
        let inWindow = content.convert(content.bounds, to: nil)
        let onScreen = window.convertToScreen(inWindow)
        return NSRect(
            x: onScreen.minX + sidebar, y: onScreen.minY,
            width: onScreen.width - sidebar, height: onScreen.height
        )
    }
}

///
private struct SplitHarness: View {
    let peek: WebPeek
    @ObservedObject var state: SplitHarnessState

    var body: some View {
        HSplitView {
            Color.gray
                .frame(width: state.sidebar)
                .ignoresSafeArea(.container, edges: .top)

            Color.black
                .frame(minWidth: 200, maxWidth: .infinity, maxHeight: .infinity)
                .background(AppTheme.canvas)
                .background(WebPeekArea(peek: peek))
                .ignoresSafeArea(.container, edges: .top)
        }
    }
}


private struct FakeSidebar: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(0 ..< 9, id: \.self) { i in
                HStack(spacing: 8) {
                    Circle().fill(AppTheme.stateIdle).frame(width: 6, height: 6)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(.white.opacity(i == 2 ? 0.34 : 0.16))
                        .frame(width: i == 2 ? 150 : CGFloat(90 + i * 11), height: 9)
                }
            }
            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(AppTheme.sidebar)
    }
}

///
private struct FakePage: View {
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(0 ..< 3, id: \.self) { _ in
                    Circle().fill(AppTheme.mutedText).frame(width: 13, height: 13)
                }
                Capsule().fill(AppTheme.surface).frame(height: 28)
                Circle().fill(AppTheme.mutedText).frame(width: 13, height: 13)
            }
            .padding(.horizontal, 10)
            .frame(height: AppTheme.topBarHeight)
            .background(AppTheme.canvas)
            Rectangle().fill(AppTheme.hairline).frame(height: 1)
            ZStack {
                Color(red: 0.99, green: 0.99, blue: 0.98)
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(0 ..< 14, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 3)
                            .fill(.black.opacity(0.12))
                            .frame(width: CGFloat(320 + (i % 5) * 90), height: 11)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(28)
            }
        }
    }
}

private struct FakeCard: View {
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Circle().fill(.white.opacity(0.9)).frame(width: 30, height: 30)
                Capsule().fill(.white.opacity(0.22)).frame(width: 420, height: 30)
                Spacer()
                Circle().fill(.white.opacity(0.9)).frame(width: 28, height: 28)
            }
            .padding(.horizontal, 18)
            .frame(height: 62)
            .background(Color(red: 0.85, green: 0.16, blue: 0.16))
            ZStack {
                Color(red: 0.13, green: 0.13, blue: 0.14)
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(0 ..< 10, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 4)
                            .fill(.white.opacity(0.14))
                            .frame(width: CGFloat(260 + (i % 4) * 130), height: 13)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(26)
            }
        }
    }
}
