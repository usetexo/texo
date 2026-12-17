import AppKit
import TexoCore
import SwiftUI

/// Real ViewModel, request callbacks, renderer and native controller; no real socket or input device.
enum TranscriptHistoryLoadProbe {
    private final class Wire: AgentPanelConnection, @unchecked Sendable {
        let output: SessionConnection.OnOutput
        let error: @Sendable (String) -> Void
        let close: @Sendable () -> Void
        init(output: @escaping SessionConnection.OnOutput, error: @escaping @Sendable (String) -> Void,
             close: @escaping @Sendable () -> Void) {
            self.output = output; self.error = error; self.close = close
        }
        func send(_ object: [String: Any]) throws {}
        func detach() {}
        func deliverFragments(_ page: [String: Any]) {
            let body = String(decoding: try! JSONSerialization.data(withJSONObject: page), as: UTF8.self)
            let mid = body.index(body.startIndex, offsetBy: body.count / 2)
            deliver(["type": "panel_sync_begin"])
            deliver(["type": "panel_sync_part", "data": String(body[..<mid])])
            deliver(["type": "panel_sync_part", "data": String(body[mid...])])
            deliver(["type": "panel_sync_end"])
        }
        func deliver(_ page: [String: Any]) {
            var data = try! JSONSerialization.data(withJSONObject: page)
            data.append(0x0A)
            output(data, .output)
        }
    }
    private final class Transport: AgentPanelTransport {
        private let lock = NSLock()
        private var wires: [Wire] = []
        var history: [Wire] { lock.withLock { wires } }
        func connect(target: AttachTarget, agentSync: AgentSyncRequest?, onOutput: @escaping SessionConnection.OnOutput,
                     onExit: @escaping SessionConnection.OnExit, onClose: @escaping @Sendable () -> Void,
                     onError: @escaping @Sendable (String) -> Void) throws -> any AgentPanelConnection {
            let wire = Wire(output: onOutput, error: onError, close: onClose)
            if agentSync?.before != nil { lock.withLock { wires.append(wire) } }
            return wire
        }
    }
    private struct Cache: AgentPanelCaching {
        func load<Value: Decodable & Sendable>(identity: String, as: Value.Type) async -> Value? { nil }
        func save<Value: Encodable & Sendable>(_ value: Value, identity: String) {}
    }

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok }
        let transport = Transport()
        let model = AgentStreamModel(sessionID: "history-fsm", hostIdentity: "probe-history-fsm",
            target: .viaBroker(socket: "/unused-history-fsm.sock", session: "history-fsm"),
            transport: transport, panelCache: Cache())
        let layout = AgentTranscriptLayout()
        let x = (NSScreen.screens.map { $0.frame.minX }.min() ?? 0) - 1200
        let y = (NSScreen.screens.map { $0.frame.minY }.min() ?? 0) - 1200
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: x, y: y, width: 860, height: 620),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil); model.detach() }
        func page(_ range: Range<Int>, before: Int?, sequence: Int = 1000, epoch: String = "history-fsm", type: String = "panel_history") -> [String: Any] {
            ["type": type, "version": 1, "epoch": epoch, "sequence": sequence,
             "before": before.map { $0 as Any } ?? NSNull(), "state": [],
             "events": range.map { i -> [String: Any] in
                ["type": i % 2 == 0 ? "user_message" : "assistant_message", "seq": i,
                 "item": "m\(i)", "text": String(repeating: "第 \(i) 条历史消息，保持当前阅读位置。", count: i % 4 + 1)]
             }]
        }
        func feed(_ object: [String: Any]) {
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self))
        }
        feed(page(100..<160, before: 100, type: "panel_snapshot"))
        let host = NSHostingView(rootView: AgentStreamView(model: model, layout: layout))
        window.contentView = host
        check("history load fixture stays outside every screen", NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) })
        window.orderFront(nil)
        check("history load binds the production native controller", ProbeSupport.waitFor(timeout: 2) {
            guard layout.history.controller != nil, let scroll = findScroll(in: host), scroll.window != nil else { return false }
            if let native = (scroll as? TranscriptTableScrollView)?.transcript, let last = model.snapshots.last {
                return !native.hasPendingLayout && native.isMeasured(last.id)
            }
            return true
        })
        guard let scroll = findScroll(in: host), let controller = layout.history.controller else { return false }
        // Approach from above, so the explicit button test cannot accidentally
        // start an automatic request. Keep room for the later 70-point move.
        TranscriptScrollProbe.nativeScroll(scroll, to: 0)
        TranscriptScrollProbe.userScroll(scroll, to: 360)
        check("initial history reading reaches idle", ProbeSupport.waitFor(timeout: 2) {
            controller.interactionState == .idle && scroll.contentView.bounds.maxY + 70 < scroll.contentView.documentRect.maxY
                && model.awayFromBottom && transport.history.isEmpty
        })
        model.loadEarlier()
        check("click starts exactly one request in the shared state machine", transport.history.count == 1 && model.scrollSession.machine.historyState == .requesting && model.historyLoading)
        model.loadEarlier()
        check("duplicate click cannot open another request", transport.history.count == 1)
        guard let first = transport.history.first else { return false }
        first.error("isolated history failure")
        check("request failure exposes retry without changing the cursor", ProbeSupport.waitFor(timeout: 1) {
            model.scrollSession.machine.historyState == .failed && !model.historyLoading && model.historyError != nil && model.historyBefore == 100
        })
        model.loadEarlier()
        check("retry starts a new request and clears the error", transport.history.count == 2 && model.historyError == nil && model.historyLoading)
        guard transport.history.count == 2 else { return false }
        first.deliver(page(80..<100, before: 80))
        ProbeSupport.settle(0.04)
        check("late output from the failed request cannot complete the retry", model.messages.count == 60 && model.scrollSession.machine.historyState == .requesting)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        transport.history[1].deliver(page(80..<100, before: 80))
        check("complete requested page waits for the same motion state machine", ProbeSupport.waitFor(timeout: 1) { model.scrollSession.machine.historyState == .waitingForIdle })
        check("waiting history keeps the native document and loading state intact", model.messages.count == 60 && model.historyLoading && controller.interactionState == .scrolling)
        transport.history[1].error("late transport error")
        transport.history[1].close()
        ProbeSupport.settle(0.04)
        check("close and late error do not discard a complete waiting page", model.historyError == nil && model.scrollSession.machine.historyState == .waitingForIdle)
        guard let anchor = controller.captureAnchor() else { check("reading anchor exists before prepend", false); return false }
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        check("history prepend and anchor restoration complete through events", ProbeSupport.waitFor(timeout: 2) {
            model.messages.count == 80 && model.scrollSession.machine.historyState == .ready
        })
        print("TRACE first expected=\(anchor) actual=\(String(describing: controller.anchorY(anchor).map { $0 - scroll.contentView.bounds.minY })) saved=\(String(describing: model.viewportAnchor)) bounds=\(scroll.contentView.bounds) state=\(model.scrollSession.machine.historyState)")
        check("requested history preserves the actual viewport anchor", controller.anchorY(anchor).map { abs($0 - scroll.contentView.bounds.minY - anchor.offset) < 2 } == true)
        check("history restoration keeps reading intent while the latest rows are offscreen",
              model.awayFromBottom && model.viewportAnchor?.id == anchor.id)
        check("restoration completion re-enables the next page", !model.historyLoading && !layout.history.isRestoring && model.historyBefore == 80)

        model.loadEarlier()
        guard transport.history.count == 3 else { check("second page request exists", false); return false }
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        transport.history[2].deliver(page(60..<80, before: nil, sequence: 1002))
        check("future page explicitly waits for the live sequence", ProbeSupport.waitFor(timeout: 1) { model.scrollSession.machine.historyState == .waitingForSequence })
        feed(["type": "panel_delta", "version": 1, "epoch": "history-fsm", "sequence": 1002,
              "events": [["type": "assistant_message", "seq": 1002, "item": "new", "text": "新的实时消息"]]])
        check("caught-up sequence still waits for active native scrolling", model.scrollSession.machine.historyState == .waitingForIdle && model.messages.count == 81)
        TranscriptScrollProbe.userScroll(scroll, to: scroll.contentView.bounds.minY + 70)
        guard let latestAnchor = controller.captureAnchor() else { return false }
        var streamed = 0
        let feeder = Box(feed)
        let stream = Timer.scheduledTimer(withTimeInterval: 0.008, repeats: true) { timer in
            let finished = MainActor.assumeIsolated {
                streamed += 1
                feeder.value(["type": "panel_delta", "version": 1, "epoch": "history-fsm", "sequence": 1002 + streamed,
                      "events": [["type": "assistant_delta", "seq": 1002 + streamed, "item": "new", "text": "持续输出新的内容。"]]])
                return streamed >= 80
            }
            if finished { timer.invalidate() }
        }
        defer { stream.invalidate() }
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        check("last page reaches exhausted only after its restoration", ProbeSupport.waitFor(timeout: 2) {
            model.messages.count == 101 && model.scrollSession.machine.historyState == .exhausted
        })
        print("TRACE second expected=\(latestAnchor) actual=\(String(describing: controller.anchorY(latestAnchor).map { $0 - scroll.contentView.bounds.minY })) saved=\(String(describing: model.viewportAnchor)) bounds=\(scroll.contentView.bounds) state=\(model.scrollSession.machine.historyState)")
        if model.scrollSession.machine.historyState != .exhausted {
            print("TRACE unsettled machine=\(model.scrollSession.machine) document=\(scroll.contentView.documentRect) frame=\(String(describing: scroll.documentView?.frame))")
        }
        check("loading preserves the user's newer navigation anchor", controller.anchorY(latestAnchor).map { abs($0 - scroll.contentView.bounds.minY - latestAnchor.offset) < 2 } == true)
        check("history restoration completes while live output is still arriving", streamed > 0 && streamed < 80)
        stream.invalidate()
        model.loadEarlier()
        check("exhausted history cannot start another request", transport.history.count == 3 && !model.historyLoading && model.historyBefore == nil)

        feed(page(200..<230, before: 200, sequence: 2000, epoch: "new-epoch", type: "panel_snapshot"))
        model.loadEarlier()
        guard transport.history.count == 4 else { return false }
        let abandoned = transport.history[3]
        feed(page(300..<330, before: 300, sequence: 3000, epoch: "newer-epoch", type: "panel_snapshot"))
        abandoned.deliver(page(180..<200, before: 180, sequence: 2000, epoch: "new-epoch"))
        abandoned.error("stale epoch error")
        ProbeSupport.settle(0.04)
        check("replacement snapshot rejects old page and error callbacks", model.messages.first?.id == 300 && model.messages.count == 30 && model.historyBefore == 300 && model.historyError == nil && model.scrollSession.machine.historyState == .ready)
        model.loadEarlier()
        guard transport.history.count == 5 else { return false }
        transport.history[4].deliver(page(280..<300, before: 280, sequence: 3000, epoch: "expired-epoch"))
        check("current request with an expired epoch fails immediately and keeps its cursor", ProbeSupport.waitFor(timeout: 1) {
            model.scrollSession.machine.historyState == .failed && model.historyError == "Session history updated; reload"
                && model.historyBefore == 300 && model.messages.count == 30 && !model.historyLoading
        })

        feed(page(400..<430, before: 400, sequence: 4000, epoch: "next-page", type: "panel_snapshot"))
        check("top-of-list pagination fixture reaches idle", ProbeSupport.waitFor(timeout: 2) {
            controller.interactionState == .idle && controller.anchorExists(400)
        })
        TranscriptScrollProbe.nativeScroll(scroll, to: 0)
        controller.preserveReadingPosition()
        let measuredAnchor = controller.anchorY
        defer { controller.anchorY = measuredAnchor }
        // A delayed/unavailable row measurement must not leave the next-page
        // button disabled after the complete page has already been installed.
        controller.anchorY = { _ in nil }
        model.loadEarlier()
        guard transport.history.count == 6 else { check("delayed-alignment request starts", false); return false }
        transport.history[5].deliver(page(380..<400, before: 380, sequence: 4000, epoch: "next-page"))
        check("installed page can await geometry without blocking the next-page button", ProbeSupport.waitFor(timeout: 2) {
            model.messages.count == 50 && model.scrollSession.machine.historyState == .restoring
                && !model.historyRequestLoading && model.transcriptEntries.contains {
                    if case .history(loading: false, error: nil) = $0.content { return true }; return false
                }
        })
        let previousRequest = model.scrollSession.machine.historyRequestID
        model.loadEarlier()
        check("second click requests the next page while prior alignment is pending",
              transport.history.count == 7 && model.historyRequestLoading && model.historyBefore == 380)
        guard transport.history.count == 7 else { return false }
        if let previousRequest { model.scrollSession.send(.historyRestored(previousRequest)) }
        controller.anchorY = measuredAnchor
        transport.history[6].deliver(page(360..<380, before: 360, sequence: 4000, epoch: "next-page"))
        check("consecutive page installs once and restores from the current viewport", ProbeSupport.waitFor(timeout: 2) {
            model.messages.count == 70 && model.historyBefore == 360 && !model.historyLoading
                && Set(model.messages.map(\.id)).count == 70
        })
        feed(page(500..<530, before: 500, sequence: 5000, epoch: "button", type: "panel_snapshot"))
        TranscriptScrollProbe.nativeScroll(scroll, to: 0)
        controller.preserveReadingPosition()
        check("history button is exposed and enabled before a real control action", ProbeSupport.waitFor(timeout: 2) {
            historyControl(in: host)?.isEnabled == true
        })
        guard let button = historyControl(in: host) else { return false }
        button.performClick(nil)
        check("history control press reaches the transport", ProbeSupport.waitFor(timeout: 2) { transport.history.count == 8 })
        guard transport.history.count == 8 else { return false }
        check("pending history control is disabled and labelled loading", ProbeSupport.waitFor(timeout: 2) {
            guard let control = historyControl(in: host) else { return false }
            return !control.isEnabled && control.title == "Loading…"
        })
        historyControl(in: host)?.performClick(nil)
        ProbeSupport.settle(0.04)
        check("pending history control cannot issue a duplicate request", transport.history.count == 8)
        transport.history[7].deliver(page(480..<500, before: 480, sequence: 5000, epoch: "button"))
        check("control-requested first page finishes", ProbeSupport.waitFor(timeout: 2) {
            model.messages.count == 50 && !model.historyRequestLoading
        })
        TranscriptScrollProbe.nativeScroll(scroll, to: 0)
        controller.preserveReadingPosition()
        check("completed history control becomes enabled with its next-page title", ProbeSupport.waitFor(timeout: 2) {
            guard let control = historyControl(in: host) else { return false }
            return control.isEnabled && control.title == "Load Earlier Messages"
        })
        guard let next = historyControl(in: host), next.isEnabled else { return false }
        next.performClick(nil)
        check("second control press reaches the next cursor", ProbeSupport.waitFor(timeout: 2) { transport.history.count == 9 })
        guard transport.history.count == 9 else { return false }
        transport.history[8].deliver(page(460..<480, before: nil, sequence: 5000, epoch: "button"))
        check("second control-requested page installs and removes exhausted control", ProbeSupport.waitFor(timeout: 2) {
            model.messages.count == 70 && model.historyBefore == nil && historyControl(in: host) == nil
        })
        let requests = transport.history.count
        feed(page(600..<660, before: 600, sequence: 6000, epoch: "automatic", type: "panel_snapshot"))
        check("snapshot and initial layout do not automatically drain history", ProbeSupport.waitFor(timeout: 2) {
            !model.historyLoading && controller.interactionState == .idle && controller.anchorExists(600)
        } && transport.history.count == requests)
        TranscriptScrollProbe.nativeScroll(scroll, to: 80)
        check("programmatic top positioning does not request history", transport.history.count == requests)
        TranscriptScrollProbe.userScroll(scroll, to: 140)
        check("downward input near the top does not request history", transport.history.count == requests)
        let lead = scroll.contentView.bounds.height * 1.5
        TranscriptScrollProbe.userScroll(scroll, to: lead + 60)
        let start = scroll.contentView.bounds.minY - scroll.contentView.documentRect.minY
        check("downward travel through the prefetch range stays silent", start > lead && transport.history.count == requests)
        TranscriptScrollInput.shared.deliver(.gestureBegan, to: scroll)
        TranscriptScrollProbe.userScroll(scroll, to: lead)
        let remaining = scroll.contentView.bounds.minY - scroll.contentView.documentRect.minY
        print("TRACE history start=\(start) distance=\(remaining) viewport=\(scroll.contentView.bounds.height) requests=\(transport.history.count - requests)")
        check("upward navigation requests history with more than a viewport left",
              remaining > scroll.contentView.bounds.height && transport.history.count == requests + 1)
        TranscriptScrollProbe.userScroll(scroll, to: 90)
        check("upward input near the top automatically requests one page", transport.history.count == requests + 1 && model.historyLoading)
        guard transport.history.count == requests + 1 else { return false }
        transport.history[requests].deliverFragments(page(580..<600, before: 580, sequence: 6000, epoch: "automatic"))
        check("prefetched fragments wait for the gesture without moving the document", ProbeSupport.waitFor(timeout: 2) {
            model.scrollSession.machine.historyState == .waitingForIdle && model.messages.count == 60
        })
        TranscriptScrollProbe.userScroll(scroll, to: 60)
        check("continued upward input cannot duplicate the pending page", transport.history.count == requests + 1)
        guard let automaticAnchor = controller.captureAnchor() else { return false }
        TranscriptScrollInput.shared.deliver(.gestureEnded, to: scroll)
        check("automatic page captures the reading anchor after native motion settles", ProbeSupport.waitFor(timeout: 2) {
            controller.interactionState == .idle
        })
        check("automatic history uses the existing prepend and restoration lifecycle", ProbeSupport.waitFor(timeout: 2) {
            model.messages.count == 80 && !model.historyLoading
        })
        print("TRACE automatic expected=\(automaticAnchor) actual=\(String(describing: controller.anchorY(automaticAnchor).map { $0 - scroll.contentView.bounds.minY })) saved=\(String(describing: model.viewportAnchor)) bounds=\(scroll.contentView.bounds) state=\(model.scrollSession.machine.historyState)")
        check("automatic prepend preserves the actual reading anchor", controller.anchorY(automaticAnchor).map {
            abs($0 - scroll.contentView.bounds.minY - automaticAnchor.offset) < 2
        } == true)
        ProbeSupport.settle(0.08)
        check("restoration and layout alone do not trigger another page", transport.history.count == requests + 1)
        TranscriptScrollProbe.userScroll(scroll, to: 0)
        check("reading further upward requests the next history page", transport.history.count == requests + 2)
        guard transport.history.count == requests + 2 else { return false }
        transport.history[requests + 1].error("automatic history failure")
        check("automatic failure exposes the manual retry control", ProbeSupport.waitFor(timeout: 2) {
            model.historyError != nil && historyControl(in: host)?.title == "Failed to load; click to retry"
        })
        TranscriptScrollProbe.userScroll(scroll, to: 80)
        TranscriptScrollProbe.userScroll(scroll, to: 0)
        check("scrolling after failure does not create a retry loop", transport.history.count == requests + 2)
        historyControl(in: host)?.performClick(nil)
        check("manual retry remains available after automatic failure", ProbeSupport.waitFor(timeout: 2) {
            transport.history.count == requests + 3
        })
        guard transport.history.count == requests + 3 else { return false }
        transport.history[requests + 2].deliver(page(560..<580, before: nil, sequence: 6000, epoch: "automatic"))
        check("automatic pagination can reach exhausted without duplicate messages", ProbeSupport.waitFor(timeout: 2) {
            model.messages.count == 100 && !model.historyLoading && model.historyBefore == nil
                && Set(model.messages.map(\.id)).count == 100
        })
        TranscriptScrollProbe.userScroll(scroll, to: 0)
        check("upward input at exhausted history makes no further request", transport.history.count == requests + 3)
        return ok
    }

    @MainActor
    private static func historyControl(in view: NSView) -> NSButton? {
        guard !view.isHidden else { return nil }
        if let button = view as? NSButton, button.identifier?.rawValue == "agent-load-earlier" { return button }
        return view.subviews.lazy.compactMap { historyControl(in: $0) }.first
    }

    @MainActor
    static func findScroll(in view: NSView) -> NSScrollView? {
        if let scroll = view as? TranscriptTableScrollView { return scroll }
        if let scroll = view as? TranscriptNativeScrollView, (scroll.documentView as? NSTextView)?.isEditable == false { return scroll }
        return view.subviews.lazy.compactMap { findScroll(in: $0) }.first
    }
}
