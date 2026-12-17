import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// ```
///
enum AttentionInboxProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        ok = queue() && ok
        ok = visual(shot: false) && ok
        ok = badgeFollowsCount() && ok
        return ok
    }

    ///
    ///
    @MainActor
    private static func badgeFollowsCount() -> Bool {
        var ledger = Ledger()
        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        model.workspaces = Workspaces(list: [Workspace(id: "probe-a", name: "甲")])
        guard let idle = session("iiiiii", title: "闲着的", state: "idle"),
              let waiting = session("wwwwww", title: "在等你", state: "waiting",
                                    why: "Claude needs your permission to use Bash")
        else {
            ledger.check(false, "造得出假会话", "")
            return ledger.ok
        }
        model.ingestForProbe([idle])

        let size = NSSize(width: 220, height: 420)
        let hosting = NSHostingView(rootView: SidebarView(model: model))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        ProbeSupport.settle(0.5)
        defer { window.orderOut(nil) }

        func trayTint(from: CGFloat, to: CGFloat, high: Bool = false) -> Bool {
            guard let shot = Bitmap(view: hosting),
                  let pixels = shot.rep.converting(to: .sRGB, renderingIntent: .relativeColorimetric) else { return false }
            let ink = high ? SidebarInk.priorityHigh : SidebarInk.stateWaiting
            var expected: NSColor?
            hosting.effectiveAppearance.performAsCurrentDrawingAppearance { expected = ink.usingColorSpace(.sRGB) }
            guard let expected else { return false }
            func row(_ points: CGFloat) -> Int {
                max(1, Int(Double(shot.height) * Double(points) / Double(size.height)))
            }
            for y in row(from)..<min(row(to), shot.height) {
                for x in stride(from: 0, to: shot.width * 45 / Int(size.width), by: 2) {
                    if let c = pixels.colorAt(x: x, y: y),
                       abs(c.redComponent - expected.redComponent) < 0.025,
                       abs(c.greenComponent - expected.greenComponent) < 0.025,
                       abs(c.blueComponent - expected.blueComponent) < 0.025 { return true }
                }
            }
            return false
        }

        let rowBand: (from: CGFloat, to: CGFloat) = (from: 40, to: 170)

        ledger.check(!trayTint(from: rowBand.from, to: rowBand.to),
                     "没人等你的时候，待办箱那一行上没有那颗橙数字", "")


        model.ingestForProbe([idle, waiting])
        ProbeSupport.settle(0.4)
        hosting.layoutSubtreeIfNeeded()
        ledger.check(
            !trayTint(from: 0, to: AppTheme.topBarHeight),
            "待办箱不在标题栏那条带里（那里贴着窗口上沿，鼠标得一路够上去）",
            "标题栏 0–\(Int(AppTheme.topBarHeight)) 点上量到了橙色"
        )
        ledger.check(
            !trayTint(from: rowBand.from, to: rowBand.to),
            "有一条在等你时，侧栏里也不摆待办箱入口（设计 v3.0：单子由 ⌘J 摆）",
            "model 那边是 \(model.attentionQueue.count) 条，左侧横带上量到了橙色角标"
        )
        model.togglePriority(.high, for: waiting.id)
        ProbeSupport.settle(0.3)
        ledger.check(!trayTint(from: rowBand.from, to: rowBand.to, high: true),
                     "标成高优先级后，侧栏左侧也没有红色入口角标", "")
        model.toggleAttentionInbox()
        ledger.check(model.attentionInbox.isShown, "⌘J 摆出「等我的」单子", "没摆出来")
        model.toggleAttentionInbox()
        ledger.check(!model.attentionInbox.isShown, "再按一次 ⌘J 收起单子", "还开着")
        if let png = Bitmap(view: hosting)?.rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: "/tmp/texo-attention-row.png"))
            print("  （待办箱那一行画在 /tmp/texo-attention-row.png）")
        }
        if ProcessInfo.processInfo.environment["TEXO_INBOX_BENCH"] == "1",
           let settled = session(waiting.id, title: waiting.displayName, state: "idle") {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                var switches = [Double]()
                let other: NSAppearance.Name = appearance == .aqua ? .darkAqua : .aqua
                for _ in 0..<9 {
                    window.appearance = NSAppearance(named: other)
                    _ = Bitmap(view: hosting)
                    let tick = ProcessInfo.processInfo.systemUptime
                    window.appearance = NSAppearance(named: appearance)
                    _ = Bitmap(view: hosting)
                    switches.append((ProcessInfo.processInfo.systemUptime - tick) * 1000)
                }
                let switchMS = switches.sorted()[4]
                var samples = [Double]()
                for i in 0..<51 {
                    let tick = ProcessInfo.processInfo.systemUptime
                    model.updateForProbe(i.isMultiple(of: 2) ? settled : waiting)
                    hosting.layoutSubtreeIfNeeded()
                    _ = Bitmap(view: hosting)
                    if i > 0 { samples.append((ProcessInfo.processInfo.systemUptime - tick) * 1000) }
                }
                print("inbox sidebar bitmap median_ms=\(samples.sorted()[25]) samples=50 appearance=\(appearance.rawValue) switch_bitmap_median_ms=\(switchMS)")
            }
            window.appearance = nil
            ProbeSupport.settle(0.4)
        }

        return ledger.ok
    }

    @MainActor
    static func shot() -> Bool { visual(shot: true) }

    private struct Ledger {
        var ok = true
        mutating func check(
            _ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = ""
        ) {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }
    }

    private static let socket = "/tmp/texo-probe-not-real.sock"

    private static func session(
        _ id: String, title: String, state: String, why: String? = nil, code: Int32? = nil,
        handoff: String? = nil, parent: String? = nil, kind: ProbeSupport.FakeKind = .claude
    ) -> Session? {
        ProbeSupport.fakeSession(
            id: id, socket: socket, pid: 1, kind: kind, title: title, state: state, why: why,
            code: code, handoff: handoff, parent: parent
        )
    }

    @MainActor
    private static func queue() -> Bool {
        var ledger = Ledger()
        func check(
            _ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = ""
        ) { ledger.check(passed, what, detail()) }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        model.workspaces = Workspaces(list: [
            Workspace(id: "probe-a", name: "甲"), Workspace(id: "probe-b", name: "乙"),
            Workspace(id: "probe-c", name: "丙"),
        ])
        guard let review = session("rrrrrr", title: "整理今天的新闻", state: "waiting",
                                   why: SessionState.reviewPendingReason),
              let ask = session("aaaaaa", title: "修登录页", state: "waiting",
                                why: "Claude needs your permission to use Bash", parent: "bbbbbb"),
              let busy = session("bbbbbb", title: "在跑的", state: "busy"),
              let idle = session("iiiiii", title: "闲着的", state: "idle"),
              let done = session("dddddd", title: "正常退出", state: "exited", code: 0),
              let failed = session("ffffff", title: "挂了的", state: "exited", code: 2),
              let shell = session("ssssss", title: "普通终端", state: "exited", code: -1,
                                  kind: .terminal)
        else {
            check(false, "造得出假会话")
            return false
        }

        model.ingestForProbe([review, ask, busy, idle, done, shell])
        let chrome = SidebarChromeViewModel(model: model, window: model.activeWindow)
        let plain = chrome.snapshot.inbox
        check(plain.total == 2 && plain.high == 0 && plain.normal == 0, "未标优先级时只有总数")
        model.togglePriority(.normal, for: review.id)
        model.togglePriority(.high, for: busy.id)
        _ = ProbeSupport.waitFor { chrome.snapshot.inbox.high == 1 }
        let mixed = chrome.snapshot.inbox
        check(mixed.total == plain.total && mixed.high == 1 && mixed.normal == 1, "入口同时计入继承的高优和显式中优")
        model.togglePriority(.low, for: ask.id)
        check(model.priority(ofSession: ask.id) == .low, "子会话自己的低优覆盖父会话高优")
        model.togglePriority(.low, for: ask.id)
        model.togglePriority(.normal, for: review.id)
        model.switchTo(workspace: "probe-b")
        _ = model.workspaces.adopt(failed.id, into: "probe-b")
        model.ingestForProbe([failed])

        check(model.attentionQueue.count == 3, "七条里只有三条在等你（底账是全部工作区的）",
              "\(model.attentionQueue.map(\.id))")
        check(!model.attentionQueue.contains { $0.id == shell.id },
              "普通终端 `exited(-1)` 不进队 —— 那是「没了」，不是「在等你」")
        check(!model.wantsAttention(shell), "普通 shell 不亮待处理提醒")
        check(model.restorableAgentSessions.allSatisfy { !$0.isShellSession },
              "接回对话入口不包含普通 shell")
        check(model.attentionCounts == ["probe-a": 2, "probe-b": 1],
              "按工作区数：甲 2、乙 1、丙没有（普通终端那条不算数）", "\(model.attentionCounts)")

        let barAtB = model.workspaceBarSnapshot(in: model.activeWindow).chips
        check(model.attentionElsewhere.first?.high == true &&
              barAtB.first?.highWaiting == true,
              "别处清单和工作区胶囊标出高优")
        check(barAtB.first { $0.workspace.id == "probe-b" }?.waiting == 1,
              "站在乙，当前工作区胶囊也保留乙自己的待办数字")
        let inB = model.currentAttentionQueue
        check(inB.map(\.id) == [failed.id], "站在乙，待办箱只列乙里那条", "\(inB.map(\.id))")
        check(model.attentionElsewhere.map { "\($0.workspace.id):\($0.count)" } == ["probe-a:2"],
              "别的工作区：甲 2（丙没有就不列）",
              "\(model.attentionElsewhere.map { "\($0.workspace.id):\($0.count)" })")
        check(model.attentionElsewhereTotal == 2, "待办箱提示里「别的工作区还有几个」是 2")
        check(inB.allSatisfy { $0.since != nil }, "拉到会话那一刻就记下了等待的起点")

        model.jumpToNextAttention()
        check(model.selectedSessionID == failed.id, "⌘J 去乙里那条", model.selectedSessionID ?? "nil")
        model.jumpToNextAttention()
        check(model.selectedSessionID == failed.id, "再按还是它 —— 队里就它一条，不出乙")
        check(model.workspaces.currentID == "probe-b", "⌘J 没把工作区切走")

        model.switchTo(workspace: "probe-a")
        let barAtA = model.workspaceBarSnapshot(in: model.activeWindow).chips
        check(barAtA.first?.isCurrent == true && barAtA.first?.waiting == 2 && barAtA.first?.highWaiting == true,
              "切到甲后，甲胶囊仍保留待办数字和高优标记")
        let inA = model.currentAttentionQueue
        check(inA.map(\.id) == [ask.id, review.id], "站在甲，标了「高」的先", "\(inA.map(\.id))")
        check(
            inA.map(\.label) == ["Claude needs your permission to use Bash", "看结果"],
            "两档各说各的话", "\(inA.map(\.label))"
        )
        check(inA.map(\.needsTerminal) == [true, false], "只有要你动手的那条标「终端」")
        check(model.attentionElsewhere.map { "\($0.workspace.id):\($0.count)" } == ["probe-b:1"],
              "站在甲，别处是乙 1")
        model.jumpToNextAttention()
        check(model.selectedSessionID == ask.id, "⌘J 第一下去队首", model.selectedSessionID ?? "nil")
        model.jumpToNextAttention()
        check(model.selectedSessionID == review.id, "第二下去第二条", model.selectedSessionID ?? "nil")
        model.jumpToNextAttention()
        check(model.selectedSessionID == ask.id, "到尾绕回队首，不去乙", model.selectedSessionID ?? "nil")
        check(model.workspaces.currentID == "probe-a", "还在甲")
        model.jumpToPreviousAttention()
        check(model.selectedSessionID == review.id, "⌘⇧J 反着走", model.selectedSessionID ?? "nil")

        let afterVisit = model.currentAttentionQueue
        check(afterVisit.count == 2, "点开看过的照样在队里", "\(afterVisit.map(\.id))")
        check(afterVisit.first { $0.id == ask.id }?.seen == true, "点开过的那条标成看过")

        let firstSince = afterVisit.first { $0.id == ask.id }?.since
        guard let askBusy = session(ask.id, title: "修登录页", state: "busy"),
              let askAgain = session(ask.id, title: "修登录页", state: "waiting",
                                     why: "Claude needs your permission to use Write")
        else {
            check(false, "造得出改了状态的会话")
            return false
        }
        model.updateForProbe(askBusy)
        check(!model.currentAttentionQueue.contains { $0.id == ask.id }, "它跑起来了就不在队里")
        ProbeSupport.settle(0.05)
        model.updateForProbe(askAgain)
        let again = model.currentAttentionQueue.first { $0.id == ask.id }
        check(again != nil, "它又停下来问第二次，回到队里")
        check(again?.seen == false, "第二次问是新的一件事，看过的标记作废")
        check(
            (again?.since ?? .distantPast) > (firstSince ?? .distantFuture),
            "起点跟着重算", "\(String(describing: again?.since)) vs \(String(describing: firstSince))"
        )
        check(again?.label == "Claude needs your permission to use Write", "理由换成新的那条")

        var archived = ask
        archived.archived = true
        model.updateForProbe(archived)
        check(!model.currentAttentionQueue.contains { $0.id == ask.id }, "归档了就从队里退出")

        model.removeForProbe(failed.id)
        check(model.attentionElsewhere.isEmpty, "乙那条没了，「别的工作区」就空了")
        check(model.attention.waitingSince(failed.id) == nil, "它的起点也忘了")

        return ledger.ok
    }

    @MainActor
    private static func visual(shot: Bool) -> Bool {
        var ledger = Ledger()
        func check(
            _ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = ""
        ) { ledger.check(passed, what, detail()) }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        model.workspaces = Workspaces(list: [
            Workspace(id: "probe-a", name: "甲"), Workspace(id: "probe-b", name: "乙"),
        ])
        guard let review = session("rrrrrr", title: "整理今天的新闻", state: "waiting",
                                   why: SessionState.reviewPendingReason,
                                   handoff: "改了：三条稿子的标题和首图\n要看：第二条的说法我拿不准\n下一步：等你点头就发"),
              let ask = session("aaaaaa", title: "修登录页 —— 顺手把注册页也过一遍", state: "waiting",
                                why: "Claude needs your permission to use Bash"),
              let failed = session("ffffff", title: "跑基准", state: "exited", code: 137),
              let normal = session("nnnnnn", title: "跟进文档", state: "waiting"),
              let elsewhere = session("eeeeee", title: "别处那条", state: "waiting", why: nil),
              let shell = session("ssssss", title: "普通终端", state: "exited", code: -1,
                                  kind: .terminal)
        else {
            check(false, "造得出假会话")
            return false
        }
        model.ingestForProbe([review, ask, normal, failed, shell])
        model.togglePriority(.high, for: ask.id)
        model.togglePriority(.low, for: failed.id)
        model.togglePriority(.normal, for: normal.id)
        model.acknowledge(review)
        model.switchTo(workspace: "probe-b")
        _ = model.workspaces.adopt(elsewhere.id, into: "probe-b")
        model.ingestForProbe([elsewhere])
        model.togglePriority(.high, for: elsewhere.id)
        model.switchTo(workspace: "probe-a")

        if let withHandoff = model.currentAttentionQueue.first(where: { $0.id == review.id }),
           let without = model.currentAttentionQueue.first(where: { $0.id == failed.id }) {
            func height(_ entry: AttentionEntry) -> CGFloat {
                let host = NSHostingView(
                    rootView: AttentionInboxRow(
                        entry: entry, machineLabel: nil, now: Date(), selected: false
                    ) {}
                        .frame(width: 320)
                )
                return host.fittingSize.height
            }
            let tall = height(withHandoff), short = height(without)
            check(tall > short + 30, "带交接的行比不带的高出三行字", "\(tall) vs \(short)")
        } else {
            check(false, "队里找得到带交接和不带交接的两条")
        }

        let sections = AttentionQueue.sections(from: model.currentAttentionQueue)
        check(sections.map(\.priority) == [.high, .normal, .none, .low] &&
              sections.flatMap(\.entries).map(\.id) == [ask.id, normal.id, review.id, failed.id],
              "四档标题与各行显示的优先级一致")
        let size = NSSize(width: 340, height: 480)
        let hosting = NSHostingView(
            rootView: ZStack(alignment: .top) {
                AppTheme.canvas
                VStack {
                    AttentionInboxEntry(model: model, counts: model.inboxCounts["probe-a"] ?? InboxCounts(),
                                        elsewhere: model.attentionElsewhereTotal)
                        .frame(width: 220)
                    AttentionInboxView(model: model) {}
                }
            }
            .frame(width: size.width, height: size.height)
            .preferredColorScheme(Probe.shotScheme)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.4)

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            check(false, "取得到位图")
            return false
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)

        var colors = Set<UInt32>()
        let lightShot = Probe.shotScheme == .light
        // colorAt returns calibrated RGB components. Convert the bitmap with its
        // display profile before comparing a light-theme pixel with the sRGB token.
        let pixels = lightShot ? rep.converting(to: .sRGB, renderingIntent: .relativeColorimetric) : rep
        guard let pixels else { check(false, "位图能转换到 sRGB"); return false }
        let waiting = DesignTokens.State.waiting.lightRGB
        let expected = (Int(waiting >> 16), Int((waiting >> 8) & 255), Int(waiting & 255))
        var sawWaitingOrange = false
        let width = rep.pixelsWide, height = rep.pixelsHigh
        var y = 0
        while y < height {
            var x = 0
            while x < width {
                if let raw = pixels.colorAt(x: x, y: y),
                   let c = raw.colorSpace.colorSpaceModel == .rgb ? raw : raw.usingColorSpace(.sRGB) {
                    let r = Int(c.redComponent * 255), g = Int(c.greenComponent * 255),
                        b = Int(c.blueComponent * 255)
                    colors.insert(UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b))
                    if lightShot {
                        if abs(r - expected.0) < 6, abs(g - expected.1) < 6, abs(b - expected.2) < 6 { sawWaitingOrange = true }
                    } else if r > 180, g > b + 50, r > g + 25, r > b + 100 { sawWaitingOrange = true }
                }
                x += 2
            }
            y += 2
        }
        check(colors.count > 40, "清单真画出来了（颜色种类）", "\(colors.count)")
        check(sawWaitingOrange, "等待那档的橙色点画上去了")
        check(model.currentAttentionQueue.count == 4 && model.attentionElsewhereTotal == 1,
              "画的是甲的四条，底下写着乙还有一条")
        check(!model.currentAttentionQueue.contains { $0.id == shell.id },
              "画出来这张单子里没有那条普通终端")

        if shot || ProcessInfo.processInfo.environment["TEXO_SHOT"] != nil {
            let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-inbox.png"
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
                print("✓ 画在 \(path)")
            }
        }
        window.orderOut(nil)
        return ledger.ok
    }
}
