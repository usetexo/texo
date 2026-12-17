import TexoCore
import AppKit
import Darwin
import SwiftUI

/// Delayed layout, message anchoring, cancellation, and remounting through the real controller.
enum TranscriptControllerProbe {
    @MainActor
    private final class Subject: TranscriptScrollSubject {
        let scrollSession = TranscriptScrollSession()
        var scrollOffset: CGFloat?
        var viewportAnchor: TranscriptViewportAnchor?
        var awayFromBottom = false
        var jumpTicket = 0
        var seen = 0
        func markSeen() { seen += 1 }
    }

    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) {
            print("\(value ? "PASS" : "FAIL") \(name)")
            ok = value && ok
        }
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 600, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let document = Document(frame: NSRect(x: 0, y: 0, width: 600, height: 2000))
        scroll.documentView = document
        window.contentView = scroll
        window.orderFront(nil)
        let history = TranscriptHistoryScroll()
        let row = TranscriptLayoutMarker(frame: NSRect(x: 0, y: 500, width: 1, height: 0))
        document.addSubview(row)
        history.register(row, id: 10)
        let tail = TranscriptLayoutMarker(frame: NSRect(x: 0, y: 1987, width: 1, height: 1))
        document.addSubview(tail)
        let edge = TranscriptBottomEdge()
        edge.marker = tail
        let subject = Subject()
        var reveals = 0
        var layoutReads = 0
        var tailMeasured = true
        var tailReveals = 0
        var validIDs: Set<UInt64> = [10]
        func makeController() -> TranscriptScrollController {
            let controller = TranscriptScrollController(model: subject, atBottom: { edge.isVisible(in: scroll) })
            controller.captureAnchor = { history.captureAnchor() }
            controller.anchorY = { history.clipY(for: $0.id) }
            controller.anchorExists = { validIDs.contains($0) }
            controller.revealAnchor = { _ in
                reveals += 1
                document.addSubview(row)
                history.register(row, id: 10)
            }
            controller.endY = { layoutReads += 1; return tailMeasured ? edge.endY(in: scroll).map { $0 + 12 } : nil }
            controller.revealEnd = { tailReveals += 1 }
            history.controller = controller
            tail.onGeometryChange = { [weak controller] in controller?.geometryChanged() }
            controller.watch(scroll)
            return controller
        }
        document.setBoundsOrigin(NSPoint(x: 0, y: 37))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 1560))
        check("tail visibility uses the clip coordinate space", edge.isVisible(in: scroll))
        check("tail measurement accounts for document bounds origin", abs((edge.endY(in: scroll) ?? 0) - 1951) < 1)
        check("reading offset accounts for document bounds origin", abs((history.viewportOffset(for: 10) ?? 0) - (463 - 1560)) < 1)
        document.setBoundsOrigin(.zero)
        scroll.contentView.scroll(to: .zero)
        var controller = makeController()
        defer { controller.stop() }
        check("opening follows the measured tail", ProbeSupport.waitFor(timeout: 0.5) {
            abs(scroll.contentView.bounds.minY - 1600) < 1
        })
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 1599))
        ProbeSupport.settle(0.05)
        check("following tolerates a one-point native layout difference without moving the viewport",
              abs(scroll.contentView.bounds.minY - 1599) < 0.1 && !subject.awayFromBottom)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 1596))
        check("following corrects a displacement beyond the visible-tail tolerance", ProbeSupport.waitFor(timeout: 0.5) {
            abs(scroll.contentView.bounds.minY - 1600) < 1
        })
        let hiddenRow = TranscriptLayoutMarker(frame: NSRect(x: 0, y: 0, width: 1, height: 0))
        history.register(hiddenRow, id: 10)
        check("a hidden row cannot replace a visible message marker", history.clipY(for: 10) == 500)
        controller.preserveReadingPosition()
        document.setFrameSize(NSSize(width: 600, height: 2200))
        tail.setFrameOrigin(NSPoint(x: 0, y: 2187))
        ProbeSupport.settle(0.05)
        check("explicit reading intent keeps an expansion in place", subject.awayFromBottom
              && abs(scroll.contentView.bounds.minY - 1600) < 1)
        subject.jumpToBottom()
        controller.contentChanged()
        check("return to latest overrides expansion reading intent", ProbeSupport.waitFor(timeout: 0.5) {
            abs(scroll.contentView.bounds.minY - 1800) < 1
        })
        document.setFrameSize(NSSize(width: 600, height: 2000))
        tail.setFrameOrigin(NSPoint(x: 0, y: 1987))
        _ = ProbeSupport.waitFor(timeout: 0.5) { abs(scroll.contentView.bounds.minY - 1600) < 1 }
        TranscriptScrollProbe.userScroll(scroll, to: 800)
        check("manual reading records message identity and viewport offset",
              subject.viewportAnchor == TranscriptViewportAnchor(id: 10, offset: -300))
        document.setFrameSize(NSSize(width: 600, height: 2500))
        row.setFrameOrigin(NSPoint(x: 0, y: 1000))
        tail.setFrameOrigin(NSPoint(x: 0, y: 2487))
        check("content growth above the reader preserves the same message", ProbeSupport.waitFor(timeout: 0.5) {
            abs(scroll.contentView.bounds.minY - 1300) < 1
        })
        // A late image/layout completion happens after any old frame-retry budget.
        ProbeSupport.settle(0.15)
        document.setFrameSize(NSSize(width: 600, height: 2800))
        row.setFrameOrigin(NSPoint(x: 0, y: 1300))
        tail.setFrameOrigin(NSPoint(x: 0, y: 2787))
        check("late layout remains anchored without a retry deadline", ProbeSupport.waitFor(timeout: 0.5) {
            abs(scroll.contentView.bounds.minY - 1600) < 1
        })
        controller.stop()
        row.removeFromSuperview()
        scroll.contentView.scroll(to: .zero)
        controller = makeController()
        check("remount realizes the saved message before restoring", ProbeSupport.waitFor(timeout: 0.5) {
            reveals == 1 && abs(scroll.contentView.bounds.minY - 1600) < 1
        })
        subject.jumpToBottom()
        controller.contentChanged()
        TranscriptScrollProbe.userScroll(scroll, to: 700)
        ProbeSupport.settle(0.05)
        check("new manual navigation cancels an unexecuted jump", subject.awayFromBottom
              && abs(scroll.contentView.bounds.minY - 700) < 1)
        validIDs = []
        row.removeFromSuperview()
        controller.contentChanged()
        ProbeSupport.settle(0.05)
        check("a removed anchor falls back without resuming follow", subject.viewportAnchor == nil && subject.awayFromBottom)
        subject.jumpToBottom()
        controller.contentChanged()
        check("explicit jump resumes following", ProbeSupport.waitFor(timeout: 0.5) { edge.isVisible(in: scroll) })
        for i in 1...8 {
            let height = CGFloat(2800 + i * 100)
            document.setFrameSize(NSSize(width: 600, height: height))
            tail.setFrameOrigin(NSPoint(x: 0, y: height - 13))
            check("following responds to layout update \(i)", ProbeSupport.waitFor(timeout: 0.5) {
                abs(scroll.contentView.bounds.minY - (height - 400)) < 1
            })
        }
        let measuredY = scroll.contentView.bounds.minY
        let oldReveals = tailReveals
        tailMeasured = false
        document.setFrameSize(NSSize(width: 600, height: 4600))
        controller.contentChanged()
        ProbeSupport.settle(0.05)
        check("an unmeasured lazy tail does not scroll to the document estimate", abs(scroll.contentView.bounds.minY - measuredY) < 1)
        check("a missing lazy tail requests realization", tailReveals == oldReveals + 1)
        let missingReveals = tailReveals
        for _ in 0..<5 { controller.geometryChanged(); ProbeSupport.settle(0.01) }
        check("an unmeasured tail does not create a realization loop", tailReveals == missingReveals)
        tailMeasured = true
        document.setFrameSize(NSSize(width: 600, height: 3800))
        tail.setFrameOrigin(NSPoint(x: 0, y: 3787))
        check("a late measured tail resumes following", ProbeSupport.waitFor(timeout: 0.5) {
            abs(scroll.contentView.bounds.maxY - 3800) < 1
        })
        document.setFrameSize(NSSize(width: 600, height: 3600))
        tail.setFrameOrigin(NSPoint(x: 0, y: 3587))
        scroll.setFrameSize(NSSize(width: 600, height: 300))
        check("viewport resize retains the latest reply", ProbeSupport.waitFor(timeout: 0.5) {
            abs(scroll.contentView.bounds.maxY - 3600) < 1
        })
        ProbeSupport.settle(0.05)
        let settledReads = layoutReads
        ProbeSupport.settle(0.1)
        check("settled geometry produces no background positioning loop", layoutReads == settledReads)
        window.contentView = NSView(frame: window.contentView?.frame ?? .zero)
        let detachedReads = layoutReads
        document.setFrameSize(NSSize(width: 600, height: 3800))
        tail.setFrameOrigin(NSPoint(x: 0, y: 3787))
        ProbeSupport.settle(0.05)
        check("an off-window view cannot drive the shared reading state", layoutReads == detachedReads)
        window.contentView = scroll
        controller.contentChanged()
        check("reattaching resumes the saved intent", ProbeSupport.waitFor(timeout: 0.5) {
            abs(scroll.contentView.bounds.maxY - 3800) < 1
        })
        // A retained lazy marker may survive outside the new document extent
        // after image sizing. Realize its target before any native jump.
        TranscriptScrollProbe.userScroll(scroll, to: 800)
        ProbeSupport.settle(0.05)
        tail.setFrameOrigin(NSPoint(x: 0, y: 4787))
        check("a mounted tail outside the current document is unmeasured", edge.endY(in: scroll) == nil)
        check("an invalid mounted tail cannot report bottom visibility", !edge.isVisible(in: scroll))
        let revealBeforeRepair = tailReveals
        let originalReveal = controller.revealEnd
        var repairedBeforeNativeJump = false
        controller.revealEnd = {
            tailReveals += 1
            repairedBeforeNativeJump = abs(scroll.contentView.bounds.minY - 800) < 1
            tail.setFrameOrigin(NSPoint(x: 0, y: 3787))
        }
        subject.jumpToBottom()
        controller.contentChanged()
        check("invalid lazy coordinates are realized before moving the native viewport", ProbeSupport.waitFor(timeout: 0.5) {
            repairedBeforeNativeJump && tailReveals == revealBeforeRepair + 1
        })
        check("jump after image re-estimation reaches the repaired actual tail", ProbeSupport.waitFor(timeout: 0.5) {
            abs(scroll.contentView.bounds.maxY - 3800) < 1 && !subject.awayFromBottom
        })
        ProbeSupport.settle(0.05)
        check("repaired measured tail does not repeat lazy realization", tailReveals == revealBeforeRepair + 1)
        controller.revealEnd = originalReveal
        controller.stop()
        let stopped = scroll.contentView.bounds.minY
        document.setFrameSize(NSSize(width: 600, height: 4000))
        tail.setFrameOrigin(NSPoint(x: 0, y: 3987))
        ProbeSupport.settle(0.05)
        check("dismantling cancels future layout-driven movement", scroll.contentView.bounds.minY == stopped)

        // SwiftUI can mount the keeper before the lazy scroll target is ready.
        // Its first reveal is then a no-op; later layout must retry even when
        // the session's message revision has not changed.
        subject.jumpToBottom()
        scroll.contentView.scroll(to: .zero)
        tailMeasured = false
        var targetReady = false
        controller = makeController()
        controller.revealEnd = {
            tailReveals += 1
            if targetReady { tailMeasured = true }
        }
        let beforeOpening = tailReveals
        check("opening requests a lazy tail before its target is ready", ProbeSupport.waitFor(timeout: 0.5) {
            tailReveals == beforeOpening + 1
        })
        ProbeSupport.settle(0.05)
        check("an unavailable opening target does not spin", tailReveals == beforeOpening + 1)
        scroll.setFrameSize(NSSize(width: 600, height: 280))
        check("opening retries realization after the viewport is laid out", ProbeSupport.waitFor(timeout: 0.5) {
            tailReveals == beforeOpening + 2
        })
        ProbeSupport.settle(0.05)
        check("an unchanged opening viewport does not keep retrying", tailReveals == beforeOpening + 2)
        targetReady = true
        document.setFrameSize(NSSize(width: 600, height: 4400))
        tail.setFrameOrigin(NSPoint(x: 0, y: 4387))
        check("opening retries realization after delayed document layout without new messages", ProbeSupport.waitFor(timeout: 0.5) {
            abs(scroll.contentView.bounds.maxY - 4400) < 1
        })
        check("delayed opening reaches latest without recording a reading position", subject.scrollOffset == nil && !subject.awayFromBottom)
        let afterOpening = tailReveals
        for _ in 0..<5 { controller.geometryChanged(); ProbeSupport.settle(0.01) }
        check("a completed opening does not repeat lazy realization", tailReveals == afterOpening)
        return ok
    }
    @MainActor
    private final class MeteredClip: NSClipView {
        var reads = 0
        override var documentRect: NSRect { reads += 1; return super.documentRect }
    }

    /// Diagnostic workload, not a frame-rate assertion: count geometry queries
    /// made by real native bounds notifications while a gesture owns the view.
    @MainActor
    static func eventCost() -> Bool {
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let clip = MeteredClip(frame: scroll.bounds)
        scroll.contentView = clip
        scroll.documentView = Document(frame: NSRect(x: 0, y: 0, width: 600, height: 10000))
        window.contentView = scroll
        window.orderFront(nil)
        guard NSScreen.screens.allSatisfy({ !window.frame.intersects($0.frame) }) else { return false }
        let controller = TranscriptScrollController(model: Subject(), atBottom: { false })
        controller.watch(scroll)
        defer { controller.stop() }
        TranscriptScrollInput.shared.deliver(.gestureBegan, to: scroll)
        @MainActor final class Counter { var value = 0 }
        let counter = Counter()
        let token = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
            object: clip, queue: .main) { _ in MainActor.assumeIsolated { counter.value += 1 } }
        defer { NotificationCenter.default.removeObserver(token) }
        func cpu() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1000
        }
        for trial in 0..<5 {
            clip.reads = 0
            counter.value = 0
            let startCPU = cpu()
            let start = ProcessInfo.processInfo.systemUptime
            for index in 0..<2000 { clip.scroll(to: NSPoint(x: 0, y: 100 + (index % 120) * 20)) }
            let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
            print(String(format: "METRIC native-bounds trial=%d notifications=%d documentReads=%d processCPU=%.2fms elapsed=%.2fms (off-screen, not FPS)",
                         trial, counter.value, clip.reads, cpu() - startCPU, elapsed))
            guard counter.value == 2000, controller.interactionState == .scrolling else { return false }
        }
        return true
    }

    @MainActor
    static func interactive() {
        let fixture = InteractiveFixture()
        let window = NSWindow(contentRect: NSRect(x: 150, y: 150, width: 980, height: 720),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "聊天滚动验收 · 独立测试"
        let delegate = FixtureWindowDelegate()
        window.delegate = delegate
        window.contentView = NSHostingView(rootView: VStack(spacing: 0) {
            HStack {
                Button("追加长回复") { fixture.appendReply() }
                Button("开始流式回复") { fixture.startStream() }
                Button("切换窗口宽度") {
                    window.setContentSize(NSSize(width: window.frame.width > 800 ? 720 : 980, height: 720))
                }
                Spacer()
                Text("独立测试会话，不连接真实 Agent").font(.caption)
            }.padding(10)
            AgentStreamView(model: fixture.model)
        }.preferredColorScheme(.dark))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        print("READY isolated transcript window")
        NSApp.run()
        fixture.timer?.invalidate()
        fixture.model.detach()
        withExtendedLifetime(delegate) {}
    }

    private final class FixtureWindowDelegate: NSObject, NSWindowDelegate {
        func windowWillClose(_ notification: Notification) { NSApp.stop(nil) }
    }

    @MainActor
    private final class InteractiveFixture {
        let model = AgentStreamModel(probeSessionID: "interactive-scroll")
        var seq = 0
        var timer: Timer?
        private var chunks = 0

        init() {
            feed(["type": "session_started", "agent": "codex", "cwd": "/tmp", "capabilities": ["prompt"]])
            for i in 0..<32 {
                feed(["type": "user_message", "text": "第 \(i + 1) 轮：核对符号文件与下载行为。"])
                let body = String(repeating: "这一段包含 **Android**、Windows 和 iOS 的说明。\n\n- 检查文件名\n- 保留文件内容\n- 运行验证\n\n", count: i % 5 + 1)
                feed(["type": "assistant_message", "item": "reply-\(i)", "text": body])
            }
            appendReply()
        }

        func feed(_ event: [String: Any]) {
            seq += 1
            var event = event
            event["seq"] = seq
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        }

        func appendReply() {
            feed(["type": "assistant_message", "item": "end-\(seq)", "text": "末尾验收标记 · 所有内容完整可见\n\n" + String(repeating: "这是一条新回复。它用于检查底部跟随、阅读位置和窗口宽度变化。\n\n", count: 8) + "最终一行 · END"])
        }

        func startStream() {
            guard timer == nil else { return }
            chunks = 0
            feed(["type": "turn_started"])
            timer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.chunks += 1
                    self.feed(["type": "assistant_delta", "item": "stream", "text": "流式片段 \(self.chunks)：布局变化时保留阅读位置。\n\n"])
                    if self.chunks == 100 {
                        self.feed(["type": "turn_completed"])
                        self.appendReply()
                        self.timer?.invalidate()
                        self.timer = nil
                    }
                }
            }
        }
    }

}
