import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=sidebarlag app/.build/debug/Context
/// ```
///
///
///
///
///
///
enum SidebarLagProbe {
    private static let sidebarWidth: CGFloat = 250
    private static let windowHeight: CGFloat = 760

    private static let step: CGFloat = 60

    @MainActor
    static func run() -> Bool {
        guard let real = copyRealData() else { return false }
        defer { ProbeSupport.releaseProbeRoot(real.root) }

        print("  [隔离自检] claimProbeRoot 给的 root = \(real.root.path)")
        print("  [隔离自检] setenv 之后 getenv(TEXO_HOME) = \(String(cString: getenv("TEXO_HOME") ?? strdup("(空)")))")
        print("  [隔离自检] ProcessInfo 读到的 TEXO_HOME = \(ProcessInfo.processInfo.environment["TEXO_HOME"] ?? "(空)")")
        print("  [隔离自检] Paths.root() 实际用的 = \(Paths.root())")

        let model = WorkspaceModel()
        model.ingestForProbe(real.sessions)
        if let want = ProcessInfo.processInfo.environment["TEXO_LAG_WS"],
           let hit = model.workspaces.list.first(where: { $0.name == want }) {
            model.switchTo(workspace: hit.id)
        }
        for folder in model.layout.folders where folder.collapsed {
            model.layout.toggleCollapsed(folder.id)
        }
        print("  （工作区「\(model.workspaces.current.name)」：\(model.currentSessions.count) 条会话，"
            + "全展开后 \(model.rows.count) 行）")
        guard model.rows.count > 20 else {
            print("✗ 只有 \(model.rows.count) 行 —— 这条自检要的是真实密度，"
                + "换一台有几十行的机器再跑")
            return false
        }

        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }


        guard let full = measureSidebar(model: model) else {
            print("✗ 摆不出侧栏，或者内容还没一屏半高 —— 量不到「滚动卡」")
            return false
        }
        report("没人动它", full)
        let frame = 1.0 / Double(NSScreen.main?.maximumFramesPerSecond ?? 60)
        let budget = frame * 2
        print(String(format: "  （这块屏 %.0fHz，一帧 %.2fms，判据两帧 = %.1fms）",
                     1 / frame, frame * 1000, budget * 1000))
        check(full.p95 < budget,
              "滚一格，主线程 p95 在两帧之内",
              String(format: "p95=%.1fms 最坏=%.1fms", full.p95 * 1000, full.worst * 1000))


        print("")
        var rowsCost: [TimeInterval] = []
        for _ in 1 ... 30 {
            let start = ProcessInfo.processInfo.systemUptime
            _ = model.rows.count
            rowsCost.append(ProcessInfo.processInfo.systemUptime - start)
        }
        let rows = summarize(rowsCost)
        print(String(format: "  读一次 model.rows：中位 %.2fms（%d 条会话 → %d 行）",
                     rows.median * 1000, model.currentSessions.count, model.rows.count))

        let target = model.currentSessions.first { $0.origin == nil && !$0.archived }
        guard let target,
              let object = real.objects.first(where: { $0["id"] as? String == target.rawID })
        else {
            print("  ! 找不到一条能改名的会话，第三段跳过")
            return ok
        }
        let churn: @MainActor (Int) -> Void = { tick in
            if let session = retitled(object, to: "probe-\(tick)") {
                model.updateForProbe(session)
            }
        }
        guard let base = measureSidebar(model: model, churn: churn) else {
            print("  ! 灌事件那一趟摆不出来，跳过")
            return ok
        }
        report("一格灌一条 sessionChanged", base)
        print(String(format: "  → 一条事件让这一格贵了 %.1fms（%.1f 倍）",
                     (base.median - full.median) * 1000,
                     base.median / max(full.median, 1e-9)))
        print(String(
            format: "  %@ p95=%.1fms（两帧 = %.1fms）—— 一条事件约值两帧，账不在侧栏，见 TEXO_SMOKE=scrollhitch",
            base.p95 < budget ? "✓" : "!", base.p95 * 1000, budget * 1000
        ))


