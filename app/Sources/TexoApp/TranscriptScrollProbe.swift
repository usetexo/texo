import TexoCore
import AppKit
import CEFBridge

enum TranscriptScrollProbe {
    @MainActor
    private final class Subject: TranscriptScrollSubject {
        let scrollSession = TranscriptScrollSession()
        var scrollOffset: CGFloat?
        var viewportAnchor: TranscriptViewportAnchor?
        var awayFromBottom = false
        var jumpTicket = 0
        var seen = 0
        var interactions: [Bool] = []
        var onInteraction: ((Bool) -> Void)?
        func markSeen() { seen += 1 }
        func setScrollInteraction(active: Bool) { interactions.append(active); onInteraction?(active) }
    }

    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    /// Programmatic scrolling normally clamps; expose actual elastic offsets to the tracker.
    private final class ElasticClip: NSClipView {
        override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect { proposedBounds }
    }

    /// didLiveScroll is sufficient for an ordinary mouse wheel (no gesture).
    @MainActor
    static func userScroll(_ scroll: NSScrollView, to y: CGFloat) {
        TranscriptScrollInput.shared.deliver(.wheel, to: scroll)
        nativeScroll(scroll, to: y)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
    }

    @MainActor
    static func nativeScroll(_ scroll: NSScrollView, to y: CGFloat) {
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ passes: Bool) {
            print("\(passes ? "PASS" : "FAIL") \(name)")
            ok = passes && ok
        }
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 600, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let document = Document(frame: NSRect(x: 0, y: 0, width: 600, height: 1500))
        scroll.documentView = document
        scroll.verticalScrollElasticity = .none
        window.contentView = scroll
        window.orderFront(nil)

        let subject = Subject()
        let keeper = TranscriptScrollKeeper.Keeper(model: subject)
        keeper.adopt(from: document)
        ProbeSupport.settle(0.15)
        defer { keeper.stop() }

        // A layout/program scroll can move upward even during auto-follow.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 500))
        scroll.reflectScrolledClipView(scroll.contentView)
        check("programmatic upward movement keeps following", subject.scrollOffset == nil)

        userScroll(scroll, to: 1080)
        check("twenty points of unread content is away from bottom", subject.awayFromBottom)
        check("user wheel interrupts an active program scroll", subject.scrollOffset == 1080)

