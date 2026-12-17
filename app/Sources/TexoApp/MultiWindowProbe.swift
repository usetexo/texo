import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=multiwindow app/.build/debug/Context
/// ```
///
///
///
enum MultiWindowProbe {
    @MainActor
    static func run() -> Bool {
        var ledger = Ledger()
        func check(
            _ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = ""
        ) { ledger.check(passed, what, detail()) }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        model.workspaces = Workspaces(list: [
            Workspace(id: "probe-a", name: "甲"),
            Workspace(id: "probe-b", name: "乙"),
        ])
        guard let a1 = session(id: "aaaaa1", title: "甲的页"),
              let b1 = session(id: "bbbbb1", title: "乙的页")
        else {
            check(false, "造得出两条网页会话")
            return false
        }
        model.ingestForProbe([a1, b1])
        model.move(session: b1.id, toWorkspace: "probe-b")
        for session in [a1, b1] { model.prepareWebPane(for: session) }


        let size = NSSize(width: 1100, height: 650)
        func makeWindow(_ state: WindowState, x: CGFloat) -> (NSWindow, NSHostingView<RootView>) {
            let window = ProbeSupport.OffscreenWindow(
                contentRect: NSRect(x: x, y: -10_000, width: size.width, height: size.height),
                styleMask: [.titled, .closable], backing: .buffered, defer: false
            )
            let hosting = NSHostingView(rootView: RootView(model: model, window: state))
            hosting.frame = NSRect(origin: .zero, size: size)
            window.contentView = hosting
            window.makeKeyAndOrderFront(nil)
            settle(hosting)
            return (window, hosting)
        }

        let w1 = WindowState()
        let w2 = WindowState(workspaceID: "probe-b")
        let (n1, h1) = makeWindow(w1, x: -12_000)
        let (n2, h2) = makeWindow(w2, x: -10_000)
        model.register(w1)
        model.register(w2)
        func becomeKey(_ window: NSWindow) {
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        }
        becomeKey(n2)

        check(model.windows.count == 2, "两扇窗都登记进去了", "\(model.windows.count)")
        check(w1.workspaceID == "probe-a", "没定工作区的那扇补成了当前的（甲）", w1.workspaceID ?? "nil")
        check(w2.workspaceID == "probe-b", "明说要乙的那扇就是乙", w2.workspaceID ?? "nil")
        check(model.windowCoordinator.host(for: w1).window === n1 && model.windowCoordinator.host(for: w2).window === n2, "各自记住了承载自己的 NSWindow")
        check(model.activeWindow === w2, "最后拿到前面的那扇是「当前」")
        check(model.workspaces.currentID == "probe-b", "`currentID` 跟着当前那扇窗", model.workspaces.currentID)


        func sessionIDs(in window: WindowState) -> Set<String> {
            Set(model.rows(in: window).compactMap { row in
                if case let .session(session) = row.node { return session.id }
                return nil
            })
        }
        check(sessionIDs(in: w1) == [a1.id], "甲窗的树只有甲的会话", "\(sessionIDs(in: w1))")
        check(sessionIDs(in: w2) == [b1.id], "乙窗的树只有乙的会话", "\(sessionIDs(in: w2))")

        model.open(a1, in: w1)
        model.open(b1, in: w2)
        settle(h1)
        settle(h2)
        check(w1.selection == DragPayload.session(a1.id).text, "甲窗选中了甲的页")
        check(w2.selection == DragPayload.session(b1.id).text, "乙窗选中了乙的页")
        check(model.leftSession(in: w1)?.id == a1.id, "甲窗左栏画的是甲的页")
        check(model.leftSession(in: w2)?.id == b1.id, "乙窗左栏画的是乙的页")

        guard let aView = model.webPane(for: a1)?.chromiumView,
              let bView = model.webPane(for: b1)?.chromiumView
        else {
            check(false, "两只面板都建出来了")
            return false
        }
        check(aView.window === n1, "甲的页那只 WKWebView 挂在甲窗里", describe(aView.window, n1, n2))
        check(bView.window === n2, "乙的页那只挂在乙窗里", describe(bView.window, n1, n2))

        model.select(nil, in: w1)
        check(w2.selection == DragPayload.session(b1.id).text, "甲窗清掉选中，乙窗的选中原样")
        check(model.selection == DragPayload.session(b1.id).text, "不带窗参数的 `selection` 读到的是当前那扇（乙）的")
        model.open(a1, in: w1)


        becomeKey(n1)
        settle(h1)
        check(model.activeWindow === w1, "甲窗拿到前面，「当前」换成它")
        check(model.workspaces.currentID == "probe-a", "`currentID` 也跟着换", model.workspaces.currentID)
        model.switchTo(workspace: "probe-b", in: w1)
        settle(h1)
        settle(h2)
        check(w1.workspaceID == "probe-a", "在甲窗里切到乙：甲窗不动", w1.workspaceID ?? "nil")
        check(model.activeWindow === w2, "—— 动的是乙窗：它被提到前面，「当前」也跟着到了乙窗")

        model.switchToNeighborWorkspace(-1)
        settle(h1)
        check(model.activeWindow === w1 && w2.workspaceID == "probe-b", "⌘⌥← 撞上别的窗正显示的工作区，去那扇窗")


        //
        guard let w1Before = Bitmap(view: h1), let w2Before = Bitmap(view: h2) else {
            check(false, "两扇窗都画得出来")
            return false
        }
        var narrowed = SessionFilter()
        narrowed.text = "根本没有这条会话"
        model.setFilter(narrowed, in: w1)
        settle(h1)
        settle(h2)
        check(sessionIDs(in: w1).isEmpty, "甲窗按自己那份条件裁掉了", "\(sessionIDs(in: w1))")
        check(sessionIDs(in: w2) == [b1.id], "乙窗一条都没少", "\(sessionIDs(in: w2))")
        check(
            model.filter(in: w2).text.isEmpty,
            "乙窗那份筛选条件还是空的", "挂着「\(model.filter(in: w2).text)」"
        )
        guard let w1After = Bitmap(view: h1), let w2After = Bitmap(view: h2) else {
            check(false, "改完筛选两扇窗还画得出来")
            return false
        }
        check(sidebarDiffers(w1Before, w1After), "甲窗的侧栏跟着重画了", "一个像素都没动")
        check(
            !sidebarDiffers(w2Before, w2After),
            "**乙窗的侧栏纹丝不动**",
            "乙窗跟着变了 —— 侧栏读的多半是「当前那扇窗」的条件，不是自己这扇的"
        )

        model.setFilter(SessionFilter(), in: w1)
        settle(h1)
        check(sessionIDs(in: w1) == [a1.id], "清掉条件，甲窗的会话回来了", "\(sessionIDs(in: w1))")

        guard let w1BeforeSort = Bitmap(view: h1), let w2BeforeSort = Bitmap(view: h2) else {
            check(false, "改排序前两扇窗都画得出来")
            return false
        }
        model.setSort(.name, in: w1)
        settle(h1)
        settle(h2)
        check(model.sort(in: w2) == .manual, "乙窗那摊还是手动顺序", "成了 \(model.sort(in: w2).label)")
        guard let w1AfterSort = Bitmap(view: h1), let w2AfterSort = Bitmap(view: h2) else {
            check(false, "改完排序两扇窗还画得出来")
            return false
        }
        check(sidebarDiffers(w1BeforeSort, w1AfterSort), "甲窗顶上那颗图标跟着亮了", "一个像素都没动")
        check(
            !sidebarDiffers(w2BeforeSort, w2AfterSort),
            "**乙窗的侧栏纹丝不动**（排序这一路）",
            "乙窗跟着变了 —— 侧栏读的多半是「当前那扇窗」的排序，不是自己这扇的"
        )
        model.setSort(.manual, in: w1)
        settle(h1)

        model.filterBinding(in: w2).onlyWeb.wrappedValue = true
        check(model.filter(in: w2).onlyWeb && !model.filter(in: w1).onlyWeb,
              "非当前窗的网页筛选绑定只修改自己的工作区")
        check(model.topBarSnapshot(in: w2).filter.onlyWeb,
              "网页筛选进入顶栏快照，按钮能随之刷新")
        model.filterBinding(in: w2).onlyAgents.wrappedValue = true
        check(model.filter(in: w2).onlyAgents && !model.filter(in: w2).onlyWeb,
              "侧栏绑定可从网页直接切到 Agent")
        model.filterBinding(in: w2).onlyAgents.wrappedValue = false
        check(model.webPane(for: a1)?.chromiumView === aView
                && model.webPane(for: b1)?.chromiumView === bView,
              "类型筛选来回切换保留已打开的网页面板")


        model.move(session: a1.id, toWorkspace: "probe-b")
        settle(h1)
        settle(h2)
        check(w1.selection == nil, "搬走了甲窗选中的那条，甲窗让出选中")
        check(sessionIDs(in: w1).isEmpty, "甲窗的树空了", "\(sessionIDs(in: w1))")
        check(sessionIDs(in: w2) == [a1.id, b1.id], "乙窗的树多了它", "\(sessionIDs(in: w2))")
        check(aView.window === n2, "**它那只 WKWebView 真的挪到了乙窗**", describe(aView.window, n1, n2))
        check(aView.superview != nil, "而且挂在视图树上，不是悬着", "")

        model.move(session: a1.id, toWorkspace: "probe-a")
        settle(h1)
        settle(h2)
        check(aView.window === n1, "搬回甲，它又回到甲窗", describe(aView.window, n1, n2))


        let extra = WindowState()
        model.register(extra)
        check(model.windows.count == 2, "全都上屏了，再登记一扇没定工作区的窗，它登记不进去", "\(model.windows.count)")


        model.open(b1, in: w2)
        model.removeWorkspace("probe-b")
        settle(h1)
        settle(h2)
        check(model.windows.count == 1 && model.windows.first === w1, "乙窗没有东西可画，关掉了", "\(model.windows.count)")
        check(model.activeWindow === w1, "「当前」回到剩下那扇")
        check(model.workspaces.owns(b1.id, in: "probe-a"), "乙的会话交给了隔壁（甲）")
        check(sessionIDs(in: w1) == [a1.id, b1.id], "甲窗的树里现在两条都在", "\(sessionIDs(in: w1))")
        check(bView.window === n1, "乙的页那只面板跟着到了甲窗", describe(bView.window, n1, n2))

        n1.close()
        return ledger.ok
    }

