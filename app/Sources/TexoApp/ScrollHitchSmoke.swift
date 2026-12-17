import AppKit
import TexoCore
import Combine
import QuartzCore
import SwiftUI

///
/// ```sh
/// ```
///
///
///
///
///
///
///
///
///
///
///
///
///
/// |---|---|---|
///
///
///
///
///
/// Part of the call stack is `CA::Transaction::commit → NSHostingView.layout → ViewGraph.render → …`.
///
///
///
///
enum ScrollHitchSmoke {
    private static let step: CGFloat =
        (ProcessInfo.processInfo.environment["TEXO_LAG_STEP"]).flatMap { Double($0) }.map { CGFloat($0) } ?? 8

    @MainActor private static var started = false

    @MainActor
    static func runIfAsked(model: WorkspaceModel) {
        guard ProcessInfo.processInfo.environment["TEXO_SMOKE"] == "scrollhitch", !started else { return }
        started = true
        inject(into: model)

        DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) {
            guard let window = model.windows.first,
                  let host = NSApp.windows.first(where: { $0.contentView != nil && $0.isVisible }),
                  let scroll = sidebarScrollView(in: host)
            else {
                print("✗ 摆不出真窗口里的侧栏 —— 这条量不了")
                exit(1)
            }
            _ = window
            report(host: host, scroll: scroll, model: model)
        }
    }


    @MainActor
    private static func report(host: NSWindow, scroll: NSScrollView, model: WorkspaceModel) {
        let refresh = refreshPeriod(of: host)
        print(String(format: "屏幕 %.0fHz，一帧预算 %.2f 毫秒", 1 / refresh, refresh * 1000))
        host.level = .floating
        host.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        print("窗口可见性：\(describe(host.occlusionState))")
        let travel = max(0, (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height)
        print(String(format: "侧栏文档 %.0f 点，可滚 %.0f 点，%d 行",
                     scroll.documentView?.frame.height ?? 0, travel, model.rows.count))
        guard travel > 400 else {
            print("✗ 内容不到一屏半，滚不出东西来 —— 换一台有几十行的机器")
            exit(1)
        }

        var failed = 0
        func judge(_ name: String, _ run: Run) {
            let dropped = run.dropped
            let rate = Double(dropped) / Double(max(run.intervals.count, 1))
            print(String(
                format: "  %@：%d 帧，间隔中位 %.2fms p95 %.2fms 最坏 %.2fms —— 掉 %d 帧（%.1f%%）",
                name, run.intervals.count, run.median * 1000, run.p95 * 1000, run.worst * 1000,
                dropped, rate * 100
            ))
            let where_ = run.dropRun
            if dropped > 0 {
                print(String(format: "    掉帧位置：前四分之一 %d / 中间一半 %d / 最后四分之一 %d，最坏几拍 %@",
                             where_.head, where_.body, where_.tail, run.worstFew))
            }
            let ok = rate <= 0.02
            print(ok ? "  ✓ 跟得上手" : "  ✗ 掉帧 \(String(format: "%.1f%%", rate * 100))，超过 2%")
            if !ok { failed += 1 }
        }

        let raw = ProcessInfo.processInfo.environment["TEXO_LAG_RATE"] ?? ""
        if let perSecond = Int(raw), perSecond > 0 {
            guard let churn = churnClosure(model: model) else {
                print("  ! 这个工作区里找不到一条「本机的、没归档的、原始表里也有」的会话"
                    + " —— 换一个工作区（`TEXO_LAG_WS`）再试")
                exit(1)
            }
            let every = max(1, Int((1 / refresh).rounded()) / perSecond)
            var publishes = 0
            var churns = 0
            let watch = model.objectWillChange.sink { _ in publishes += 1 }
            let counted: @MainActor (Int) -> Void = { tick in churns += 1; churn(tick) }
            let run = measure(scroll: scroll, refresh: refresh, churn: counted, every: every)
            watch.cancel()
            print(String(format: "    一条事件 → %.2f 次 objectWillChange（%d 次事件，%d 次发布）",
                         Double(publishes) / Double(max(churns, 1)), churns, publishes))
            judge("滚 + \(perSecond) 条/秒（每 \(every) 帧一条）", run)
        } else {
            judge("光滚（没人推它）", measure(scroll: scroll, refresh: refresh, churn: nil, every: 0))
        }

        let strict = ProcessInfo.processInfo.environment["TEXO_LAG_STRICT"] != nil
        exit(strict && failed > 0 ? 1 : 0)
    }

    private struct Run {
        let intervals: [CFTimeInterval]
        let median: CFTimeInterval
        let p95: CFTimeInterval
        let worst: CFTimeInterval
        let dropped: Int
        let refresh: CFTimeInterval

        var dropRun: (head: Int, body: Int, tail: Int) {
            let n = intervals.count
            guard n > 0 else { return (0, 0, 0) }
            var head = 0, body = 0, tail = 0
            for (i, gap) in intervals.enumerated() where gap > refresh * 1.5 {
                if i < n / 4 { head += 1 } else if i < n * 3 / 4 { body += 1 } else { tail += 1 }
            }
            return (head, body, tail)
        }

        var worstFew: String {
            intervals.sorted(by: >).prefix(5)
                .map { String(format: "%.0f", $0 * 1000) }.joined(separator: "/") + "ms"
        }
    }

    ///
    @MainActor
    private static func measure(
        scroll: NSScrollView, refresh: CFTimeInterval, churn: (@MainActor (Int) -> Void)?, every: Int
    ) -> Run {
        guard let view = scroll.documentView ?? scroll.contentView as NSView? else {
            return Run(intervals: [], median: 0, p95: 0, worst: 0, dropped: 0, refresh: refresh)
        }
        let ticker = Ticker(scroll: scroll, churn: churn, every: every)
        let link = view.displayLink(target: ticker, selector: #selector(Ticker.tick(_:)))
        link.add(to: .main, forMode: .common)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        ticker.armed = true
        RunLoop.main.run(until: Date().addingTimeInterval(4.0))
        link.invalidate()

        let intervals = ticker.intervals
        let sorted = intervals.sorted()
        guard !sorted.isEmpty else {
            return Run(intervals: [], median: 0, p95: 0, worst: 0, dropped: 0, refresh: refresh)
        }
        let dropped = intervals.filter { $0 > refresh * 1.5 }.count
        return Run(
            intervals: intervals,
            median: sorted[sorted.count / 2],
            p95: sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))],
            worst: sorted[sorted.count - 1],
            dropped: dropped,
            refresh: refresh
        )
    }

    @MainActor
    private final class Ticker: NSObject {
        private let scroll: NSScrollView
        private let churn: (@MainActor (Int) -> Void)?
        private let every: Int
        private var last: CFTimeInterval = 0
        private var tickCount = 0
        var armed = false
        var intervals: [CFTimeInterval] = []
        private var down = true

        init(scroll: NSScrollView, churn: (@MainActor (Int) -> Void)?, every: Int) {
            self.scroll = scroll
            self.churn = churn
            self.every = every
        }

        @objc func tick(_ link: CADisplayLink) {
            guard armed else { return }
            let now = link.timestamp
            if last > 0 { intervals.append(now - last) }
            last = now
            tickCount += 1
            if let churn, every > 0, tickCount % every == 0 { churn(tickCount) }

            let travel = max(
                0, (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height
            )
            var y = scroll.contentView.bounds.origin.y + step * (down ? 1 : -1)
            if y >= travel { y = travel; down = false }
            if y <= 0 { y = 0; down = true }
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }


    @MainActor
    private static func refreshPeriod(of window: NSWindow) -> CFTimeInterval {
        let hz = window.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 60
        return 1.0 / CFTimeInterval(max(hz, 1))
    }

    private static func describe(_ state: NSWindow.OcclusionState) -> String {
        state.contains(.visible) ? "可见（数字作数）" : "**被遮住了 —— 系统会降频，这一趟不作数**"
    }

    @MainActor
    private static func sidebarScrollView(in window: NSWindow) -> NSScrollView? {
        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let scroll = view as? NSScrollView,
               (scroll.documentView?.frame.height ?? 0) > scroll.contentView.bounds.height {
                found.append(scroll)
            }
            view.subviews.forEach(walk)
        }
        window.contentView.map(walk)
        return found.min { lhs, rhs in
            lhs.convert(lhs.bounds.origin, to: nil).x < rhs.convert(rhs.bounds.origin, to: nil).x
        }
    }

    @MainActor
    private static func inject(into model: WorkspaceModel) {
        let real = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".texo")
        guard let objects = CoreStateSnapshot.objects(root: real.path)
        else {
            print("✗ 读不到 ~/.texo 的当前会话账本 —— 这条只在有真实数据的机器上有意义")
            exit(1)
        }
        var sessions = objects.compactMap(decode)
        if !(ProcessInfo.processInfo.environment["TEXO_LAG_NOARCHIVED"] ?? "").isEmpty {
            let before = sessions.count
            sessions = sessions.filter { !$0.archived }
            print("（丢掉已归档：\(before) → \(sessions.count) 条）")
        }
        model.ingestForProbe(sessions)
        self.objects = objects
        print("（注入 \(sessions.count)/\(objects.count) 条会话）")
        if let want = ProcessInfo.processInfo.environment["TEXO_LAG_WS"],
           let hit = model.workspaces.list.first(where: { $0.name == want }) {
            model.switchTo(workspace: hit.id)
        }
        self.churnTarget = model.currentSessions.lazy
            .filter { $0.origin == nil && !$0.archived }
            .compactMap { session in objects.first { $0["id"] as? String == session.rawID } }
            .first
        print("（工作区「\(model.workspaces.current.name)」：\(model.currentSessions.count) 条会话）")
    }

    private static nonisolated(unsafe) var objects: [[String: Any]] = []
    private static nonisolated(unsafe) var churnTarget: [String: Any]?

    @MainActor
    private static func churnClosure(model: WorkspaceModel) -> (@MainActor (Int) -> Void)? {
        //
        if ProcessInfo.processInfo.environment["TEXO_LAG_CHURN"] == "publish" {
            return { _ in model.churnForProbe() }
        }
        guard let object = churnTarget else { return nil }
        return { tick in
            var copy = object
            copy["title"] = "hitch-\(tick)"
            if let session = decode(copy) { model.updateForProbe(session) }
        }
    }

    private static func decode(_ object: [String: Any]) -> Session? {
        guard let data = try? JSONSerialization.data(
            withJSONObject: ["seq": 1, "res": "session", "session": object]
        ), let line = String(data: data, encoding: .utf8),
           case let .response(_, .session(session))? = try? BrokerDecoder.decode(line: line)
        else { return nil }
        return session
    }
}
