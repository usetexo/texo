import AppKit
import Darwin
import SwiftUI
import TexoCore

/// `TEXO_PROBE=transcriptscrollcost`: the production AppKit conversation pane
/// (`AgentStreamPaneNSView`, mounted directly like the pane deck does) in an
/// offscreen window, scrolled through a long mixed transcript. Each step moves
/// the clip like a gesture and forces layout + drawing, so it covers row
/// realization, TextKit layout and drawing of newly exposed rows. Cold (first
/// traversal) and warm passes are reported separately.
///
/// Offscreen only: main-thread work and CPU, not presentation timing.
enum TranscriptScrollCostProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ value: Bool, _ label: String) { print("\(value ? "PASS" : "FAIL") \(label)"); ok = value && ok }
        let turns = Int(ProcessInfo.processInfo.environment["TEXO_TRANSCRIPT_COST_TURNS"] ?? "") ?? 300
        let model = AgentStreamModel(probeSessionID: UUID().uuidString)
        defer { model.detach() }
        var seq = 0
        func feed(_ value: [String: Any]) {
            seq += 1
            var value = value
            value["seq"] = seq
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self))
        }
        feed(["type": "session_started", "agent": "codex", "cwd": "/tmp", "capabilities": ["prompt"]])
        for i in 0..<turns {
            feed(["type": "user_message", "text": "第 \(i) 轮：检查侧栏和会话滚动的性能，顺便看一下 `SidebarView.swift` 里的布局。"])
            if i % 2 == 0 {
                feed(["type": "tool_requested", "call_id": "t\(i)", "name": "shell", "summary": "rg -n \"scroll\" app/Sources"])
                feed(["type": "tool_completed", "call_id": "t\(i)", "success": true,
                      "output": (0..<12).map { "app/Sources/TexoApp/File\($0).swift:\($0 * 7): let scroll\($0) = NSScrollView()" }.joined(separator: "\n")])
            }
            var text = "## 第 \(i) 段结论\n\n这一段含 **强调**、`行内代码` 和中文正文。"
                + String(repeating: "长度变化用于检查消息高度，也覆盖换行与断词。", count: i % 6 + 1)
                + "\n\n- 第一项：说明列表排版\n- 第二项：带 [链接](https://example.com/\(i))\n- 第三项\n"
            if i % 3 == 0 {
                text += "\n```swift\nfunc step\(i)(_ value: Int) -> Int {\n    let scaled = value * \(i)\n    return scaled + 1\n}\n```\n"
            }
            if i % 7 == 0 {
                text += "\n| 指标 | 旧 | 新 |\n| --- | --- | --- |\n| p50 | 7.5 | 3.0 |\n| p95 | 14.9 | 5.6 |\n"
            }
            feed(["type": "assistant_message", "item": "a\(i)", "text": text])
        }
        let pane = AgentStreamPaneNSView(model: model)
        // `TEXO_TRANSCRIPT_COST_SIDEBAR=1`: the production sidebar (hosted or AppKit
        // rows per `TEXO_SIDEBAR_APPKIT`) shares the window and receives one
        // session update per step — an agent fleet running while you read.
        let withSidebar = ProcessInfo.processInfo.environment["TEXO_TRANSCRIPT_COST_SIDEBAR"] == "1"
        let sidebarFixture = withSidebar ? SidebarScrollCostProbe.Fixture() : nil
        defer { sidebarFixture?.model.stop() }
        let sidebarWidth: CGFloat = withSidebar ? 250 : 0
        let frame = NSRect(x: -14000, y: -14000, width: 900 + sidebarWidth, height: 760)
        let window = ProbeSupport.OffscreenWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        pane.frame = NSRect(x: sidebarWidth, y: 0, width: 900, height: 760)
        pane.autoresizingMask = [.width, .height]
        container.addSubview(pane)
        if let sidebarFixture {
            _ = ProbeSupport.flushWorkspaceWrites(sidebarFixture.model, timeout: 20)
            let sidebar = NSHostingView(rootView: SidebarList(model: sidebarFixture.model).preferredColorScheme(.dark))
            sidebar.frame = NSRect(x: 0, y: 0, width: sidebarWidth, height: 760)
            sidebar.autoresizingMask = [.height]
            container.addSubview(sidebar)
        }
        window.contentView = container
        window.setFrameOrigin(frame.origin)
        window.appearance = NSAppearance(named: .darkAqua)
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        check(NSScreen.screens.allSatisfy { !window.frame.intersects($0.frame) }, "probe window stays outside every screen")
        func find(_ view: NSView) -> TranscriptTableScrollView? {
            if let scroll = view as? TranscriptTableScrollView { return scroll }
            return view.subviews.lazy.compactMap(find).first
        }
        ProbeSupport.settle(1.0)
        guard let scroll = find(pane), let table = scroll.documentView as? NSTableView, let native = scroll.transcript else {
            print("FAIL production transcript table not found"); return false
        }
        check(ProbeSupport.waitFor(timeout: 5) { !native.hasPendingLayout }, "initial transcript layout settles")
        print("INFO rows=\(table.numberOfRows) document=\(Int(table.frame.height))")

        func cpu() -> Double {
            var own = Darwin.rusage()
            getrusage(RUSAGE_SELF, &own)
            return Double(own.ru_utime.tv_sec + own.ru_stime.tv_sec)
                + Double(own.ru_utime.tv_usec + own.ru_stime.tv_usec) / 1_000_000
        }
        let clip = scroll.contentView
        func position(_ y: CGFloat) {
            clip.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        }
        func validTarget() -> Bool {
            scroll.transcript === native && native.isBound(to: model) && native.cachePaneVisible
                && table.window === window && !table.isHiddenOrHasHiddenAncestor && window.isVisible
                && NSScreen.screens.allSatisfy { !window.frame.intersects($0.frame) }
        }
        guard validTarget() else { print("FAIL invalid initial transcript target"); return false }
        func counters() -> [String: Int] {
            ["bodyHits": native.cachedBodyHits, "transactions": native.transactionCount, "measurements": native.measurementCount,
             "configurations": native.configurationCount, "contentCreations": native.createdContentCount]
        }
        let phases = ProcessInfo.processInfo.environment["TEXO_TRANSCRIPT_COST_PHASES"] == "1"
        var previousCounters = counters()
        func pass() -> (steps: [Double], cpu: Double, travel: CGFloat) {
            var steps: [Double] = []
            var travel: CGFloat = 0
            let started = cpu()
            TranscriptScrollInput.shared.deliver(.gestureBegan, to: scroll)
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            // Bottom → top → bottom, like reading back through history.
            for direction in [-1.0, 1.0] {
                var y = clip.bounds.minY
                var guardSteps = 0
                while guardSteps < 4000 {
                    guard validTarget() else {
                        check(false, "transcript target changed during traversal")
                        break
                    }
                    guardSteps += 1
                    let limit = max(0, clip.documentRect.maxY - clip.bounds.height)
                    if direction < 0 ? y <= 0 : y >= limit - 0.5 { break }
                    let target = min(limit, max(0, y + 90 * direction))
                    // One autorelease pool per step, like one event cycle in the app;
                    // without it AppKit's autoreleased scroller timers, images and
                    // backing stores pile up for the whole probe and read as a leak.
                    autoreleasepool {
                        let began = ProcessInfo.processInfo.systemUptime
                        sidebarFixture?.churn()
                        let updated = phases ? ProcessInfo.processInfo.systemUptime : 0
                        TranscriptScrollInput.shared.deliver(.gestureChanged, to: scroll)
                        position(target)
                        let moved = phases ? ProcessInfo.processInfo.systemUptime : 0
                        container.layoutSubtreeIfNeeded()
                        let laidOut = phases ? ProcessInfo.processInfo.systemUptime : 0
                        window.displayIfNeeded()
                        let drawn = phases ? ProcessInfo.processInfo.systemUptime : 0
                        CATransaction.flush()
                        let end = ProcessInfo.processInfo.systemUptime
                        steps.append((end - began) * 1000)
                        if phases && end - began > 0.00833 {
                            let times = [began, updated, moved, laidOut, drawn, end]
                            let micros = zip(times, times.dropFirst()).map { Int(($1 - $0) * 1_000_000) }
                            print("SLOW step=\(steps.count) update/move/layout/draw/flush µs=\(micros)")
                        }
                    }
                    travel += abs(clip.bounds.minY - y)
                    y = clip.bounds.minY
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
                }
            }
            TranscriptScrollInput.shared.deliver(.gestureEnded, to: scroll)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            ProbeSupport.settle(0.1)
            return (steps, cpu() - started, travel)
        }
        func summary(_ label: String, _ result: (steps: [Double], cpu: Double, travel: CGFloat),
                     clock: String = "synchronousWall") {
            let sorted = result.steps.sorted()
            guard !sorted.isEmpty else { check(false, "\(label) pass produced no steps"); return }
            let p99 = sorted[Int(Double(sorted.count - 1) * 0.99)]
            let current = counters()
            let work = current.reduce(into: [String: Int]()) { counts, entry in
                counts[entry.key] = entry.value - previousCounters[entry.key, default: 0]
            }
            previousCounters = current
            var info = rusage_info_v2()
            _ = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0) }
            }
            let row: [String: Any] = [
                "sidebar": withSidebar ? (SidebarNativeList.enabled ? "appkit" : "hosted") : "none",
                "pass": label, "clock": clock, "steps": sorted.count, "travel": Int(result.travel),
                "p50MS": sorted[sorted.count / 2], "p95MS": sorted[Int(Double(sorted.count - 1) * 0.95)],
                "p99MS": p99, "over8": sorted.filter { $0 > 8 }.count,
                "over16_6": sorted.filter { $0 > 16.6 }.count, "rowWork": work,
                "maxMS": sorted.last!, "totalMS": result.steps.reduce(0, +), "cpuS": result.cpu,
                "over8ms": sorted.filter { $0 > 8.33 }.count, "physFootprint": Int(info.ri_phys_footprint),
            ]
            if label != "cold" && !withSidebar {
                check(p99 <= 16.6, "\(label) p99 \(clock) stays within 16.6 ms")
            }
            print("METRIC transcript-scroll-cost " + String(decoding: try! JSONSerialization.data(
                withJSONObject: row, options: [.sortedKeys]), as: UTF8.self))
        }
        let cold = pass()
        summary("cold", cold)
        check(cold.travel > 20000, "cold pass traverses the long history")
        let warm = pass()
        summary("warm", warm)
        let warm2 = pass()
        summary("warm2", warm2)
        // `TEXO_TRANSCRIPT_COST_PASSES=N`: extra warm traversals to see whether
        // the footprint plateaus (bounded caches) or keeps growing (retention).
        let extra = max(0, (Int(ProcessInfo.processInfo.environment["TEXO_TRANSCRIPT_COST_PASSES"] ?? "") ?? 3) - 3)
        let pause = Double(ProcessInfo.processInfo.environment["TEXO_TRANSCRIPT_COST_PAUSE"] ?? "") ?? 0
        for round in 0..<extra {
            summary("warm\(round + 3)", pass())
            if pause > 0 {
                // Profiling aid: a quiet window for an external `heap`/`vmmap`.
                print("PAUSE \(round + 3)")
                fflush(stdout)
                ProbeSupport.settle(pause)
            }
        }
        // Replay incoming chunks at 60 Hz. Include callbacks in the main thread
        // CPU sample, excluding its idle sleep. Neither clock measures presentation.
        if ProcessInfo.processInfo.environment["TEXO_TRANSCRIPT_COST_STREAM"] == "1" {
            // Keep the same streamed tail, starting position and 60 Hz run loop
            // in both trials. Only withhold incoming events during the upward pass.
            let quiet = ProcessInfo.processInfo.environment["TEXO_TRANSCRIPT_COST_QUIET_UP"] == "1"
            // Leave drawing to AppKit in the paced run to check whether explicitly
            // forcing each commit is responsible for the observed main-thread cost.
            let natural = ProcessInfo.processInfo.environment["TEXO_TRANSCRIPT_COST_RUNLOOP_DRAW"] == "1"
            print("INFO paced drawing=\(natural ? "runLoop" : "forced")")
            for follow in [true, false] {
                let label = follow ? "streamTail" : (quiet ? "quietUp" : "streamUp")
                var steps: [Double] = []
                var syncSteps: [Double] = []
                var samples: [(configured: Int, move: Double, feed: Double, render: Double)] = []
                var travel: CGFloat = 0
                feed(["type": "turn_started"])
                if !follow {
                    TranscriptScrollInput.shared.deliver(.gestureBegan, to: scroll)
                    NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
                }
                let start = cpu()
                for index in 0..<240 {
                    guard validTarget() else { print("FAIL transcript target changed during \(label)"); return false }
                    let configured = native.configurationCount
                    autoreleasepool {
                        let y = clip.bounds.minY
                        let began = ProcessInfo.processInfo.systemUptime
                        let threadStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                        if !follow {
                            TranscriptScrollInput.shared.deliver(.gestureChanged, to: scroll)
                            position(max(0, y - 90))
                        }
                        let moved = phases ? ProcessInfo.processInfo.systemUptime : 0
                        if follow || !quiet {
                            let item = "\(label)-\(index / 40)"
                            switch index % 40 {
                            case 38: feed(["type": "tool_requested", "call_id": item, "name": "shell", "summary": "ls"])
                            case 39: feed(["type": "tool_completed", "call_id": item, "success": true, "output": "ok"])
                            default: feed(["type": "assistant_delta", "item": item, "text": "更多文字 **测量** "])
                            }
                        }
                        let fed = phases ? ProcessInfo.processInfo.systemUptime : 0
                        if !natural {
                            container.layoutSubtreeIfNeeded()
                            window.displayIfNeeded()
                            CATransaction.flush()
                        }
                        let elapsed = ProcessInfo.processInfo.systemUptime - began
                        syncSteps.append(elapsed * 1000)
                        RunLoop.main.run(until: Date().addingTimeInterval(max(0, 1.0 / 60 - elapsed)))
                        steps.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - threadStart) / 1e6)
                        if phases {
                            samples.append((native.configurationCount - configured, (moved - began) * 1000,
                                            (fed - moved) * 1000, (elapsed - (fed - began)) * 1000))
                        }
                        travel += abs(clip.bounds.minY - y)
                    }
                }
                let processCPU = cpu() - start
                if !follow {
                    TranscriptScrollInput.shared.deliver(.gestureEnded, to: scroll)
                    NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
                }
                feed(["type": "turn_completed"])
                ProbeSupport.settle(0.2)
                let gap = clip.documentRect.maxY - clip.bounds.maxY
                check(follow ? abs(gap) < 4 : gap > 1000, "\(label) preserves scroll intent")
                summary(label, (steps, processCPU, travel), clock: "mainThreadCPU")
                guard validTarget() else { print("FAIL invalid final transcript target"); return false }
                if !samples.isEmpty {
                    print("INFO STEP pass index configurations moveMS feedMS forcedRenderMS mainThreadCPUMS")
                }
                for (index, sample) in samples.enumerated() {
                    print("STEP \(label) \(index) \(sample.configured) \(sample.move) \(sample.feed) \(sample.render) \(steps[index])")
                }
                let ordered = syncSteps.sorted()
                let p99 = ordered[Int(Double(ordered.count - 1) * 0.99)]
                print("METRIC \(label) synchronous wall p99MS=\(p99) maxMS=\(ordered.last!)")
                check(p99 <= 16.6, "\(label) synchronous p99 stays within 16.6 ms")
            }
        }
        return ok
    }
}
