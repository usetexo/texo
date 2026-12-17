import AppKit
import TexoCore
import Darwin
import SwiftUI

/// Measures public hit testing and completed layout in the production root.
/// No synthesized system input; these timings are not presented-frame rates.
enum ScrollPathProbe {
    private final class FixtureConnection: AgentPanelConnection, @unchecked Sendable {
        func send(_ object: [String: Any]) throws {}
        func detach() {}
    }
    @MainActor static func run() -> Bool {
        if ProcessInfo.processInfo.environment["TEXO_SCROLL_PATH_LIVE"] == "1",
           ProcessInfo.processInfo.environment["TEXO_SCROLL_PATH_VISIBLE"] != "1" {
            print("FAIL visible scroll capture disabled; explicit reserved timeslot required")
            return false
        }
        let root = ProbeSupport.claimProbeRoot("scrollpath")
        defer { ProbeSupport.releaseProbeRoot(root) }
        let model = WorkspaceModel()
        let replay: [[String: Any]]?
        if let file = ProcessInfo.processInfo.environment["TEXO_SCROLL_PATH_EVENTS"] {
            guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return false }
            replay = text.split(separator: "\n").compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            }
            guard replay?.isEmpty == false else { return false }
        } else { replay = nil }
        model.workspaces = Workspaces(list: [Workspace(id: "scrollpath", name: "滚动路径")])
        let sessions = (0..<540).compactMap { i in
            ProbeSupport.fakeSession(id: "sp\(i)", socket: "/tmp/texo-scrollpath-\(i).sock", pid: 0,
                kind: i < 6 ? .agentStream() : .codex, title: "会话 \(i) · 长列表滚动")
        }
        guard sessions.count == 540 else { return false }
        model.ingestForProbe(sessions)
        for paneCount in [1, 6] {
            for session in sessions.prefix(paneCount).reversed() {
                model.open(session)
                ProbeSupport.settle(0.1)
                if ProcessInfo.processInfo.environment["TEXO_SCROLL_PATH_FIXTURE"] == "1" {
                    model.agentStreamModel(for: session)?.detach()
                    model.paneCoordinator.agents[session.id] = AgentStreamModel(
                        probeSessionID: session.id, agentTool: "codex", connection: FixtureConnection())
                }
                guard let stream = model.agentStreamModel(for: session) else { return false }
                if stream.messages.isEmpty {
                    var seq = 0
                    func feed(_ event: [String: Any]) {
                        var event = event; seq += 1; event["seq"] = seq
                        stream.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
                    }
                    feed(["type": "session_started", "agent": "codex", "cwd": "/tmp", "capabilities": ["prompt"]])
                    replay?.forEach(feed)
                    for i in 0..<(replay == nil ? 150 : 0) {
                        feed(["type": "user_message", "text": "检查第 \(i) 段。"])
                        feed(["type": "assistant_message", "item": "h\(i)", "text": "**正文** `代码` [链接](https://example.com)\n\n" + String(repeating: "长会话滚动测试。", count: i % 7 + 1)])
                    }
                }
            }
            // Install the isolated models before SwiftUI creates native
            // coordinators. Replacing a model underneath an existing pane
            // leaves that coordinator bound to the previous model's gate.
            let host = NSHostingView(rootView: RootView(model: model).preferredColorScheme(.dark))
            host.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
            let window = ProbeSupport.OffscreenWindow(
                contentRect: host.frame.offsetBy(dx: -10000, dy: -10000),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            window.orderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            ProbeSupport.settle(1)
            let scrolls = descendants(host).compactMap { $0 as? NSScrollView }.filter {
                !$0.isHiddenOrHasHiddenAncestor && ($0.documentView?.frame.height ?? 0) > $0.bounds.height + 500
            }
            guard let sidebar = scrolls.first(where: { $0.frame.width < 430 }),
                  let transcript = scrolls.first(where: { $0 is TranscriptTableScrollView }) else {
                print("FAIL scrollpath missing production scroll views"); return false
            }
            var validateTranscript: () -> Bool = { !transcript.isHiddenOrHasHiddenAncestor }
            if ProcessInfo.processInfo.environment["TEXO_SCROLL_PATH_FIXTURE"] == "1" {
                let visible = model.agentDeckSnapshot(in: model.activeWindow).entries.filter { $0.column != nil }
                let expected = visible.first
                let native = transcript as? TranscriptTableScrollView
                let coordinator = native?.transcript
                print("TRACE fixture visible=\(visible.count) host=\(expected?.stream.hostIdentity ?? "none") messages=\(expected?.stream.messages.count ?? -1) bound=\(expected.map { e in coordinator?.isBound(to: e.stream) ?? false } ?? false) gate=\(coordinator?.cachePaneVisible ?? false)")
                guard visible.count == 1, let expected,
                      expected.stream.hostIdentity == "probe", expected.stream.messages.count == 150,
                      let native, let coordinator,
                      coordinator.isBound(to: expected.stream), coordinator.cachePaneVisible else {
                    print("FAIL fixture native target is not bound to the visible isolated model")
                    return false
                }
                validateTranscript = {
                    coordinator.isBound(to: expected.stream) && coordinator.cachePaneVisible
                        && model.paneCoordinator.agents[expected.sessionID] === expected.stream
                        && !native.isHiddenOrHasHiddenAncestor
                }
                print("FIXTURE native target validated session=\(expected.sessionID) gate=visible")
            }
            print("TRACE scrollpath panes=\(model.liveAgentPanes(in: model.activeWindow).count) nativeViews=\(descendants(host).count)")
            if ProcessInfo.processInfo.environment["TEXO_SCROLL_INPUT_BENCH"] == "1" {
                if paneCount == 1 { continue }
                let input = TranscriptScrollInput()
                let token = input.add(transcript) { _ in }
                let point = transcript.convert(NSPoint(x: transcript.bounds.midX, y: transcript.bounds.midY), to: nil)
                input.forward(.gestureBegan, in: window, at: point, momentum: false)
                for _ in 0..<100 { input.forward(.gestureChanged, in: window, at: point, momentum: false) }
                var before = rusage()
                _ = getrusage(RUSAGE_SELF, &before)
                let started = ProcessInfo.processInfo.systemUptime
                for _ in 0..<10000 { input.forward(.gestureChanged, in: window, at: point, momentum: false) }
                let wall = ProcessInfo.processInfo.systemUptime - started
                var after = rusage()
                _ = getrusage(RUSAGE_SELF, &after)
                input.forward(.gestureEnded, in: window, at: point, momentum: false)
                input.remove(token)
                let cpu = Double(after.ru_utime.tv_sec - before.ru_utime.tv_sec)
                    + Double(after.ru_utime.tv_usec - before.ru_utime.tv_usec) / 1_000_000
                    + Double(after.ru_stime.tv_sec - before.ru_stime.tv_sec)
                    + Double(after.ru_stime.tv_usec - before.ru_stime.tv_usec) / 1_000_000
                let result: [String: Any] = ["panes": paneCount, "events": 10000,
                    "wallMS": wall * 1000, "cpuMS": cpu * 1000,
                    "rehit": ProcessInfo.processInfo.environment["TEXO_SCROLL_REHIT"] == "1"]
                print("METRIC scrollinput " + String(decoding: try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
                return true
            }
            if ProcessInfo.processInfo.environment["TEXO_SCROLL_PATH_LIVE"] == "1" {
                if paneCount == 1 { continue }
                let target = ProcessInfo.processInfo.environment["TEXO_SCROLL_PATH_REGION"] == "transcript" ? transcript : sidebar
                let fixture = ProcessInfo.processInfo.environment["TEXO_SCROLL_PATH_FIXTURE"] == "1"
                if fixture {
                    guard model.paneCoordinator.agents.count == 6,
                          model.paneCoordinator.agents.values.allSatisfy({ $0.hostIdentity == "probe" && $0.messages.count == 150 }) else {
                        print("FAIL fixture count or model identity"); return false
                    }
                    print("FIXTURE six stable probe connections; 150 messages each")
                }
                let result = ScrollPresentationProbe.run(window: window, host: host, scroll: target)
                return result && (!fixture || model.paneCoordinator.agents.values.allSatisfy { $0.hostIdentity == "probe" })
            }
            if ProcessInfo.processInfo.environment["TEXO_SCROLL_PATH_SCHEDULED"] == "1" {
                if paneCount == 1 { continue }
                let region = ProcessInfo.processInfo.environment["TEXO_SCROLL_PATH_REGION"] == "transcript" ? "transcript" : "sidebar"
                let target = region == "transcript" ? transcript : sidebar
                return ScrollScheduledProbe.run(scroll: target, paneCount: paneCount, region: region,
                    validateTarget: region == "transcript" ? validateTranscript : { !sidebar.isHiddenOrHasHiddenAncestor })
            }
            for (label, scroll) in [("sidebar", sidebar), ("transcript", transcript)] {
                let clip = scroll.contentView
                let native = (scroll.documentView as? NSTableView)?.delegate as? NativeSidebarList.Coordinator
                let configurations = native?.configurationCount ?? 0
                let transactions = native?.heightTransactionCount ?? 0
                let churnStream = label == "transcript" && ProcessInfo.processInfo.environment["TEXO_SCROLL_CONFIG_CHURN"] == "1"
                    ? model.agentDeckSnapshot(in: model.activeWindow).entries.first(where: { $0.column != nil })?.stream : nil
                var cpuBefore = rusage()
                _ = getrusage(RUSAGE_SELF, &cpuBefore)
                var composerGatePublishes = 0
                var transcriptGatePublishes = 0
                let gateWatches = churnStream.map { stream in
                    (stream.paneGate.objectWillChange.sink { _ in MainActor.assumeIsolated { composerGatePublishes += 1 } },
                     stream.transcriptGate.objectWillChange.sink { _ in MainActor.assumeIsolated { transcriptGatePublishes += 1 } })
                }
                var hit: [Double] = [], layout: [Double] = [], display: [Double] = []
                print("TRACE \(label) documentWidth=\(scroll.documentView?.frame.width ?? 0) viewportWidth=\(clip.bounds.width) layered=\(scroll.layer != nil) opaque=\(scroll.isOpaque)")
                for tick in 0..<300 {
                    if let churnStream {
                        let event: [String: Any] = ["type": "configuration_applied", "seq": 100000 + tick, "model": "unchanged-probe"]
                        churnStream.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
                    }
                    let reach = max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height)
                    let y = CGFloat(tick < 150 ? tick : 299 - tick) / 150 * min(reach, 6000)
                    let start = ProcessInfo.processInfo.systemUptime
                    clip.scroll(to: NSPoint(x: 0, y: y)); scroll.reflectScrolledClipView(clip)
                    host.layoutSubtreeIfNeeded()
                    RunLoop.main.run(mode: .default, before: Date())
                    layout.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                    let draw = ProcessInfo.processInfo.systemUptime
                    window.displayIfNeeded(); CATransaction.flush()
                    display.append((ProcessInfo.processInfo.systemUptime - draw) * 1000)
                    let point = host.convert(NSPoint(x: clip.bounds.midX + CGFloat(tick % 17), y: clip.bounds.midY + CGFloat(tick % 23)), from: clip)
                    let t = ProcessInfo.processInfo.systemUptime
                    for _ in 0..<10 { _ = host.hitTest(point) }
                    hit.append((ProcessInfo.processInfo.systemUptime - t) * 100)
                }
                ProbeSupport.settle(0.05)
                func stats(_ values: [Double]) -> [String: Double] {
                    let s = values.sorted()
                    return ["p50": s[s.count / 2], "p95": s[Int(Double(s.count) * 0.95)], "max": s.last!]
                }
                var usage = rusage()
                _ = getrusage(RUSAGE_SELF, &usage)
                let cpuMS = Double(usage.ru_utime.tv_sec - cpuBefore.ru_utime.tv_sec
                    + usage.ru_stime.tv_sec - cpuBefore.ru_stime.tv_sec) * 1000
                    + Double(usage.ru_utime.tv_usec - cpuBefore.ru_utime.tv_usec
                    + usage.ru_stime.tv_usec - cpuBefore.ru_stime.tv_usec) / 1000
                let result: [String: Any] = ["panes": paneCount, "region": label,
                    "hitMS": stats(hit), "layoutMS": stats(layout), "displayMS": stats(display), "cpuMS": cpuMS,
                    "configurationEvents": churnStream == nil ? 0 : 300,
                    "composerGatePublishes": composerGatePublishes, "transcriptGatePublishes": transcriptGatePublishes,
                    "configurations": (native?.configurationCount ?? 0) - configurations,
                    "heightTransactions": (native?.heightTransactionCount ?? 0) - transactions,
                    "cachedRows": native?.cells.count ?? 0, "peakRSSBytes": usage.ru_maxrss]
                print("METRIC scrollpath " + String(decoding: try! JSONSerialization.data(withJSONObject: result, options: .sortedKeys), as: UTF8.self))
                withExtendedLifetime(gateWatches) {}
            }
        }
        return true
    }

    @MainActor private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
}
