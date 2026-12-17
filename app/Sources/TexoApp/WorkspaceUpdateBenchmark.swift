import AppKit
import TexoCore
import SwiftUI

/// A/B fixture: 1,300 sessions, full production root, asynchronous broker events.
/// Measures main-thread update/layout work, not compositor frames or hand feel.
enum WorkspaceUpdateBenchmark {
    @MainActor
    static func run() -> Bool {
        let home = ProbeSupport.claimProbeRoot("workspaceupdatebench")
        defer { ProbeSupport.releaseProbeRoot(home) }
        let model = WorkspaceModel()
        defer { model.stop() }
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        func session(_ i: Int, tick: Int = 0) -> Session {
            ProbeSupport.fakeSession(id: "bench-\(i)", socket: home.appendingPathComponent("missing.sock").path,
                pid: 0, title: "Session \(i) tick \(tick)", state: "exited", code: 0)!
        }
        let sessions = (0..<1300).map { session($0) }
        model.workspaces = Workspaces(list: [
            Workspace(id: "a", name: "A", members: Set(sessions.prefix(900).map(\.id))),
            Workspace(id: "b", name: "B", members: Set(sessions.suffix(400).map(\.id)))])
        model.ingestForProbe(sessions)
        let state = WindowState(workspaceID: "a")
        model.register(state)
        let view = NSHostingView(rootView: RootView(model: model, window: state))
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1200, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        guard NSScreen.screens.allSatisfy({ !$0.frame.intersects(window.frame) }) else {
            print("FAIL benchmark window intersects a display"); return false
        }
        window.contentView = view
        window.orderBack(nil)
        guard NSScreen.screens.allSatisfy({ !$0.frame.intersects(window.frame) }) else {
            window.orderOut(nil)
            print("FAIL benchmark window moved onto a display"); return false
        }
        view.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.2)
        defer { window.orderOut(nil); window.contentView = nil; model.unregister(state) }
        var ok = true
        // Profiling aid: `TEXO_BENCH_MODE=same-workspace TEXO_BENCH_TICKS=600`.
        let env = ProcessInfo.processInfo.environment
        let modes = env["TEXO_BENCH_MODE"].map { [$0] } ?? ["unrelated", "same-workspace", "other-workspace"]
        let ticks = Int(env["TEXO_BENCH_TICKS"] ?? "") ?? 90
        if env["TEXO_BENCH_MODE"] != nil { print("PROFILE-START") }
        for mode in modes {
            var times: [Double] = []
            for tick in 0..<ticks {
                var done = false
                let start = ProcessInfo.processInfo.systemUptime
                DispatchQueue.main.async {
                    switch mode {
                    case "same-workspace": model.updateForProbe(session(300, tick: tick + 1))
                    case "other-workspace": model.updateForProbe(session(1000, tick: tick + 1))
                    default: model.churnForProbe()
                    }
                    DispatchQueue.main.async {
                        view.layoutSubtreeIfNeeded()
                        DispatchQueue.main.async {
                            view.layoutSubtreeIfNeeded()
                            if tick >= 10 { times.append((ProcessInfo.processInfo.systemUptime - start) * 1000) }
                            done = true
                        }
                    }
                }
                if !ProbeSupport.waitFor(timeout: 5, { done }) { ok = false; break }
            }
            guard !times.isEmpty else { return false }
            let sorted = times.sorted()
            print("METRIC workspaceupdatebench " + String(decoding: try! JSONSerialization.data(withJSONObject: [
                "mode": mode, "samples": times.count, "sessions": sessions.count,
                "medianMS": sorted[sorted.count / 2], "p95MS": sorted[Int(Double(sorted.count - 1) * 0.95)],
                "maxMS": sorted.last!, "totalMS": times.reduce(0, +)
            ], options: [.sortedKeys]), as: UTF8.self))
        }
        print("\(ok ? "PASS" : "FAIL") asynchronous full-window benchmark completed offscreen")
        return ok
    }
}
