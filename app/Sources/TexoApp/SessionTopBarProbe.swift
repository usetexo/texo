import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=sessionbar app/.build/debug/Context
/// TEXO_SHOT=/tmp/texo-sessionbar.png TEXO_PROBE=sessionbar app/.build/debug/Context
/// ```
///
///
///
enum SessionTopBarProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ pass: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            let tail = detail()
            print(pass ? "✓ \(what)" : "✗ \(what)" + (tail.isEmpty ? "" : " —— \(tail)"))
            if !pass { ok = false }
        }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let cwd = "/Users/probe/projects/sample"
        guard let local = ProbeSupport.fakeSession(
            id: "aaa111", socket: "/tmp/texo-probe-bar.sock", pid: 1,
            kind: .agentStream(command: ["texo", "claude-app"], cwd: cwd),
            title: "把会话顶栏那两行并成一行，内容包括标题和目录以及是在本地还是远程机器就行了，另外最右边再留一个这个 session 的操作菜单按钮",
            agent: ("claude", cwd)
        ) else {
            print("✗ 造不出事件流会话")
            return false
        }
        let remote = local.tagged(origin: RemoteOrigin(name: "build.host", socket: "/tmp/r.sock"))
        guard let short = ProbeSupport.fakeSession(
            id: "ccc333", socket: "/tmp/texo-probe-bar.sock", pid: 3,
            kind: .agentStream(command: ["texo", "claude-app"], cwd: cwd),
            title: "短", agent: ("claude", cwd)
        ) else {
            print("✗ 造不出短标题那条")
            return false
        }


        check(SessionPlace.directory(of: local) == cwd, "目录取会话自己那份", "\(SessionPlace.directory(of: local) ?? "nil")")
        check(SessionPlace.machine(of: local) == "本机", "本机也有一句话，不是留白")
        check(SessionPlace.machine(of: remote) == "build.host", "远端报的是机器名", SessionPlace.machine(of: remote))
        check(local.canFork, "这条能分叉 —— 那一项该在「⋯」里")
        check(WorkspaceModel().tuiSwitchTarget(for: local) == nil,
              "Claude 原生面板不提供转换到 TUI 的入口")
        if let codexPanel = ProbeSupport.fakeSession(
            id: "codex-p1", socket: "/tmp/texo-probe-bar.sock", pid: 9,
            kind: .agentStream(command: ["texo", "codex-app"], cwd: cwd),
            title: "Codex 面板", agent: ("codex", cwd)
        ) {
            let probeModel = WorkspaceModel()
            probeModel.ingestForProbe([codexPanel])
            check(probeModel.tuiSwitchTarget(for: codexPanel) == nil,
                  "Codex 原生面板不提供转换到 TUI 的入口")
            check(probeModel.resolvedAgentResumeTarget(for: codexPanel)?.id == "probe-agent"
                  && probeModel.resolvedAgentResumeTarget(for: codexPanel)?.cwd == cwd,
                  "Codex 原生面板保留同一会话恢复目标")
        }


        let width: CGFloat = 720
        let height: CGFloat = 160
        let model = WorkspaceModel()
        guard let document = ProbeSupport.fakeSession(
            id: "doc111", socket: "/tmp/texo-probe-doc.sock", pid: 6,
            kind: .web, title: "接口设计文档", createdAt: 6, parent: local.id
        ) else { return false }
        model.ingestForProbe([local, document])
        check(model.documentSessions(for: local.id).map(\.id) == [document.id],
              "当前 Agent 只列出关联的网页资料")
        let stack = VStack(spacing: 0) {
            SessionTopBar(session: local, model: model)
            Rectangle().fill(AppTheme.hairline).frame(height: 1)
            Color.black
        }
        .frame(width: width, height: height)
        .preferredColorScheme(.dark)
        let hosting = NSHostingView(rootView: stack)
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.4)
        defer { window.orderOut(nil) }

        guard let shot = Bitmap(view: hosting) else {
            print("✗ 顶栏画不出来")
            return false
        }
        let scale = shot.scale
        let bandBottom = Int(AppTheme.topBarHeight * scale)
        let canvas = shot.pixel(x: 2, y: 2)
        check(shot.width > 0 && shot.height > 0, "顶栏摆得出来", "\(shot.width)×\(shot.height)")
        let middle = shot.longestRun(row: bandBottom / 2, differingFrom: canvas)
        check(middle.to > middle.from, "顶栏那一行上真画了东西", "\(middle)")

        let longInk = shape(of: runs(in: shot, row: bandBottom / 2, differingFrom: canvas))
        let shortInk = shape(of: inkRuns(
            of: short, model: model, width: width))
        let sameShape = longInk.count == shortInk.count
            && zip(longInk, shortInk).allSatisfy { abs($0 - $1) <= 1 }
        check(
            !longInk.isEmpty && sameShape,
            "标题再长也不挤目录和机器那两枚（长标题那一版已经占掉大半行）",
            "长标题 \(longInk)，短标题 \(shortInk)"
        )

        let belowY = bandBottom + Int(12 * scale)
        let below = shot.pixel(x: shot.width / 2, y: belowY)
        check(
            below.brightnessComponent < 0.05,
            "顶栏底下直接是正文，没有第二条栏",
            "第 \(Int(CGFloat(belowY) / scale)) 点处是 \(below)"
        )


        let anchors = flipped(in: hosting)
        let menuAnchor = anchors.first { $0.superview?.accessibilityLabel() == "会话菜单" }
        check(menuAnchor != nil, "Agent 顶栏有会话菜单按钮")
        guard let anchor = menuAnchor else { return false }
        let barIDs = Set(allSubviews(of: hosting).map { $0.accessibilityIdentifier() })
        check(!barIDs.contains("agent-open-documents"), "顶栏上没有「文档」按钮（文档入口在「⋯」里）", "\(barIDs)")
        check(!barIDs.contains("browser-environment"), "Agent 顶栏上没有「浏览器环境」按钮", "\(barIDs)")
        let frame = anchor.convert(anchor.bounds, to: hosting)
        check(
            abs(frame.midY - AppTheme.topBarHeight / 2) <= 1,
            "它在顶栏里竖直居中", "中线在 \(String(format: "%.1f", frame.midY)) 点"
        )
        check(
            width - frame.maxX <= 16,
            "它贴着最右边",
            "右边还剩 \(String(format: "%.1f", width - frame.maxX)) 点"
        )

        let popped = click(anchor, in: window)
        check(popped.count == 1, "点一下「⋯」弹了一份菜单", "弹了 \(popped.count) 份")
        if let menu = popped.last {
            menu.update()
            ProbeSupport.settle(0.1)
            let titles = menu.items.map(\.title)
            check(menu is SnapshotMenu, "弹的是快照，不是 NSHostingMenu 本体", NSStringFromClass(type(of: menu)))
            check(titles.contains("重命名"), "菜单是这条会话的那一份", "\(titles)")
            check(titles.contains("打开文档"), "Agent 会话可直接打开任务文档", "\(titles)")
            check(titles.contains("分叉"), "分叉搬进来了（顶栏上那枚按钮已经撤掉）", "\(titles)")
            check(!titles.contains("在终端中打开 (TUI)"), "Agent 更多菜单不提供转换到 TUI 的入口", "\(titles)")
            check(titles.contains("归档"), "会话本身的动作也在里面", "\(titles)")
            check(
                menu.items.contains { $0.submenu != nil }, "带子菜单的那几项也在（标签 / 移到…）",
                "\(titles)"
            )
        }


        if let terminal = ProbeSupport.fakeSession(
            id: "ddd444", socket: "/tmp/texo-probe-bar.sock", pid: 4, kind: .terminal, title: "zsh"
        ) {
            let shellIDs = subviewIdentifiers(of: SessionTopBar(session: terminal, model: model), width: width)
            check(!shellIDs.contains("agent-inspector-toggle"), "普通终端顶栏没有右侧信息栏开关", "\(shellIDs)")
            let titles = menuTitles(
                of: SessionTopBar(session: terminal, model: model), width: width, check: check,
                what: "终端 tab"
            )
            check(titles.contains("重命名") && titles.contains("结束会话"), "终端 tab 弹的是会话菜单", "\(titles)")
            check(!titles.contains("分叉"), "终端 tab 的菜单里没有分叉（和侧栏右键一样）", "\(titles)")
        } else {
            check(false, "造得出终端会话")
        }

        if let tuiAgent = ProbeSupport.fakeSession(
            id: "tui445", socket: "/tmp/texo-probe-bar.sock", pid: 44, kind: .codex, title: "Codex TUI",
            agent: ("codex", cwd)
        ) {
            let tuiIDs = subviewIdentifiers(of: SessionTopBar(session: tuiAgent, model: model), width: width)
            check(tuiIDs.contains("agent-inspector-toggle"), "TUI Agent 顶栏摆出右侧信息栏开关", "\(tuiIDs)")
        } else {
            check(false, "造得出 TUI Agent 会话")
        }

        if let web = ProbeSupport.fakeSession(
            id: "eee555", socket: "/tmp/texo-probe-bar.sock", pid: 5, kind: .web, title: "Example"
        ) {
            let pane = WebPane(sessionID: web.id, url: WebAddress.blank)
            let titles = menuTitles(
                of: WebPaneView(pane: pane, sessionMenu: WebSessionMenu(session: web, model: model)),
                width: width, check: check, what: "网页 tab",
                shot: (ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-sessionbar.png")
                    .replacingOccurrences(of: ".png", with: "-web.png")
            )
            check(titles.contains("重命名") && titles.contains("结束会话"), "网页 tab 弹的是会话菜单", "\(titles)")
            check(titles.contains("设为默认页面"), "网页独有的那几项也在（和侧栏右键一样）", "\(titles)")
        } else {
            check(false, "造得出网页会话")
        }


        if let tmuxPanel = ProbeSupport.fakeSession(
            id: "fff666", socket: "/tmp/texo-probe-bar.sock", pid: 7,
            kind: .agentStream(command: ["/opt/texo", "claude-tmux-app"], cwd: cwd),
            title: "Claude 互动", agent: ("claude", cwd)
        ) {
            ok = tuiViewSwitch(panel: tmuxPanel, width: width, check: check) && ok
        } else {
            check(false, "造得出托管 tmux 的 Claude 面板")
        }


        shootPair(local: local, remote: remote, model: model, width: width)

        return ok
    }

    @MainActor
    private static func tuiViewSwitch(
        panel: Session, width: CGFloat, check: (Bool, String, @autoclosure () -> String) -> Void
    ) -> Bool {
        var ok = true
        func expect(_ pass: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            let text = detail()
            check(pass, what, text)
            if !pass { ok = false }
        }
        let model = WorkspaceModel()
        model.ingestForProbe([panel])
        let state = model.activeWindow
        expect(panel.offersTUIView, "claude-tmux-app 面板有终端那一面")
        expect(model.tuiSwitchTarget(for: panel) == nil, "不再提供「在终端中打开 (TUI)」（那会另起一只 Claude）")
        expect(model.tuiViewMode(of: panel.id, in: state) == .terminal, "默认看终端那一面")

        let height = AppTheme.topBarHeight
        let hosting = NSHostingView(rootView: SessionTopBar(session: panel, model: model)
            .environment(\.windowState, state)
            .frame(width: width, height: height).preferredColorScheme(.dark))
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.3)
        defer { window.orderOut(nil) }

        func find<T: NSView>(_ type: T.Type, in view: NSView, id: String? = nil) -> T? {
            if let hit = view as? T, id == nil || hit.identifier?.rawValue == id { return hit }
            for child in view.subviews { if let hit = find(type, in: child, id: id) { return hit } }
            return nil
        }
        expect(find(NativeTUIViewModeSwitch.self, in: hosting) == nil, "顶栏上不再有「面板 | 终端」")
        expect(find(NativeCustomButton.self, in: hosting, id: "agent-open-in-tui") == nil,
               "顶栏上没有「在终端中打开 (TUI)」")
        expect(model.tuiViewMode(of: panel.id, in: state) == .terminal, "一开始是终端")
        model.setTUIViewMode(.panel, of: panel.id, in: state)
        expect(model.tuiViewMode(of: panel.id, in: state) == .panel, "切到面板")
        expect(model.presentedExecution(for: panel, in: state)?.id == panel.id, "面板那一面摆的就是面板自己")
        model.setTUIViewMode(.terminal, of: panel.id, in: state)
        expect(model.tuiViewMode(of: panel.id, in: state) == .terminal, "切回终端")
        expect(model.paneExecution(for: panel, in: state)?.session == nil
               && model.paneExecution(for: panel, in: state)?.waiting != nil,
               "还没有助手时终端那一面先说一句话")
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.2)

        let anchors = flipped(in: hosting)
        if let anchor = anchors.first(where: { $0.superview?.accessibilityLabel() == "会话菜单" }) {
            let titles = click(anchor, in: window).last.map { menu -> [String] in
                menu.update()
                return menu.items.map(\.title)
            } ?? []
            expect(titles.contains("切到面板视图"), "「⋯」里也能切到面板", "\(titles)")
            expect(!titles.contains("在终端中打开 (TUI)"), "「⋯」里没有另起 TUI 那一项", "\(titles)")
        } else {
            expect(false, "找得到「⋯」")
        }

        if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let path = (ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-sessionbar.png")
                .replacingOccurrences(of: ".png", with: "-tuiview.png")
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: path))
                print("  · 「面板 | 终端」那条栏画在 \(path)")
            }
        }
        return ok
    }

    @MainActor
    private static func click(_ anchor: NSView, in window: NSWindow) -> [NSMenu] {
        var popped: [NSMenu] = []
        let original = MenuAnchor.present
        MenuAnchor.present = { menu, _ in popped.append(menu) }
        defer { MenuAnchor.present = original }

        let point = anchor.convert(NSPoint(x: anchor.bounds.midX, y: anchor.bounds.midY), to: nil)
        for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(
                with: kind, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0
            ) else { continue }
            window.sendEvent(event)
            ProbeSupport.settle(0.1)
        }
        return popped
    }

    @MainActor
    private static func menuTitles<V: View>(
        of bar: V, width: CGFloat,
        check: (Bool, String, @autoclosure () -> String) -> Void, what: String,
        shot: String? = nil
    ) -> [String] {
        let height = AppTheme.topBarHeight + 40
        let hosting = NSHostingView(
            rootView: bar.frame(width: width, height: height).preferredColorScheme(.dark)
        )
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.3)
        defer { window.orderOut(nil) }
        if let shot, let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: shot))
                print("  · \(what)那条栏画在 \(shot)")
            }
        }

        let anchors = flipped(in: hosting)
        check(anchors.count == 1, "\(what)的顶栏上有一颗菜单按钮", "找到 \(anchors.count) 个锚点")
        guard let anchor = anchors.first else { return [] }
        let popped = click(anchor, in: window)
        check(popped.count == 1, "点一下\(what)的「⋯」弹了一份菜单", "弹了 \(popped.count) 份")
        guard let menu = popped.last else { return [] }
        menu.update()
        ProbeSupport.settle(0.1)
        return menu.items.map(\.title)
    }

    private static func shape(of runs: [(from: Int, to: Int)]) -> [Int] {
        let body = runs.dropLast(2).suffix(4)
        guard body.count >= 2 else { return [] }
        var out: [Int] = []
        var previous: (from: Int, to: Int)?
        for run in body {
            out.append(run.to - run.from)
            if let previous { out.append(run.from - previous.to) }
            previous = run
        }
        return out
    }

    @MainActor
    private static func inkRuns(
        of session: Session, model: WorkspaceModel, width: CGFloat
    ) -> [(from: Int, to: Int)] {
        let hosting = NSHostingView(
            rootView: SessionTopBar(session: session, model: model)
                .frame(width: width, height: AppTheme.topBarHeight)
                .preferredColorScheme(.dark)
        )
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: AppTheme.topBarHeight)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: AppTheme.topBarHeight),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.3)
        defer { window.orderOut(nil) }
        guard let shot = Bitmap(view: hosting) else { return [] }
        return runs(in: shot, row: shot.height / 2, differingFrom: shot.pixel(x: 2, y: 2))
    }

    @MainActor
    private static func runs(
        in shot: Bitmap, row y: Int, differingFrom reference: NSColor, gap: CGFloat = 3
    ) -> [(from: Int, to: Int)] {
        var result: [(from: Int, to: Int)] = []
        let threshold = Int(gap * shot.scale)
        var current: (from: Int, to: Int)?
        for x in 0..<shot.width {
            guard shot.differs(x: x, y: y, from: reference) else { continue }
            if var open = current, x - open.to <= threshold {
                open.to = x
                current = open
            } else {
                if let open = current { result.append(open) }
                current = (x, x)
            }
        }
        if let open = current { result.append(open) }
        return result.map { (Int(CGFloat($0.from) / shot.scale), Int(CGFloat($0.to) / shot.scale)) }
    }

    @MainActor
    private static func flipped(in view: NSView) -> [MenuAnchorView.Flipped] {
        var found: [MenuAnchorView.Flipped] = []
        func walk(_ v: NSView) {
            if let hit = v as? MenuAnchorView.Flipped { found.append(hit) }
            v.subviews.forEach(walk)
        }
        walk(view)
        return found
    }

    @MainActor
    private static func allSubviews(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(allSubviews)
    }

    @MainActor
    private static func subviewIdentifiers<V: View>(of bar: V, width: CGFloat) -> Set<String> {
        let height = AppTheme.topBarHeight + 40
        let hosting = NSHostingView(
            rootView: bar.frame(width: width, height: height).preferredColorScheme(.dark)
        )
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.2)
        defer { window.orderOut(nil) }
        return Set(allSubviews(of: hosting).map { $0.accessibilityIdentifier() }.filter { !$0.isEmpty })
    }

    @MainActor
    private static func shootPair(
        local: Session, remote: Session, model: WorkspaceModel, width: CGFloat
    ) {
        let view = VStack(spacing: 0) {
            SessionTopBar(session: local, model: model)
            Rectangle().fill(AppTheme.hairline).frame(height: 1)
            SessionTopBar(session: remote, model: model, column: .right)
            Rectangle().fill(AppTheme.hairline).frame(height: 1)
        }
        .frame(width: width)
        .preferredColorScheme(.dark)
        let height = AppTheme.topBarHeight * 2 + 2
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.3)
        defer { window.orderOut(nil) }
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-sessionbar.png"
        try? data.write(to: URL(fileURLWithPath: path))
        print("  · 本机一条、远端一条画在 \(path)（\(rep.pixelsWide)×\(rep.pixelsHigh)）")
    }
}
