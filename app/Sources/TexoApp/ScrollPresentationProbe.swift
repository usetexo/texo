import AppKit
import QuartzCore

/// Controlled clip motion or observed wheel input in an isolated production
/// window. Display-link gaps measure callback responsiveness, not presented FPS.
enum ScrollPresentationProbe {
    @MainActor static func run(window: NSWindow, host: NSView, scroll: NSScrollView) -> Bool {
        guard ProcessInfo.processInfo.environment["TEXO_SCROLL_PATH_VISIBLE"] == "1" else {
            print("FAIL visible scroll capture disabled; no foreground window requested")
            return false
        }
        guard let screen = NSScreen.main else { return false }
        let native = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_NATIVE"] != "0"
        let input = ProcessInfo.processInfo.environment["TEXO_SCROLL_PATH_INPUT"] == "1"
        let previousApplication = NSWorkspace.shared.frontmostApplication
        defer { previousApplication?.activate(options: []) }
        // Probes run inside App.init, before the normal launch event. Complete
        // launch before ordering a visible window or trusting occlusion state.
        NSApp.finishLaunching()
        NSApp.setActivationPolicy(.regular)
        let frame = screen.visibleFrame
        window.setFrameOrigin(NSPoint(x: frame.midX - window.frame.width / 2, y: frame.midY - window.frame.height / 2))
        window.title = "ctx \(input ? "滚轮输入诊断" : "自动滚动对照")（隔离数据）"
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        // A RunLoop-only wait does not dispatch AppKit activation/occlusion
        // events while this probe is still inside App.init.
        let visibilityDeadline = Date().addingTimeInterval(5)
        while !(window.occlusionState.contains(.visible) && NSApp.isActive && window.isKeyWindow),
              Date() < visibilityDeadline {
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01),
                                          inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
        }
        guard window.isVisible, window.occlusionState.contains(.visible), NSApp.isActive, window.isKeyWindow else {
            window.orderOut(nil)
            print("FAIL visible-scroll window did not become visible and active before measurement")
            return false
        }
        ProbeSupport.settle(0.5)
        let transcript = scroll is TranscriptTableScrollView
        let scroll = visibleScroll(in: host, transcript: transcript) ?? scroll
        if !input { NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll) }
        defer { if !input { NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll) } }
        let meter = Meter(scroll: scroll, host: host, window: window, input: input)
        let wheelMonitor = input ? NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak meter] event in
            MainActor.assumeIsolated {
                if let meter, event.window === window {
                    if meter.wheelEvents.isEmpty {
                        meter.firstWheel = Date()
                        print("INPUT firstWheel unix=\(Date().timeIntervalSince1970)")
                    }
                    meter.wheelEvents.append(["timestamp": event.timestamp, "deltaY": event.scrollingDeltaY,
                        "phase": event.phase.rawValue, "momentum": event.momentumPhase.rawValue,
                        "precise": event.hasPreciseScrollingDeltas])
                }
            }
            return event
        } : nil
        defer { if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) } }
        let link = host.displayLink(target: meter, selector: #selector(Meter.tick(_:)))
        // Fix the requested cadence across variants; otherwise ProMotion's
        // adaptive scheduling can change as the amount of drawing changes.
        let requestedHz = ProcessInfo.processInfo.environment["TEXO_SCROLL_PATH_HZ"].flatMap(Float.init)
        let hz = requestedHz ?? Float(screen.maximumFramesPerSecond)
        guard hz > 0, hz <= Float(screen.maximumFramesPerSecond) else { return false }
        link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        link.add(to: .main, forMode: .common)
        let deadline = Date().addingTimeInterval(input ? 900 : 24)
        let timer = Timer(timeInterval: input ? 0.2 : 24, repeats: input) { _ in
            MainActor.assumeIsolated {
                if input && Date() < deadline && (meter.firstMovement.map { Date().timeIntervalSince($0) < 30 } ?? true) { return }
                NSApp.stop(nil)
                if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero,
                    modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                    NSApp.postEvent(event, atStart: true)
                }
            }
        }
        let started = meter.begin()
        print("READY visible scroll comparison; input=\(input) startUnix=\(started) viewport=\(scroll.contentView.bounds.size) hz=\(hz)")
        RunLoop.main.add(timer, forMode: .common)
        NSApp.run()
        meter.finish()
        timer.invalidate(); link.invalidate(); window.orderOut(nil)
        let sorted = meter.intervals.sorted()
        guard sorted.count > 100 else {
            print("FAIL visible-scroll insufficient callbacks=\(sorted.count) occluded=\(meter.occluded)")
            return false
        }
        let report: [String: Any] = ["nativeSidebar": native,
            "region": scroll is TranscriptTableScrollView ? "transcript" : "sidebar", "callbacks": sorted.count,
            "input": input, "startUnix": started,
            "inputObservation": meter.inputObservation,
            "occludedCallbacks": meter.occluded, "maximumHz": screen.maximumFramesPerSecond,
            "requestedHz": hz, "viewportWidth": scroll.contentView.bounds.width,
            "viewportHeight": scroll.contentView.bounds.height,
            "travelPoints": meter.travel, "callbackP50MS": sorted[sorted.count / 2],
            "callbackP95MS": sorted[Int(Double(sorted.count - 1) * 0.95)],
            "callbackP99MS": sorted[Int(Double(sorted.count - 1) * 0.99)],
            "callbackMaxMS": sorted.last!, "intervalsMS": meter.intervals,
            "scheduledPeriodsMS": meter.periods, "deadlineLatenessMS": meter.lateness,
            "scrollWorkMS": meter.work, "offsets": meter.offsets,
            "wheelEvents": meter.wheelEvents,
            "cpuPhaseStatus": meter.phases.status, "cpuPhaseCheckpoints": meter.phases.report,
            "processID": ProcessInfo.processInfo.processIdentifier,
            "runID": meter.runID, "windowNumber": window.windowNumber,
            "windowScreenID": (window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { $0 as Any } ?? NSNull(),
            "windowBackingScale": window.backingScaleFactor,
            "sampleElapsedSeconds": meter.elapsed, "sampleVisible": meter.visible,
            "targetRebinds": meter.rebinds, "observedMovingSamples": meter.movingSamples,
            "configurationDeltas": meter.configurations, "heightTransactionDeltas": meter.transactions]
        print("METRIC visible-scroll " + String(decoding: try! JSONSerialization.data(withJSONObject: report, options: .sortedKeys), as: UTF8.self))
        let valid = meter.travel > (input ? 1000 : 10000) && (input ? meter.movingSamples > 30 : meter.occluded == 0)
        if !valid { print("FAIL visible-scroll travel=\(meter.travel) occluded=\(meter.occluded)") }
        return valid
    }

    @MainActor private static func visibleScroll(in host: NSView, transcript: Bool) -> NSScrollView? {
        func walk(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.window != nil, !scroll.isHiddenOrHasHiddenAncestor,
               (scroll.documentView?.frame.height ?? 0) > scroll.bounds.height + 500,
               transcript ? scroll is TranscriptTableScrollView : scroll.frame.width < 430 { return scroll }
            return view.subviews.lazy.compactMap(walk).first
        }
        return walk(host)
    }

    @MainActor private final class Meter: NSObject {
        var scroll: NSScrollView
        let host: NSView
        let window: NSWindow
        let input: Bool
        var started: TimeInterval = 0
        let runID = UUID().uuidString
        var phases = ScrollProbeCPUPhases()
        var elapsed: [Double] = []
        var visible: [Bool] = []
        var rebinds = 0
        var movingSamples = 0
        var last: TimeInterval?
        var direction: CGFloat = 1
        var travel: CGFloat = 0
        var intervals: [Double] = []
        var occluded = 0
        var periods: [Double] = []
        var lateness: [Double] = []
        var work: [Double] = []
        var offsets: [Double] = []
        var configurations: [Int] = []
        var transactions: [Int] = []
        var lastConfigurations = 0
        var lastTransactions = 0
        var lastOffset: CGFloat = 0
        var wheelEvents: [[String: Any]] = []
        var firstWheel: Date?
        var firstMovement: Date?
        private var pointerStart = NSPoint.zero
        private var pointerEnd = NSPoint.zero
        private var activeStart = false
        private var activeEnd = false
        private var activationChanges = 0
        private var activationTokens: [NSObjectProtocol] = []
        var inputObservation: [String: Any] {
            ["version": 1, "pointerStart": [pointerStart.x, pointerStart.y],
             "pointerEnd": [pointerEnd.x, pointerEnd.y], "activeStart": activeStart,
             "activeEnd": activeEnd, "activationChanges": activationChanges]
        }
        init(scroll: NSScrollView, host: NSView, window: NSWindow, input: Bool) {
            self.scroll = scroll; self.host = host; self.window = window; self.input = input
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        func begin() -> TimeInterval {
            let reading = phases.begin(counters: counters())
            started = reading.uptime
            pointerStart = NSEvent.mouseLocation
            activeStart = NSApp.isActive
            for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
                activationTokens.append(NotificationCenter.default.addObserver(
                    forName: name, object: NSApp, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.activationChanges += 1 }
                    })
            }
            return reading.unixSeconds
        }
        func finish() {
            // Read before orderOut/activation restoration. Controller snapshots
            // after process exit also include the user resuming normal work.
            pointerEnd = NSEvent.mouseLocation
            activeEnd = NSApp.isActive
            activationTokens.forEach(NotificationCenter.default.removeObserver)
            activationTokens.removeAll()
            phases.end(counters: counters())
        }
        private func counters() -> ScrollProbeCPUPhases.Counters {
            let sidebar = (scroll.documentView as? NSTableView)?.delegate as? NativeSidebarList.Coordinator
            let transcript = (scroll as? TranscriptTableScrollView)?.transcript
            return .init(callbacks: intervals.count,
                configurations: sidebar?.configurationCount ?? transcript?.configurationCount ?? 0,
                heightTransactions: sidebar?.heightTransactionCount ?? transcript?.transactionCount ?? 0,
                travelPoints: Double(travel), offsetY: Double(scroll.contentView.bounds.minY))
        }
        @objc func tick(_ link: CADisplayLink) {
            let now = ProcessInfo.processInfo.systemUptime
            defer { last = now }
            guard let last else { return }
            if scroll.window !== window || scroll.isHiddenOrHasHiddenAncestor,
               let replacement = ScrollPresentationProbe.visibleScroll(in: host, transcript: scroll is TranscriptTableScrollView), replacement !== scroll {
                scroll = replacement; lastOffset = scroll.contentView.bounds.minY; rebinds += 1
                print("TARGET rebound to visible production scroll view")
            }
            let shown = scroll.window === window && !scroll.isHiddenOrHasHiddenAncestor && window.occlusionState.contains(.visible)
            if !shown {
                if occluded == 0 { print("OCCLUSION attached=\(scroll.window === window) hidden=\(scroll.isHiddenOrHasHiddenAncestor) windowState=\(window.occlusionState.rawValue) windowVisible=\(window.isVisible) frame=\(window.frame)") }
                occluded += 1
                if !input { return }
            }
            intervals.append((now - last) * 1000)
            elapsed.append(now - started); visible.append(shown)
            offsets.append(scroll.contentView.bounds.minY)
            let sidebar = (scroll.documentView as? NSTableView)?.delegate as? NativeSidebarList.Coordinator
            let transcript = (scroll as? TranscriptTableScrollView)?.transcript
            let configured = sidebar?.configurationCount ?? transcript?.configurationCount ?? 0
            let transacted = sidebar?.heightTransactionCount ?? transcript?.transactionCount ?? 0
            configurations.append(configured - lastConfigurations)
            transactions.append(transacted - lastTransactions)
            lastConfigurations = configured; lastTransactions = transacted
            periods.append((link.targetTimestamp - link.timestamp) * 1000)
            lateness.append(max(0, CACurrentMediaTime() - link.targetTimestamp) * 1000)
            let start = CACurrentMediaTime()
            defer {
                work.append((CACurrentMediaTime() - start) * 1000)
                if phases.needsWarmCheckpoint(now: now) {
                    phases.warm(counters: counters())
                }
            }
            if input {
                let delta = abs(scroll.contentView.bounds.minY - lastOffset)
                if shown && delta > 0.5 && !wheelEvents.isEmpty && now - started > 2 {
                    movingSamples += 1
                    if firstMovement == nil {
                        firstMovement = Date()
                        print("INPUT sustainedMovement unix=\(Date().timeIntervalSince1970)")
                    }
                }
                travel += delta
                lastOffset = scroll.contentView.bounds.minY
                return
            }
            let limit = min(6000, max(0, (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height))
            let before = scroll.contentView.bounds.minY
            let next = min(limit, max(0, before + direction * 1200 * min(now - last, 0.03)))
            scroll.contentView.scroll(to: NSPoint(x: 0, y: next))
            scroll.reflectScrolledClipView(scroll.contentView)
            travel += abs(scroll.contentView.bounds.minY - before)
            if next >= limit { direction = -1 }; if next <= 0 { direction = 1 }
        }
    }
}
