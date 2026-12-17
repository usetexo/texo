import AppKit
import Darwin
import SwiftUI
import TexoCore

/// `TEXO_PROBE=sidebarscrollcost`: fixed-workload sidebar scrolling in an
/// offscreen window, for same-binary A/B of the row implementation
/// (`TEXO_SIDEBAR_APPKIT=0` = hosted SwiftUI rows, default = pure AppKit rows).
///
/// 540 sessions (agent / terminal / web mix, 24 groups, notes, tags,
/// priorities, running states) at the production sidebar width. Every step
/// scrolls the clip by 60 points and forces layout and drawing of the window,
/// so the cost includes creating, configuring and rendering newly exposed
/// rows. Cold (first traversal) and warm passes are reported separately.
///
/// **Offscreen only.** It explains main-thread layout/draw work and CPU; it is
/// not presentation timing and not trackpad acceptance (see
/// `docs/scroll-performance/PROTOCOL.md`).
enum SidebarScrollCostProbe {
    @MainActor
    static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("sidebarscrollcost")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = true
        func check(_ value: Bool, _ label: String) { print("\(value ? "PASS" : "FAIL") \(label)"); ok = value && ok }
        let fixture = Fixture()
        let model = fixture.model
        defer { model.stop() }
        check(ProbeSupport.flushWorkspaceWrites(model, timeout: 20), "fixture layout is durable before measuring")