        steadyState(model: model, churn: churn)
        return ok
    }

    ///
    ///
    @MainActor
    private static func steadyState(model: WorkspaceModel, churn: @MainActor (Int) -> Void) {
        let rounds = Int(ProcessInfo.processInfo.environment["TEXO_LAG_ROUNDS"] ?? "") ?? 600
        guard rounds > 0 else { return }
        let hosting = NSHostingView(rootView: SidebarView(model: model).frame(width: sidebarWidth))
        hosting.frame = NSRect(x: 0, y: 0, width: sidebarWidth, height: windowHeight)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(3.0)
        defer { window.orderOut(nil) }

        let start = ProcessInfo.processInfo.systemUptime
        var tChurn = 0.0, tLayout = 0.0, tDisplay = 0.0, tRunloop = 0.0
        for tick in 1 ... rounds {
            var m = ProcessInfo.processInfo.systemUptime
            churn(tick)
            tChurn += ProcessInfo.processInfo.systemUptime - m; m = ProcessInfo.processInfo.systemUptime
            hosting.layoutSubtreeIfNeeded()
            tLayout += ProcessInfo.processInfo.systemUptime - m; m = ProcessInfo.processInfo.systemUptime
            hosting.displayIfNeeded()
            tDisplay += ProcessInfo.processInfo.systemUptime - m; m = ProcessInfo.processInfo.systemUptime
            defer { tRunloop += ProcessInfo.processInfo.systemUptime - m }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
        }
        let spent = ProcessInfo.processInfo.systemUptime - start
        print(String(format: "    拆开：灌事件 %.1fms · 布局 %.1fms · display %.1fms · runloop %.1fms（每轮）",
                     tChurn / Double(rounds) * 1000, tLayout / Double(rounds) * 1000,
                     tDisplay / Double(rounds) * 1000, tRunloop / Double(rounds) * 1000))
        print(String(format: "  推一次重画：%d 轮共 %.1fs，平均 %.1fms/轮",
                     rounds, spent, spent / Double(rounds) * 1000))
    }


    private struct Sample {
        let median: TimeInterval
        let p95: TimeInterval
        let worst: TimeInterval
        let steps: Int
    }

    private static func report(_ title: String, _ sample: Sample) {
        print(String(
            format: "  %@：滚 %d 格，中位 %.1fms，p95 %.1fms，最坏 %.1fms",
            title, sample.steps, sample.median * 1000, sample.p95 * 1000, sample.worst * 1000
        ))
    }

    ///
    @MainActor
    private static func measureSidebar(
        model: WorkspaceModel, churn: (@MainActor (Int) -> Void)? = nil
    ) -> Sample? {
        let hosting = NSHostingView(rootView: SidebarView(model: model).frame(width: sidebarWidth))
        hosting.frame = NSRect(x: 0, y: 0, width: sidebarWidth, height: windowHeight)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(3.0)
        defer { window.orderOut(nil) }

        guard let scroller = findScrollView(hosting),
              let document = scroller.documentView
        else {
            print("  ! 摆不出 NSScrollView —— 侧栏这一趟根本没画出来")
            return nil
        }
        let travel = document.bounds.height - scroller.contentSize.height
        guard travel > windowHeight else {
            print(String(format: "  ! 内容只有 %.0f 点，可滚 %.0f 点，不到一屏（%.0f）—— 量不出滚动卡",
                         document.bounds.height, travel, windowHeight))
            return nil
        }

        var costs: [TimeInterval] = []
        var offset: CGFloat = 0
        scroller.contentView.scroll(to: .zero)
        scroller.reflectScrolledClipView(scroller.contentView)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.3)

        var tick = 0
        while offset < travel {
            offset += step
            tick += 1
            let start = ProcessInfo.processInfo.systemUptime
            churn?(tick)
            scroller.contentView.scroll(to: NSPoint(x: 0, y: min(offset, travel)))
            scroller.reflectScrolledClipView(scroller.contentView)
            hosting.layoutSubtreeIfNeeded()
            hosting.displayIfNeeded()
            costs.append(ProcessInfo.processInfo.systemUptime - start)
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.016))
        }
        return summarize(costs)
    }

    private static func summarize(_ costs: [TimeInterval]) -> Sample {
        let sorted = costs.sorted()
        guard !sorted.isEmpty else { return Sample(median: 0, p95: 0, worst: 0, steps: 0) }
        return Sample(
            median: sorted[sorted.count / 2],
            p95: sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))],
            worst: sorted[sorted.count - 1],
            steps: sorted.count
        )
    }


    private struct RealData {
        let root: URL
        let sessions: [Session]
        let objects: [[String: Any]]
    }

    @MainActor
    private static func copyRealData() -> RealData? {
        let real = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".texo")
        let fm = FileManager.default

        guard let objects = CoreStateSnapshot.objects(root: real.path)
        else {
            print("✗ 读不到 ~/.texo 的当前会话账本 —— 这条自检只在有真实数据的机器上有意义")
            return nil
        }

        let home = ProbeSupport.claimProbeRoot()
        for name in ["favicons", "layout.json", "workspaces.json", "settings.json"] {
            let target = home.appendingPathComponent(name)
            try? fm.removeItem(at: target)
            try? fm.copyItem(at: real.appendingPathComponent(name), to: target)
        }

        let sessions: [Session] = objects.compactMap { object in
            guard let data = try? JSONSerialization.data(
                withJSONObject: ["seq": 1, "res": "session", "session": object]
            ), let line = String(data: data, encoding: .utf8),
               case let .response(_, .session(session))? = try? BrokerDecoder.decode(line: line)
            else { return nil }
            return session
        }
        print("  （解出 \(sessions.count)/\(objects.count) 条会话）")
        return RealData(root: home, sessions: sessions, objects: objects)
    }

    private static func retitled(_ object: [String: Any], to title: String) -> Session? {
        var changed = object
        changed["title"] = title
        guard let data = try? JSONSerialization.data(
            withJSONObject: ["seq": 1, "res": "session", "session": changed]
        ), let line = String(data: data, encoding: .utf8),
           case let .response(_, .session(session))? = try? BrokerDecoder.decode(line: line)
        else { return nil }
        return session
    }

    @MainActor
    static func findScrollView(_ view: NSView) -> NSScrollView? {
        if let scroller = view as? NSScrollView { return scroller }
        for child in view.subviews {
            if let found = findScrollView(child) { return found }
        }
        return nil
    }
}