        let seen = subject.seen
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 1100))
        scroll.reflectScrolledClipView(scroll.contentView)
        check("programmatic movement cannot resume a parked reader", subject.awayFromBottom && subject.seen == seen)

        // No origin change: still evaluate the user's final bottom position.
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        check("scroll end recognizes bottom without another bounds change", !subject.awayFromBottom)

        userScroll(scroll, to: 700)
        check("scrolling up parks the reader", subject.scrollOffset == 700)
        userScroll(scroll, to: 1100)
        check("scrolling down resumes following and clears unseen", !subject.awayFromBottom && subject.seen > seen)

        subject.jumpToBottom()
        keeper.noteJump(subject.jumpTicket)
        userScroll(scroll, to: 700)
        ProbeSupport.settle(0.3)
        check("user scroll cancels delayed jump-to-bottom correction", subject.scrollOffset == 700 && scroll.contentView.bounds.minY == 700)

        keeper.stop()
        let edge = TranscriptBottomEdge()
        let marker = NSView(frame: NSRect(x: 0, y: 1487, width: 1, height: 1))
        document.addSubview(marker)
        edge.marker = marker
        let markedSubject = Subject()
        let markedKeeper = TranscriptScrollKeeper.Keeper(model: markedSubject, bottomEdge: edge)
        markedKeeper.adopt(from: document)
        ProbeSupport.settle(0.15)
        defer { markedKeeper.stop() }

        userScroll(scroll, to: 1070)
        check("last row below viewport is away despite old 24-point tolerance", markedSubject.awayFromBottom)
        userScroll(scroll, to: 1088)
        check("visible last row counts as bottom despite padding", !markedSubject.awayFromBottom)

        // Document estimate and actual last-row position can disagree.
        marker.setFrameOrigin(NSPoint(x: 0, y: 1550))
        userScroll(scroll, to: 1100)
        check("estimated document bottom cannot hide an unread last row", markedSubject.awayFromBottom)
        marker.setFrameOrigin(NSPoint(x: 0, y: 1487))
        check("last-row layout is rechecked without another clip movement", ProbeSupport.waitFor(timeout: 0.5) {
            !markedSubject.awayFromBottom
        })

        // Explicit jump invalidates the queued user-scroll recheck.
        userScroll(scroll, to: 700)
        markedSubject.jumpToBottom()
        marker.setFrameOrigin(NSPoint(x: 0, y: 1550))
        ProbeSupport.settle(0.03)
        check("queued recheck cannot undo explicit jump", !markedSubject.awayFromBottom)
        userScroll(scroll, to: 1100)
        markedKeeper.stop()
        marker.setFrameOrigin(NSPoint(x: 0, y: 1487))
        ProbeSupport.settle(0.03)
        check("dismantled tracker cannot clear parked state", markedSubject.awayFromBottom)
        return ok
    }

    @MainActor
    static func settlingBottomCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ passes: Bool) {
            print("\(passes ? "PASS" : "FAIL") \(name)")
            ok = passes && ok
        }
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 600, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        scroll.contentView = ElasticClip(frame: scroll.bounds)
        let document = Document(frame: NSRect(x: 0, y: 0, width: 600, height: 1500))
        let marker = NSView(frame: NSRect(x: 0, y: 1487, width: 1, height: 1))
        document.addSubview(marker)
        scroll.documentView = document
        window.contentView = scroll
        window.orderFront(nil)
        let edge = TranscriptBottomEdge()
        edge.marker = marker
        let subject = Subject()
        let keeper = TranscriptScrollKeeper.Keeper(model: subject, bottomEdge: edge)
        keeper.adopt(from: document)
        ProbeSupport.settle(0.15)
        defer { keeper.stop() }

        func begin() {
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        }
        func end() {
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        }
        func grow(to height: CGFloat) {
            document.setFrameSize(NSSize(width: 600, height: height))
            marker.setFrameOrigin(NSPoint(x: 0, y: height - 13))
        }
        begin()
        userScroll(scroll, to: 1100)
        // Lazy rows become taller after the gesture reaches its estimated end.
        grow(to: 2000)
        userScroll(scroll, to: 1100)
        let seen = subject.seen
        check("newly exposed tail stays unread before correction", subject.awayFromBottom)
        end()
        let followed = ProbeSupport.waitFor(timeout: 0.5) {
            edge.isVisible(in: scroll) && !subject.awayFromBottom
        }
        check("gesture end follows a bottom moved by lazy layout", followed)
        check("corrected tail is marked seen", subject.seen > seen)

        begin()
        userScroll(scroll, to: 1600)
        grow(to: 2500)
        userScroll(scroll, to: 900)
        end()
        ProbeSupport.settle(0.1)
        check("reversing upward within the gesture keeps the reading position",
              subject.scrollOffset == 900 && scroll.contentView.bounds.minY == 900)

        begin()
        userScroll(scroll, to: 2100)
        grow(to: 3000)
        end()
        // A fresh upward gesture must cancel even an already queued correction.
        begin()
        userScroll(scroll, to: 700)
        end()
        ProbeSupport.settle(0.1)
        check("new upward gesture cancels queued bottom correction",
              subject.scrollOffset == 700 && scroll.contentView.bounds.minY == 700)

        begin()
        userScroll(scroll, to: 1400)
        end()
        ProbeSupport.settle(0.1)
        check("stopping before the bottom does not jump", subject.scrollOffset == 1400
              && scroll.contentView.bounds.minY == 1400)

        begin()
        userScroll(scroll, to: 2600)
        userScroll(scroll, to: 2640)
        end()
        check("bottom correction waits for elastic return", subject.interactions.last == true)
        grow(to: 3500)
        // The final spring frame may only change bounds, without didLiveScroll.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 2600))
        scroll.reflectScrolledClipView(scroll.contentView)
        let bounced = ProbeSupport.waitFor(timeout: 0.5) {
            edge.isVisible(in: scroll) && !subject.awayFromBottom
        }
        check("elastic return corrects the tail without another wheel event", bounced)
        return ok
    }

    /// Scripted native geometry/lifecycle interleavings, not physical input.
    @MainActor
    static func settlementCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ passes: Bool) {
            print("\(passes ? "PASS" : "FAIL") \(name)"); ok = passes && ok
        }
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        let outside = NSScreen.screens.allSatisfy { !window.frame.intersects($0.frame) }
        check("settlement window stays outside every screen", outside)
        guard outside else { return false }
        defer { window.orderOut(nil) }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        scroll.contentView = ElasticClip(frame: scroll.bounds)
        let document = Document(frame: NSRect(x: 0, y: 0, width: 600, height: 2000))
        let marker = NSView(frame: NSRect(x: 0, y: 1999, width: 1, height: 1))
        document.addSubview(marker)
        scroll.documentView = document
        window.contentView = scroll
        window.orderFront(nil)
        let edge = TranscriptBottomEdge(); edge.marker = marker
        let model = AgentStreamModel(probeSessionID: "native-scroll-settlement")
        defer { model.detach() }
        var seq = 0
        func feed(_ text: String, initial: Bool = false) {
            seq += 1
            let event: [String: Any] = ["type": initial ? "assistant_message" : "assistant_delta",
                                       "seq": seq, "item": "a", "text": text]
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        }
        feed("original", initial: true)
        let original = model.snapshots
        let revision = model.displayRevision
        let subject = Subject()
        subject.onInteraction = { model.setScrollInteraction(active: $0) }
        let controller = TranscriptScrollController(model: subject, atBottom: { edge.isVisible(in: scroll) })
        controller.endY = { edge.endY(in: scroll) }
        controller.watch(scroll)
        defer { controller.stop() }
        check("settlement starts at the actual tail", ProbeSupport.waitFor(timeout: 0.5) {
            abs(scroll.contentView.bounds.maxY - 2000) < 0.5
        })
        func begin() { NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll) }
        func end() { NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll) }
        begin(); userScroll(scroll, to: 1640); end()
        check("ending while stretched keeps the native interaction", subject.interactions == [true])
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 1600))
        scroll.reflectScrolledClipView(scroll.contentView)
        check("one in-range spring frame does not release the native interaction", subject.interactions == [true])
        let (events, continuation) = AsyncStream<Int>.makeStream()
        var sent = 0
        var received = 0
        var heldEveryUpdate = true
        let timer = Timer.scheduledTimer(withTimeInterval: 0.008, repeats: true) { timer in
            let finished = MainActor.assumeIsolated {
                continuation.yield(sent); sent += 1
                return sent == 6
            }
            if finished { timer.invalidate(); continuation.finish() }
        }
        let task = Task { @MainActor in
            for await index in events {
                userScroll(scroll, to: index.isMultiple(of: 2) ? 1600 : 1640)
                feed(" update\(index)")
                heldEveryUpdate = heldEveryUpdate && model.snapshots == original && model.displayRevision == revision
                received += 1
            }
        }
        let delivered = ProbeSupport.waitFor(timeout: 1) { received == 6 }
        timer.invalidate(); continuation.finish(); task.cancel()
        check("late native input and asynchronous output are both delivered", delivered && sent == 6)
        check("settling keeps the displayed transcript fixed on every update", heldEveryUpdate)
        check("event reduction continues during settlement", model.messages.first?.text.contains("update5") == true)
        check("continued native input does not repeatedly release and reacquire ownership", subject.interactions == [true])
        begin(); userScroll(scroll, to: 1400)
        ProbeSupport.settle(0.07)
        check("a new tracking gesture cancels the pending handoff", subject.interactions == [true] && model.snapshots == original)
        end()
        check("quiet in-range geometry eventually releases all buffered output", ProbeSupport.waitFor(timeout: 0.5) {
            subject.interactions.last == false && model.displayRevision == model.revision && model.snapshots != original
        })
        check("one continuous native interaction has exactly one release", subject.interactions == [true, false])
        check("upward navigation during settlement keeps its reading position", subject.scrollOffset == 1400
              && abs(scroll.contentView.bounds.minY - 1400) < 0.5)
        begin(); userScroll(scroll, to: 1640); end()
        // Re-estimation can end elasticity without changing the clip bounds.
        document.setFrameSize(NSSize(width: 600, height: 2100))
        marker.setFrameOrigin(NSPoint(x: 0, y: 2049))
        controller.geometryChanged()
        check("document re-estimation can complete settlement without another bounds event", ProbeSupport.waitFor(timeout: 0.5) {
            subject.interactions.last == false && abs(scroll.contentView.bounds.maxY - 2050) < 0.5
        })
        controller.stop(); controller.watch(scroll)
        check("stationary-input case starts from a fresh idle controller", ProbeSupport.waitFor(timeout: 0.5) {
            subject.interactions.last == false && abs(scroll.contentView.bounds.maxY - 2050) < 0.5
        })
        let beforeStationaryInput = model.snapshots
        userScroll(scroll, to: scroll.contentView.bounds.minY)
        feed(" stationary")
        check("stationary unbracketed input at bottom still holds streaming layout",
              subject.interactions.last == true && model.snapshots == beforeStationaryInput)
        check("an unbracketed wheel eventually hands back ownership without an end notification", ProbeSupport.waitFor(timeout: 0.5) {
            subject.interactions.last == false && model.snapshots != beforeStationaryInput
        })
        begin(); userScroll(scroll, to: 1200)
        subject.jumpToBottom(); controller.contentChanged(); end()
        check("an explicit jump survives gesture-end bookkeeping", ProbeSupport.waitFor(timeout: 0.5) {
            !subject.awayFromBottom && abs(scroll.contentView.bounds.maxY - 2050) < 0.5
        })
        var injectReleaseInput = true
        var releaseInputDelivered = false
        subject.onInteraction = { active in
            model.setScrollInteraction(active: active)
            if !active, injectReleaseInput {
                injectReleaseInput = false
                DispatchQueue.main.async {
                    releaseInputDelivered = true
                    userScroll(scroll, to: scroll.contentView.bounds.minY)
                }
            }
        }
        begin(); userScroll(scroll, to: 1700)
        document.setFrameSize(NSSize(width: 600, height: 2600))
        marker.setFrameOrigin(NSPoint(x: 0, y: 2549))
        subject.jumpToBottom(); controller.contentChanged(); end()
        let jumpedAfterInput = ProbeSupport.waitFor(timeout: 0.5) {
            releaseInputDelivered && subject.interactions.last == false && !subject.awayFromBottom
                && abs(scroll.contentView.bounds.maxY - 2550) < 0.5
        }
        check("late stationary input is delivered between release and positioning", releaseInputDelivered)
        check("reaching the old bottom cannot erase an explicit jump before late input", jumpedAfterInput)
        subject.onInteraction = { model.setScrollInteraction(active: $0) }

        // A delayed row-height correction is layout, not another navigation
        // input. The end notification must retain the last input's anchor.
        let rows = (0..<10).map { index in
            let row = NSView(frame: NSRect(x: 0, y: index * 200, width: 600, height: 200))
            document.addSubview(row)
            return row
        }
        controller.captureAnchor = {
            guard let index = rows.firstIndex(where: { $0.frame.maxY > scroll.contentView.bounds.minY }) else { return nil }
            return TranscriptViewportAnchor(id: UInt64(index), offset: rows[index].frame.minY - scroll.contentView.bounds.minY)
        }
        controller.anchorY = { anchor in rows[Int(anchor.id)].frame.minY }
        begin(); userScroll(scroll, to: 1200)
        let inputAnchor = subject.viewportAnchor
        check("reading anchor is measured from the last navigation input", inputAnchor?.id == 6 && inputAnchor?.offset == 0)
        rows.forEach { $0.setFrameOrigin(NSPoint(x: 0, y: $0.frame.minY + 80)) }
        controller.geometryChanged()
        end()
        check("gesture-end bookkeeping preserves the input anchor after delayed row layout", subject.viewportAnchor == inputAnchor)
        check("settlement restores the same content after delayed row layout", ProbeSupport.waitFor(timeout: 0.5) {
            subject.interactions.last == false && subject.viewportAnchor == inputAnchor
                && abs(scroll.contentView.bounds.minY - 1280) < 0.5
        })
        begin(); userScroll(scroll, to: 1160)
        let nextAnchor = subject.viewportAnchor
        check("subsequent navigation still updates the reading anchor", nextAnchor?.id == 5 && nextAnchor?.offset == -80)
        rows.forEach { $0.setFrameOrigin(NSPoint(x: 0, y: $0.frame.minY + 40)) }
        controller.geometryChanged()
        let transitionsBeforeEnd = subject.interactions.count
        end(); end()
        check("duplicate end notifications retain the new navigation anchor", subject.viewportAnchor == nextAnchor)
        check("duplicate ends settle once at the latest input's content", ProbeSupport.waitFor(timeout: 0.5) {
            subject.interactions.last == false && subject.interactions.count == transitionsBeforeEnd + 1
                && subject.viewportAnchor == nextAnchor
                && abs(scroll.contentView.bounds.minY - 1200) < 0.5
        })

        let input = TranscriptScrollInput.shared
        check("phase adapter maps direct gesture lifecycle", TranscriptScrollInput.input(phase: .began, momentum: []) == .gestureBegan
              && TranscriptScrollInput.input(phase: .changed, momentum: []) == .gestureChanged
              && TranscriptScrollInput.input(phase: .ended, momentum: []) == .gestureEnded
              && TranscriptScrollInput.input(phase: .cancelled, momentum: []) == .gestureCancelled)
        check("phase adapter maps momentum separately", TranscriptScrollInput.input(phase: [], momentum: .began) == .momentumBegan
              && TranscriptScrollInput.input(phase: [], momentum: .changed) == .momentumChanged
              && TranscriptScrollInput.input(phase: [], momentum: .ended) == .momentumEnded
              && TranscriptScrollInput.input(phase: [], momentum: .cancelled) == .momentumEnded)
        check("phase adapter distinguishes old wheels from may-begin", TranscriptScrollInput.input(phase: [], momentum: []) == .wheel
              && TranscriptScrollInput.input(phase: .mayBegin, momentum: []) == nil)
        let inputPoint = scroll.convert(NSPoint(x: 300, y: 100), to: nil)
        check("input routing resolves the actual enclosing scroll", TranscriptScrollInput.target(in: window, at: inputPoint) === scroll)
        let beforePhase = model.snapshots
        input.forward(.gestureBegan, in: window, at: inputPoint, momentum: false)
        nativeScroll(scroll, to: 1160)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        feed(" phase")
        ProbeSupport.settle(0.08)
        check("quiet geometry cannot end an active gesture", controller.interactionState == .scrolling
              && subject.interactions.last == true && model.snapshots == beforePhase)
        check("active transcript gesture defers CEF work", !CTXChromium.isReady()
              || CTXChromium.messagePumpMetrics()["deferred"]?.intValue == 1)
        input.forward(.gestureEnded, in: window, at: inputPoint, momentum: false)
        input.forward(.momentumBegan, in: window, at: NSPoint(x: -100, y: -100), momentum: true)
        end()
        ProbeSupport.settle(0.08)
        check("native tracking end and pointer movement cannot end active momentum", controller.interactionState == .scrolling
              && subject.interactions.last == true && model.snapshots == beforePhase)
        let beforeJump = scroll.contentView.bounds.minY
        subject.jumpToBottom(); controller.contentChanged()
        ProbeSupport.settle(0.08)
        check("explicit positioning waits for observed momentum to end", abs(scroll.contentView.bounds.minY - beforeJump) < 0.5
              && controller.interactionState == .scrolling)
        input.forward(.momentumEnded, in: window, at: NSPoint(x: -100, y: -100), momentum: true)
        check("momentum end hands off once and executes the pending jump", ProbeSupport.waitFor(timeout: 0.5) {
            controller.interactionState == .idle && subject.interactions.last == false
                && abs(scroll.contentView.bounds.maxY - 2550) < 0.5
        })
        check("settled transcript restores CEF work", CTXChromium.messagePumpMetrics()["deferred"]?.intValue == 0)

        userScroll(scroll, to: 1200)
        check("layout-driven bounce case begins from a settled reader", ProbeSupport.waitFor(timeout: 0.5) {
            controller.interactionState == .idle && subject.viewportAnchor != nil
        })
        let beforeBounceAnchor = subject.viewportAnchor
        document.setFrameSize(NSSize(width: 600, height: 1560))
        controller.geometryChanged()
        check("layout-induced overflow enters bouncing without a navigation event", controller.interactionState == .bouncing
              && subject.viewportAnchor == beforeBounceAnchor)
        nativeScroll(scroll, to: 1160)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        check("native return callbacks cannot overwrite the reading anchor", subject.viewportAnchor == beforeBounceAnchor)
        document.setFrameSize(NSSize(width: 600, height: 2600))
        controller.geometryChanged()
        check("bounce completion restores the last actual navigation anchor", ProbeSupport.waitFor(timeout: 0.5) {
            controller.interactionState == .idle && subject.viewportAnchor == beforeBounceAnchor
                && abs(scroll.contentView.bounds.minY - 1200) < 0.5
        })

        let nested = NSScrollView(frame: NSRect(x: 20, y: 1280, width: 120, height: 80))
        nested.documentView = Document(frame: NSRect(x: 0, y: 0, width: 120, height: 400))
        document.addSubview(nested)
        let nestedPoint = nested.convert(NSPoint(x: 40, y: 30), to: nil)
        check("nested scroll hit testing selects the nearest scroll owner", TranscriptScrollInput.target(in: window, at: nestedPoint) === nested)
        var nestedEvents: [TranscriptScrollInput.Event] = []
        let nestedToken = input.add(nested) { nestedEvents.append($0) }
        let beforeNested = subject.interactions.count
        input.forward(.gestureBegan, in: window, at: nestedPoint, momentum: false)
        input.forward(.momentumBegan, in: window, at: inputPoint, momentum: true)
        check("nested scrolling and its momentum do not acquire the transcript", nestedEvents == [.gestureBegan, .momentumBegan]
              && subject.interactions.count == beforeNested)
        input.forward(.gestureBegan, in: window, at: inputPoint, momentum: false)
        check("new direct input cancels the old momentum owner", nestedEvents.suffix(2) == [.gestureCancelled, .momentumEnded]
              && controller.interactionState == .scrolling)
        input.forward(.momentumChanged, in: window, at: nestedPoint, momentum: true)
        input.forward(.momentumEnded, in: window, at: nestedPoint, momentum: true)
        ProbeSupport.settle(0.08)
        check("late old momentum cannot end the new direct gesture", controller.interactionState == .scrolling
              && subject.interactions.last == true)
        input.forward(.gestureEnded, in: window, at: inputPoint, momentum: false)
        input.remove(nestedToken)
        nested.removeFromSuperview()
        begin(); userScroll(scroll, to: 1100); end()
        controller.stop()
        let stopped = subject.interactions
        ProbeSupport.settle(0.1)
        check("dismantling releases once and cancels pending settlement", stopped.last == false && subject.interactions == stopped)
        input.deliver(.wheel, to: scroll)
        check("dismantling removes the native input subscription", subject.interactions == stopped)
        let reentrantSubject = Subject()
        let reentrant = TranscriptScrollController(model: reentrantSubject, atBottom: { false })
        reentrant.watch(scroll)
        reentrantSubject.onInteraction = { [weak reentrant] active in
            if active { reentrant?.stop() }
        }
        input.deliver(.wheel, to: scroll)
        check("synchronous teardown during acquire runs after that event's effects", reentrant.interactionState == .idle
              && reentrantSubject.interactions == [true, false])
        input.deliver(.wheel, to: scroll)
        ProbeSupport.settle(0.08)
        check("reentrant teardown cancels sampling and cannot reacquire the old view", reentrantSubject.interactions == [true, false])
        reentrant.stop()
        return inputBoundsCheck() && ok
    }

    @MainActor
    private static func inputBoundsCheck() -> Bool {
        final class Root: NSView {
            var hits = 0
            override func hitTest(_ point: NSPoint) -> NSView? {
                hits += 1
                return super.hitTest(point)
            }
        }
        let window = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 400),
            styleMask: [.borderless], backing: .buffered, defer: false)
        let root = Root(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        let scroll = NSScrollView(frame: NSRect(x: 300, y: 0, width: 500, height: 400))
        scroll.documentView = Document(frame: NSRect(x: 0, y: 0, width: 500, height: 1200))
        root.addSubview(scroll)
        window.contentView = root
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        let input = TranscriptScrollInput()
        var events: [TranscriptScrollInput.Event] = []
        let token = input.add(scroll) { events.append($0) }
        defer { input.remove(token) }
        var ok = true
        func check(_ label: String, _ passed: Bool) {
            print("\(passed ? "PASS" : "FAIL") \(label)"); ok = passed && ok
        }
        print("DETAIL routing scroll bounds=\(scroll.bounds) visible=\(scroll.visibleRect)")
        root.hits = 0
        for _ in 0..<120 {
            input.forward(.wheel, in: window, at: NSPoint(x: 100, y: 100), momentum: false)
        }
        check("sidebar wheel input does not repeat whole-window transcript hit testing", root.hits == 0 && events.isEmpty)
        let point = scroll.convert(NSPoint(x: 100, y: 100), to: nil)
        input.forward(.gestureBegan, in: window, at: point, momentum: false)
        check("visible transcript input still uses exact hit testing", root.hits == 1 && events == [.gestureBegan])
        for _ in 0..<120 {
            input.forward(.gestureChanged, in: window, at: point, momentum: false)
        }
        check("a continuing gesture keeps its owner without repeated whole-window hit testing", root.hits == 1
              && events.count == 121 && events.allSatisfy { $0 == .gestureBegan || $0 == .gestureChanged })
        input.forward(.gestureChanged, in: window, at: NSPoint(x: 100, y: 100), momentum: false)
        check("moving direct input to the sidebar cancels the transcript owner", root.hits == 1
              && events.suffix(2) == [.gestureCancelled, .momentumEnded])
        scroll.isHidden = true
        events.removeAll(); root.hits = 0
        input.forward(.wheel, in: window, at: point, momentum: false)
        check("retained hidden transcript does not trigger a hit-test traversal", root.hits == 0 && events.isEmpty)
        scroll.isHidden = false
        let cover = NSView(frame: scroll.frame)
        root.addSubview(cover, positioned: .above, relativeTo: scroll)
        input.forward(.wheel, in: window, at: point, momentum: false)
        check("an overlay inside the coarse bounds still blocks transcript input", root.hits == 1 && events.isEmpty)
        cover.removeFromSuperview()
        input.forward(.gestureBegan, in: window, at: point, momentum: false)
        input.forward(.gestureEnded, in: window, at: point, momentum: false)
        root.hits = 0
        input.forward(.momentumBegan, in: window, at: NSPoint(x: 100, y: 100), momentum: true)
        input.forward(.momentumEnded, in: window, at: NSPoint(x: 100, y: 100), momentum: true)
        check("momentum keeps its owner outside the bounds without hit testing", root.hits == 0
              && events.suffix(2) == [.momentumBegan, .momentumEnded])
        return ok
    }

    @MainActor
    static func topCheck() -> Bool {
        var ok = true
        func check(_ name: String, _ passes: Bool) {
            print("\(passes ? "PASS" : "FAIL") \(name)")
            ok = passes && ok
        }
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 600, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        scroll.contentView = ElasticClip(frame: scroll.bounds)
        scroll.documentView = Document(frame: NSRect(x: 0, y: 0, width: 600, height: 1500))
        window.contentView = scroll
        window.orderFront(nil)
        let subject = Subject()
        subject.park(at: 0)
        var interruptions = 0
        var bottomVisible = false
        let tracker = TranscriptScrollController(
            model: subject, atBottom: { bottomVisible },
            onUserScroll: { interruptions += 1 }
        )
        tracker.watch(scroll)
        defer { tracker.stop() }
        check("conversation preserves native elastic scrolling", scroll.verticalScrollElasticity == .automatic)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        check("stationary edge notification does not cancel history restoration", interruptions == 0)
        userScroll(scroll, to: 180)
        let before = interruptions
        userScroll(scroll, to: 120)
        check("actual upward wheel movement interrupts programmatic positioning", interruptions == before + 1)
        let stopped = interruptions
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        check("continued stationary wheel notification leaves the anchor alone", interruptions == stopped)
        bottomVisible = true
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        check("stationary wheel notification still recognizes the bottom", !subject.awayFromBottom && subject.seen > 0)
        bottomVisible = false
        userScroll(scroll, to: 0)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        let interruptionsBeforeBounce = interruptions
        userScroll(scroll, to: -25)
        check("fixture really stretches beyond the top", scroll.contentView.bounds.minY == -25)
        userScroll(scroll, to: -60)
        check("top stretching does not interrupt an anchor",
              interruptions == interruptionsBeforeBounce && subject.scrollOffset == 0)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        check("ending the gesture waits for elastic return", subject.interactions.last == true)
        nativeScroll(scroll, to: -10)
        nativeScroll(scroll, to: 0)
        check("elastic return settles without a synthetic upward scroll",
              interruptions == interruptionsBeforeBounce && ProbeSupport.waitFor(timeout: 0.5) { subject.interactions.last == false })
        userScroll(scroll, to: 180)
        let interruptionsBeforeCrossing = interruptions
        userScroll(scroll, to: -25)
        check("a fast upward scroll crossing the top interrupts old positioning", interruptions == interruptionsBeforeCrossing + 1)
        userScroll(scroll, to: -60)
        userScroll(scroll, to: 0)
        check("the following rebound does not interrupt positioning again", interruptions == interruptionsBeforeCrossing + 1)
        bottomVisible = true
        userScroll(scroll, to: 1100)
        let interruptionsAtBottom = interruptions
        userScroll(scroll, to: 1140)
        check("fixture really stretches beyond the bottom", scroll.contentView.bounds.minY == 1140)
        userScroll(scroll, to: 1100)
        check("bottom rebound keeps following without cancelling restoration",
              !subject.awayFromBottom && interruptions == interruptionsAtBottom)
        tracker.stop()

        let model = AgentStreamModel(probeSessionID: "elastic-stream")
        defer { model.detach() }
        model.ingestForProbe(#"{"type":"assistant_message","seq":1,"item":"a","text":"original"}"#)
        let displayed = model.snapshots
        let displayedRows = model.displayRows
        let displayRevision = model.displayRevision
        model.park(at: 120)
        model.setScrollInteraction(active: true)
        model.ingestForProbe(#"{"type":"assistant_delta","seq":2,"item":"a","text":" update"}"#)
        model.ingestForProbe(#"{"type":"user_input_required","seq":3,"request_id":"question","call_id":"q","questions":[]}"#)
        check("live events continue while the scrolling document stays still",
              model.messages.first(where: { $0.role == .assistant })?.text == "original update"
                && model.snapshots == displayed && model.displayRows == displayedRows
                && model.displayRevision == displayRevision && model.unseen.growing && model.pendingUserInput?.id == "question")
        model.setScrollInteraction(active: false)
        check("gesture end displays all accumulated updates",
              ProbeSupport.waitFor(timeout: 1) {
                  model.snapshots != displayed && model.displayRows != displayedRows && model.displayRevision == model.revision
              })
        model.setScrollInteraction(active: true)
        model.ingestForProbe(#"{"type":"assistant_delta","seq":4,"item":"a","text":" more"}"#)
        model.jumpToBottom()
        check("jump to bottom immediately resumes current content during a gesture",
              model.displayRevision == model.revision && model.snapshots != displayed && !model.awayFromBottom)
        model.ingestForProbe(#"{"type":"assistant_delta","seq":5,"item":"a","text":" latest"}"#)
        check("following the bottom continues to display live output", model.displayRevision == model.revision)
        model.setScrollInteraction(active: false)
        return ok
    }

}
