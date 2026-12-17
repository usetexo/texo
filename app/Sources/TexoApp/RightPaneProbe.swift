import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=rightpane app/.build/debug/Context
/// ```
///
///
///
///
///
///
///
enum RightPaneProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        ok = geometry() && ok
        ok = state() && ok
        ok = layout() && ok
        return ok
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


    @MainActor
    private static func geometry() -> Bool {
        var ledger = Ledger()
        func check(
            _ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = ""
        ) { ledger.check(passed, what, detail()) }

        let size = CGSize(width: 1201, height: 800)

        let alone = SplitGeometry(size: size, rightFraction: nil)
        check(!alone.hasRight && alone.left.width == size.width, "没开右栏时左栏占满", "\(alone.left)")

        let tiny = SplitGeometry(size: CGSize(width: 1, height: 10), rightFraction: 0.5)
        check(!tiny.hasRight, "窄到摆不下时干脆不分栏", "\(String(describing: tiny.right))")

        check(
            alone.column(atX: size.width - 10) == .left,
            "没开右栏时哪儿都算左栏 —— 焦点没有第二个去处"
        )

        let card = SplitGeometry(size: size, rightFraction: 0.42)
        if let cardRight = card.right {
            check(card.left.width + card.gap + cardRight.width + card.margin == size.width,
                  "浮卡：左栏、空隙、卡片、右边距加起来正好等于总宽",
                  "\(card.left.width) + \(card.gap) + \(cardRight.width) + \(card.margin) ≠ \(size.width)")
            check(card.left.width == card.left.width.rounded() && cardRight.width == cardRight.width.rounded(),
                  "浮卡：两栏都落在整点上", "left=\(card.left.width) right=\(cardRight.width)")
            check(cardRight.minY == 0 && cardRight.maxY == size.height - card.margin && card.left.height == size.height,
                  "浮卡：卡片顶和左栏顶齐、底下留一截，左栏照旧到底", "\(cardRight)")
            check(card.column(atX: card.dividerX - 1) == .left && card.column(atX: card.dividerX + 1) == .right,
                  "浮卡：空隙正中两边分属两栏")
            let back = SplitGeometry(size: size, rightFraction: card.fraction(forDividerX: card.dividerX))
            check(back.right?.width == cardRight.width, "浮卡：按拖的位置反算出来的比例摆回去还是同一处",
                  "\(String(describing: back.right?.width)) vs \(cardRight.width)")
        } else {
            check(false, "浮卡：开了右栏就该有右栏", "right=nil")
        }
        return ledger.ok
    }


    @MainActor
    private static func state() -> Bool {
        var ledger = Ledger()
        func check(
            _ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = ""
        ) { ledger.check(passed, what, detail()) }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        model.workspaces = Workspaces(list: [Workspace(id: "probe-a", name: "甲")])
        guard let agent = session(id: "aaaaaa", title: "agent"),
              let doc = session(id: "bbbbbb", title: "文档", web: true)
        else {
            check(false, "造得出两条会话", "")
            return false
        }
        model.ingestForProbe([agent, doc])

        model.open(agent)
        check(model.leftSession?.id == agent.id, "点一条会话它落在左栏")
        check(model.rightSession == nil, "右栏默认没开")

        model.pinToRightColumn(doc)
        check(model.rightSession?.id == doc.id, "钉过去了")
        check(model.leftSession?.id == agent.id, "左栏原来那条一动不动")
        check(model.focusedColumn == .right, "钉完键盘跟着过去")
        check(
            model.visibleSessionIDs == [agent.id, doc.id],
            "两条都算「正看着」—— 回收和常驻名单认的就是这一句",
            "\(model.visibleSessionIDs)"
        )

        model.focusColumn(.left)
        model.open(doc)
        check(model.rightSession?.id == doc.id, "点右栏那条不会把它搬回左栏")
        check(model.leftSession?.id == agent.id, "左边跑着的那个也就没被顶掉")
        check(model.focusedColumn == .right, "那一下挪的是焦点")

        model.pinToRightColumn(agent)
        check(model.rightSession?.id == agent.id, "换钉了另一条")
        check(model.leftSession == nil, "它原来在左栏，左栏让开了")

        model.pinToRightColumn(doc)
        check(ProbeSupport.flushWorkspaceWrites(model), "重开前等候布局与本机偏好保存完成")
        let reopened = WorkspaceModel()
        check(
            reopened.rightSessionID == doc.id,
            "重开 app 之后右栏还钉着它",
            reopened.rightSessionID ?? "nil"
        )

        model.closeRightColumn()
        check(model.rightSession == nil, "收起来了")
        check(model.focusedColumn == .left, "焦点回左栏 —— 那是唯一还看得见的地方")
        check(
            model.sessions.contains { $0.id == doc.id },
            "**会话还在**：收右栏不是结束会话"
        )

        model.pinToRightColumn(doc)
        model.removeForProbe(doc.id)
        check(model.rightSession == nil, "钉着的会话没了，右栏跟着收")
        check(model.rightSessionID == nil, "布局里那一格也清干净了", model.rightSessionID ?? "nil")

        model.pinToRightColumn(agent)
        let other = model.workspaces.add(name: "乙")
        model.switchTo(workspace: other)
        check(model.rightSession == nil, "切到另一个工作区，右栏是那边自己的（空的）")
        check(model.focusedColumn == .left, "切过去焦点一律回左栏")
        model.switchTo(workspace: "probe-a")
        check(model.rightSession?.id == agent.id, "切回来右栏还在")
        check(ProbeSupport.flushWorkspaceWrites(model), "拖分隔条前的基线已保存")

        let before = model.rightColumnFraction
        model.dragRightColumn(to: 0.55)
        check(model.rightColumnFraction == 0.55, "拖到哪儿画面就跟到哪儿")
        check(
            WorkspaceModel().rightColumnFraction == before,
            "**拖的过程中一次盘都没写** —— 一秒一百多次全量写盘只为调个宽度",
            "\(WorkspaceModel().rightColumnFraction)"
        )
        model.commitRightColumnFraction()
        check(ProbeSupport.flushWorkspaceWrites(model), "松手后的本机偏好保存完成")
        check(WorkspaceModel().rightColumnFraction == 0.55, "松手才存下来")
        model.dragRightColumn(to: 0.99)
        model.commitRightColumnFraction()
        check(
            model.rightColumnFraction == SidebarLayout.rightPaneFractionRange.upperBound,
            "拖过头夹回来 —— 只剩一条缝的那一栏比关掉它更难受",
            "\(model.rightColumnFraction)"
        )

        model.closeRightColumn()
        model.focusColumn(.right)
        check(model.focusedColumn == .left, "右栏空着时焦点给不过去")
        return ledger.ok
    }


    @MainActor
    private static func layout() -> Bool {
        var ledger = Ledger()
        func check(
            _ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = ""
        ) { ledger.check(passed, what, detail()) }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        model.workspaces = Workspaces(list: [Workspace(id: "probe-l", name: "布局")])
        guard let left = session(id: "cccccc", title: "左", web: true),
              let right = session(id: "dddddd", title: "右", web: true),
              let hidden = session(id: "eeeeee", title: "藏着的", web: true)
        else {
            check(false, "造得出三条网页会话", "")
            return false
        }
        model.ingestForProbe([left, right, hidden])
        for session in [left, right, hidden] { model.prepareWebPane(for: session) }
        model.open(left)
        model.pinToRightColumn(right)

        let size = NSSize(width: 1200, height: 700)
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let hosting = NSHostingView(rootView: RootView(model: model))
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        settle(hosting)

        guard let leftView = model.webPane(for: left)?.chromiumView,
              let rightView = model.webPane(for: right)?.chromiumView,
              let hiddenView = model.webPane(for: hidden)?.chromiumView
        else {
            check(false, "三只面板都建出来了", "")
            return false
        }

        let leftRect = leftView.convert(leftView.bounds, to: nil)
        let rightRect = rightView.convert(rightView.bounds, to: nil)

        check(
            leftView.window != nil && rightView.window != nil,
            "两只都在窗口里"
        )
        check(
            !isHiddenInHierarchy(leftView) && !isHiddenInHierarchy(rightView),
            "**两只同时看得见** —— 这就是分栏这件事本身",
            "left.hidden=\(isHiddenInHierarchy(leftView)) right.hidden=\(isHiddenInHierarchy(rightView))"
        )
        check(
            isHiddenInHierarchy(hiddenView),
            "没摊开的那只仍然是藏着的：常驻不等于看得见"
        )
        check(
            rightRect.minX >= leftRect.maxX,
            "右栏整个落在左栏右边，没有压在它上面",
            "left=\(rectText(leftRect)) right=\(rectText(rightRect))"
        )
        check(
            abs(rightRect.minX - leftRect.maxX - MacShell.inset) < 0.5,
            "两栏之间隔着浮卡空隙（inset）",
            "缝 = \(rightRect.minX - leftRect.maxX)"
        )
        check(
            abs((leftRect.height - rightRect.height) - MacShell.inset) < 0.5 && rightRect.height > 100,
            "右栏浮卡底部留出 inset 边距，两栏都有高度",
            "\(leftRect.height) vs \(rightRect.height)"
        )
        let detailWidth = rightRect.maxX - leftRect.minX
        let expected = ((detailWidth - MacShell.inset) * model.rightColumnFraction).rounded()
        check(
            abs(rightRect.width - expected) < 0.5,
            "右栏宽度就是那个比例算出来的数",
            "量到 \(rightRect.width)，算出来 \(expected)"
        )
        check(
            leftRect.origin.x == leftRect.origin.x.rounded()
                && rightRect.origin.x == rightRect.origin.x.rounded(),
            "两栏的原点都落在整点上 —— 半个点的原点会让终端整屏发虚",
            "left.x=\(leftRect.origin.x) right.x=\(rightRect.origin.x)"
        )

        model.closeRightColumn()
        settle(hosting)
        let afterClose = leftView.convert(leftView.bounds, to: nil)
        check(
            afterClose.width > leftRect.width + 100,
            "收起右栏之后左栏把整块地方拿回来了",
            "\(leftRect.width) → \(afterClose.width)"
        )
        check(
            isHiddenInHierarchy(rightView),
            "收起来的那只跟着藏回去，不留一只飘在上面的 WKWebView"
        )
        return ledger.ok
    }


    ///
    @MainActor
    static func shot() -> Bool {
        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        model.workspaces = Workspaces(list: [Workspace(id: "probe-s", name: "出图")])
        guard let agent = session(id: "ffffff", title: "claude · 重构侧栏"),
              let doc = session(id: "gggggg", title: "架构文档", web: true)
        else { return false }
        model.ingestForProbe([agent, doc])
        model.open(agent)
        model.pinToRightColumn(doc)

        let size = NSSize(width: 1280, height: 760)
        let hosting = NSHostingView(rootView: RootView(model: model).preferredColorScheme(.dark))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        settle(hosting)

        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-rightpane.png"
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
        print("✓ 两栏的样子画在 \(path)")
        return true
    }


    private static func session(id: String, title: String, web: Bool = false) -> Session? {
        let json = if web {
            """
            {"id":"\(id)","title":"\(title)","kind":"web",
             "url":"about:blank","state":"idle","liveness":"restorable"}
            """
        } else {
            """
            {"id":"\(id)","title":"\(title)","kind":"terminal","command":["zsh"],
             "state":"idle","liveness":"hosted","socket":"/tmp/texo-probe-not-real.sock"}
            """
        }
        return try? JSONDecoder().decode(Session.self, from: Data(json.utf8))
    }

    ///
    @MainActor
    private static func isHiddenInHierarchy(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let node = current {
            if node.isHidden { return true }
            current = node.superview
        }
        return false
    }

    @MainActor
    private static func rectText(_ rect: NSRect) -> String {
        "(\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))×\(Int(rect.height)))"
    }

    @MainActor
    private static func settle(_ view: NSView) {
        for _ in 0 ..< 3 {
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }
    }
}
