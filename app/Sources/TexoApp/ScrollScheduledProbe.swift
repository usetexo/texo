import AppKit
import Darwin

/// Fixed timer opportunities, with layout left to the normal run loop.
/// Offscreen work diagnostics only: no presented frames or hardware input.
@MainActor enum ScrollScheduledProbe {
    static func run(scroll: NSScrollView, paneCount: Int, region: String,
                    validateTarget: @escaping () -> Bool) -> Bool {
        let driver = Driver(scroll: scroll, validateTarget: validateTarget)
        guard driver.motion.span > 500 else { return false }
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        defer { NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll) }
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        ProbeSupport.settle(0.1)
        let timer = Timer(timeInterval: 1 / ScrollScheduledMotion.hz, repeats: true) { [weak driver] _ in
            MainActor.assumeIsolated { driver?.tick() }
        }
        driver.begin = .capture()
        print("SCHEDULED begin region=\(region) unix=\(driver.begin!.unixSeconds)")
        RunLoop.main.add(timer, forMode: .default)
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        while !driver.finished && ProcessInfo.processInfo.systemUptime < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        timer.invalidate()
        let report = driver.report(panes: paneCount, region: region)
        print("METRIC scheduled-scroll " + String(decoding: try! JSONSerialization.data(withJSONObject: report, options: .sortedKeys), as: UTF8.self))
        if let path = ProcessInfo.processInfo.environment["TEXO_SCROLL_PATH_SNAPSHOT"],
           !saveSnapshot(scroll, to: URL(fileURLWithPath: path)) { return false }
        return report["diagnosticValid"] as? Bool == true
    }

    private static func saveSnapshot(_ view: NSView, to url: URL) -> Bool {
        let rect = view.bounds
        guard let source = view.bitmapImageRepForCachingDisplay(in: rect) else { return false }
        view.cacheDisplay(in: rect, to: source)
        guard let output = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: source.pixelsWide,
            pixelsHigh: source.pixelsHigh, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: output) else { return false }
        output.size = rect.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor(AppTheme.canvas).setFill()
        NSRect(origin: .zero, size: rect.size).fill()
        source.draw(in: NSRect(origin: .zero, size: rect.size))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = output.representation(using: .png, properties: [:]) else { return false }
        do { try data.write(to: url); return true } catch { return false }
    }

    @MainActor private final class Driver {
        let scroll: NSScrollView
        let motion: ScrollScheduledMotion
        let width: CGFloat
        let height: CGFloat
        var begin: ScrollProbeCPUPhases.Reading?
        var warm: ScrollProbeCPUPhases.Reading?
        var end: ScrollProbeCPUPhases.Reading?
        var step = 0
        var finished = false
        var offsets: [Double] = []
        var expected: [Double] = []
        var intervals: [Double] = []
        var elapsed: [Double] = []
        var lastTick: Double?
        var travel = 0.0
        var stableViewport = true
        var sufficientExtent = true
        var warmCounts: (Int, Int)?
        var endCounts: (Int, Int)?
        let validateTarget: () -> Bool
        var stableTarget = true
        var targetValidationChecks = 0

        init(scroll: NSScrollView, validateTarget: @escaping () -> Bool) {
            self.scroll = scroll
            self.validateTarget = validateTarget
            width = scroll.contentView.bounds.width
            height = scroll.contentView.bounds.height
            motion = ScrollScheduledMotion(span: min(3000, max(0,
                Double((scroll.documentView?.frame.height ?? 0) - height))))
        }

        private func counts() -> (Int, Int) {
            if let table = scroll as? TranscriptTableScrollView {
                return (table.transcript?.configurationCount ?? 0, table.transcript?.transactionCount ?? 0)
            }
            let sidebar = (scroll.documentView as? NSTableView)?.delegate as? NativeSidebarList.Coordinator
            return (sidebar?.configurationCount ?? 0, sidebar?.heightTransactionCount ?? 0)
        }

        func tick() {
            guard !finished else { return }
            let now = ProcessInfo.processInfo.systemUptime
            targetValidationChecks += 1
            if !validateTarget() { stableTarget = false }
            // Read the final boundary on the following timer opportunity, after
            // the last movement has had a normal run-loop turn to settle.
            if step == ScrollScheduledMotion.warmupSteps + ScrollScheduledMotion.measuredSteps {
                end = .capture(); endCounts = counts(); finished = true
                print("SCHEDULED end unix=\(end!.unixSeconds)")
                return
            }
            if step == ScrollScheduledMotion.warmupSteps {
                warm = .capture(); warmCounts = counts()
                print("SCHEDULED measured-begin unix=\(warm!.unixSeconds)")
            }
            stableViewport = stableViewport && abs(scroll.contentView.bounds.width - width) < 0.5
                && abs(scroll.contentView.bounds.height - height) < 0.5
            sufficientExtent = sufficientExtent
                && Double((scroll.documentView?.frame.height ?? 0) - height) >= motion.span - 0.5
            let before = Double(scroll.contentView.bounds.minY)
            let target = motion.offset(step: step)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: target))
            scroll.reflectScrolledClipView(scroll.contentView)
            if let warm {
                let actual = Double(scroll.contentView.bounds.minY)
                expected.append(target); offsets.append(actual)
                travel += abs(actual - before)
                elapsed.append(now - warm.uptime)
                if let lastTick { intervals.append((now - lastTick) * 1000) }
            }
            lastTick = now
            step += 1
        }

        func report(panes: Int, region: String) -> [String: Any] {
            let transcript = (scroll as? TranscriptTableScrollView)?.transcript
            let cpu = warm.flatMap { start in end.flatMap { ScrollScheduledMotion.cpuDelta(from: start, to: $0) } }
            let duration = warm.flatMap { start in end.map { $0.uptime - start.uptime } }
            var usage = rusage()
            let rssAvailable = getrusage(RUSAGE_SELF, &usage) == 0
            let valid = finished && stableTarget && stableViewport && sufficientExtent && cpu != nil
                && motion.matches(actual: offsets, travel: travel)
            let points: [[String: Any]] = [("begin", begin), ("measured-begin", warm), ("end", end)].compactMap { label, point in
                guard let point else { return nil }
                return ["phase": label, "uptimeBefore": point.uptimeBefore, "uptimeAfter": point.uptimeAfter,
                    "unixSeconds": point.unixSeconds,
                    "userCPUSeconds": point.userSeconds.map { $0 as Any } ?? NSNull(),
                    "systemCPUSeconds": point.systemSeconds.map { $0 as Any } ?? NSNull()]
            }
            return ["schema": 1, "mode": "offscreen-scheduled-work", "panes": panes, "region": region,
                "diagnosticValid": valid, "requestedHz": ScrollScheduledMotion.hz,
                "spanPoints": motion.span, "warmupSteps": ScrollScheduledMotion.warmupSteps,
                "measuredSteps": offsets.count, "processCPUSeconds": cpu.map { $0 as Any } ?? NSNull(),
                "measuredDurationSeconds": duration.map { $0 as Any } ?? NSNull(),
                "travelPoints": travel, "offsets": offsets, "expectedOffsets": expected,
                "timerIntervalsMS": intervals, "elapsedSeconds": elapsed, "checkpoints": points,
                "stableViewport": stableViewport, "sufficientExtent": sufficientExtent,
                "stableTarget": stableTarget, "targetValidationChecks": targetValidationChecks,
                "viewportWidth": width, "viewportHeight": height,
                "scrollDrawsBackground": scroll.drawsBackground,
                "clipDrawsBackground": scroll.contentView.drawsBackground,
                "scrollOpaque": scroll.isOpaque, "clipOpaque": scroll.contentView.isOpaque,
                "documentOpaque": scroll.documentView?.isOpaque ?? false,
                "cachePaneVisible": transcript.map { $0.cachePaneVisible as Any } ?? NSNull(),
                "cacheContentCount": transcript.map { $0.cachedContentCount as Any } ?? NSNull(),
                "nativeUserContentCount": transcript.map { $0.nativeUserContentCount as Any } ?? NSNull(),
                "hostingContentCount": transcript.map { $0.hostingContentCount as Any } ?? NSNull(),
                "cacheInactiveCount": transcript.map { $0.inactiveCachedContentCount as Any } ?? NSNull(),
                "cacheHeight": transcript.map { $0.cachedContentHeight as Any } ?? NSNull(),
                "cacheHeightBudget": transcript.map { $0.cachedContentHeightBudget as Any } ?? NSNull(),
                "configurationDelta": warmCounts.flatMap { start in endCounts.map { $0.0 - start.0 } }.map { $0 as Any } ?? NSNull(),
                "heightTransactionDelta": warmCounts.flatMap { start in endCounts.map { $0.1 - start.1 } }.map { $0 as Any } ?? NSNull(),
                "peakRSSBytes": rssAvailable ? usage.ru_maxrss as Any : NSNull(),
                "forcedLayoutCalls": 0, "syntheticHitTestCalls": 0,
                "presentedMetrics": NSNull(), "inputLatency": NSNull(), "releaseEligible": false]
        }
    }
}