        let width: CGFloat = 250, height: CGFloat = 760
        let host = NSHostingView(rootView: SidebarList(model: model).preferredColorScheme(.dark))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = ProbeSupport.OffscreenWindow(contentRect: host.frame.offsetBy(dx: -12000, dy: -12000),
                                                  styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        check(NSScreen.screens.allSatisfy { !window.frame.intersects($0.frame) }, "probe window stays outside every screen")
        ProbeSupport.settle(0.8)
        guard let scroll = descendants(host).compactMap({ $0 as? NSScrollView })
            .first(where: { $0.documentView is NSTableView }),
              let table = scroll.documentView as? NSTableView else {
            print("FAIL sidebar table not found"); return false
        }
        let appKit = table.delegate is SidebarNativeListCoordinator
        print("INFO implementation=\(appKit ? "appkit" : "hosted") rows=\(table.numberOfRows)")
        check(table.numberOfRows >= 540, "fixture fills the production long sidebar")

        func rusage() -> (cpu: Double, maxRSS: Int) {
            var info = rusage_info_v2()
            _ = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0)
                }
            }
            var own = Darwin.rusage()
            getrusage(RUSAGE_SELF, &own)
            let cpu = Double(own.ru_utime.tv_sec + own.ru_stime.tv_sec)
                + Double(own.ru_utime.tv_usec + own.ru_stime.tv_usec) / 1_000_000
            return (cpu, Int(info.ri_phys_footprint))
        }

        let clip = scroll.contentView
        func position(_ y: CGFloat) {
            clip.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
        }
        func churn() { fixture.churn() }
        func pass(churning: Bool = false) -> (steps: [Double], cpu: Double, travel: CGFloat) {
            var steps: [Double] = []
            var travel: CGFloat = 0
            let start = rusage().cpu
            position(0)
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            let limit = max(0, table.frame.height - clip.bounds.height)
            for direction in [1.0, -1.0] {
                var y = clip.bounds.minY
                while direction > 0 ? y < limit : y > 0 {
                    let target = min(limit, max(0, y + 60 * direction))
                    autoreleasepool {
                        let began = ProcessInfo.processInfo.systemUptime
                        if churning { churn() }
                        position(target)
                        host.layoutSubtreeIfNeeded()
                        window.displayIfNeeded()
                        CATransaction.flush()
                        steps.append((ProcessInfo.processInfo.systemUptime - began) * 1000)
                    }
                    travel += abs(clip.bounds.minY - y)
                    y = clip.bounds.minY
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
                }
            }
            return (steps, rusage().cpu - start, travel)
        }
        func summary(_ label: String, _ result: (steps: [Double], cpu: Double, travel: CGFloat)) {
            let sorted = result.steps.sorted()
            guard !sorted.isEmpty else { return }
            let row: [String: Any] = [
                "implementation": appKit ? "appkit" : "hosted", "pass": label, "steps": sorted.count,
                "travel": Int(result.travel),
                "p50MS": sorted[sorted.count / 2], "p95MS": sorted[Int(Double(sorted.count - 1) * 0.95)],
                "maxMS": sorted.last!, "totalMS": result.steps.reduce(0, +), "cpuS": result.cpu,
                "over8ms": sorted.filter { $0 > 8.33 }.count, "physFootprint": rusage().maxRSS,
            ]
            print("METRIC sidebar-scroll-cost " + String(decoding: try! JSONSerialization.data(
                withJSONObject: row, options: [.sortedKeys]), as: UTF8.self))
        }
        if let directory = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_SHOT"] {
            for (name, y) in [("top", CGFloat(0)), ("middle", CGFloat(2400))] {
                position(y)
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                ProbeSupport.settle(0.3)
                if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    let file = URL(fileURLWithPath: directory)
                        .appendingPathComponent("sidebar-\(appKit ? "appkit" : "hosted")-\(name).png")
                    try? rep.representation(using: .png, properties: [:])?.write(to: file)
                    print("SHOT \(file.path)")
                }
            }
        }
        if let only = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_COST_ONLY"] {
            // Profiling aid: repeat one pass so an external sampler can attach.
            print("PROFILE-START \(only)")
            for round in 0..<6 { summary("\(only)-\(round)", pass(churning: only == "churn")) }
            print("PROFILE-END")
            return ok
        }
        let cold = pass()
        summary("cold", cold)
        check(cold.travel > 8000, "cold pass traverses the whole list")
        let warm = pass()
        summary("warm", warm)
        let warm2 = pass()
        summary("warm2", warm2)
        let churning = pass(churning: true)
        summary("churn", churning)
        check(window.isVisible && !NSApp.windows.contains { $0 !== window && $0.isVisible && $0.screen != nil },
              "only the offscreen probe window is visible")
        return ok
    }


    /// 540 sessions, 24 groups, notes / priorities / status / tags, mixed kinds.
    @MainActor
    final class Fixture {
        static let kinds: [ProbeSupport.FakeKind] = [.codex, .claude, .agentStream(), .web, .terminal]
        let model = WorkspaceModel()
        private var step = 0

        init() {
            let kinds = Self.kinds
            model.ignoreSyncedWorkspaceLayoutForProbe = true
            let states = ["idle", "busy", "idle", "waiting", "idle", "idle", "busy"]
            var sessions: [Session] = []
            for i in 0..<540 {
                let state = states[i % states.count]
                let title = i % 9 == 0 ? "一条比较长的会话标题，用来覆盖截断路径 \(i)" : "Session \(i)"
                let tool = i % 5 == 1 ? "claude" : "codex"
                let agent: (tool: String, cwd: String)? = i % 5 < 3 ? (tool, "/tmp") : nil
                if let session = ProbeSupport.fakeSession(
                    id: "scroll-\(i)", socket: "/tmp/sidebar-scroll-\(i)", pid: 0,
                    kind: kinds[i % kinds.count], title: title, state: state,
                    createdAt: UInt64(1_700_000_000 + i), why: state == "waiting" ? "批准写入" : nil,
                    agent: agent) {
                    var session = session
                    // A few terminal progress bars (OSC 9;4): known percent and unknown.
                    if i % 11 == 0 { session.progress = TerminalProgress(phase: .normal, percent: 40) }
                    else if i % 17 == 0 { session.progress = TerminalProgress(phase: .indeterminate, percent: nil) }
                    sessions.append(session)
                }
            }
            let ids = sessions.map { $0.id }
            model.workspaces = Workspaces(list: [Workspace(id: "scroll", name: "Scroll", members: Set(ids))])
            model.ingestForProbe(sessions)
            model.updateLayout { layout in
                for f in 0..<24 { layout.addFolder(name: "分组 \(f)", id: "group-\(f)") }
                for (i, session) in sessions.enumerated() {
                    if i < 480 {
                        layout.move(session.id, kind: .session, to: "group-\(i % 24)", index: i / 24,
                                    sessions: ids)
                    }
                    if i % 13 == 0 { layout.setNote("下一步：核对第 \(i) 条的结果", for: session.id) }
                    if i % 6 == 0 { layout.setPriority(i % 12 == 0 ? .high : .low, for: session.id) }
                    if i % 8 == 0 { layout.setStatus(.doing, for: session.id) }
                    if i % 10 == 0 { layout.setTags(["perf", "tag\(i % 3)"], for: session.id) }
                }
            }
        }

        /// One `sessionChanged` through the real path: a session flips state and title.
        func churn() {
            step += 1
            let i = (step * 37) % 540
            let kinds = Self.kinds
            if let session = ProbeSupport.fakeSession(
                id: "scroll-\(i)", socket: "/tmp/sidebar-scroll-\(i)", pid: 0, kind: kinds[i % kinds.count],
                title: "Session \(i) · 第 \(step) 步", state: step % 2 == 0 ? "busy" : "idle",
                createdAt: UInt64(1_700_000_000 + i), agent: i % 5 < 3 ? (i % 5 == 1 ? "claude" : "codex", "/tmp") : nil) {
                model.updateForProbe(session)
            }
        }
    }

    @MainActor
    static func descendants(_ view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(descendants)
    }
}