    @MainActor
    private static func sidebarDiffers(_ before: Bitmap, _ after: Bitmap) -> Bool {
        guard before.width == after.width, before.height == after.height else { return true }
        let band = min(Int(200 * after.scale), after.width)
        for y in stride(from: 0, to: after.height, by: 2) {
            for x in stride(from: 0, to: band, by: 2) {
                let (old, new) = (before.pixel(x: x, y: y), after.pixel(x: x, y: y))
                let delta = abs(old.redComponent - new.redComponent)
                    + abs(old.greenComponent - new.greenComponent)
                    + abs(old.blueComponent - new.blueComponent)
                if delta > 0.05 { return true }
            }
        }
        return false
    }

    private struct Ledger {
        var ok = true

        mutating func check(
            _ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = ""
        ) {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }
    }

    private static func session(id: String, title: String) -> Session? {
        let json = """
        {"id":"\(id)","title":"\(title)","kind":"web",
         "url":"about:blank","state":"idle","liveness":"restorable"}
        """
        return try? JSONDecoder().decode(Session.self, from: Data(json.utf8))
    }

    @MainActor
    private static func describe(_ window: NSWindow?, _ n1: NSWindow, _ n2: NSWindow) -> String {
        guard let window else { return "不在任何窗里" }
        if window === n1 { return "在甲窗" }
        if window === n2 { return "在乙窗" }
        return "在别的窗里"
    }

    @MainActor
    private static func settle(_ view: NSView) {
        for _ in 0 ..< 3 {
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }
    }
}
