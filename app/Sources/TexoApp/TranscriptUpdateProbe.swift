import AppKit
import TexoCore
import Darwin
import SwiftUI

/// Production transcript checks run off-screen unless the explicit live-scroll
/// diagnostic is enabled. Callback timings do not claim compositor frame rates.
enum TranscriptUpdateProbe {
    @MainActor
    private final class Fixture {
        let model: AgentStreamModel
        let layout = AgentTranscriptLayout()
        var seq = 0
        var groupID: UInt64 = 0
        var finalID: UInt64 = 0
        init(turns: Int = 20, trailing: Int = 0, events: [[String: Any]]? = nil, model: AgentStreamModel? = nil) {
            self.model = model ?? AgentStreamModel(probeSessionID: UUID().uuidString)
            feed(["type": "session_started", "agent": "codex", "cwd": "/tmp", "capabilities": ["prompt"]])
            events?.forEach(feed)
            for i in 0..<(events == nil ? turns : 0) {
                feed(["type": "user_message", "text": "检查第 \(i) 段布局。"])
                feed(["type": "assistant_message", "item": "history-\(i)", "text": "这一段含 **强调**、`代码` 和中文正文。\n\n" + String(repeating: "长度变化用于检查消息高度。", count: i % 5 + 1)])
            }
            groupID = UInt64(seq + 1)
            feed(["type": "tool_requested", "call_id": "layout", "name": "shell", "summary": "检查展开后的布局"])
            feed(["type": "tool_completed", "call_id": "layout", "success": true, "output": "第一行输出\n第二行输出\n第三行输出"])
            finalID = UInt64(seq + 1)
            feed(["type": "assistant_message", "item": "live", "text": "末尾标记。"])
            for i in 0..<trailing {
                feed(["type": "assistant_message", "item": "following-\(i)", "text": "后续内容 \(i)。\n\n" + String(repeating: "为展开区域留出实际可见空间。", count: 8)])
            }
        }
        func feed(_ value: [String: Any]) {
            seq += 1
            var value = value
            value["seq"] = seq
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self))
        }
        var group: TranscriptRowSnapshot.ToolGroup? {
            guard let row = model.snapshots.first(where: { $0.id == groupID }), case .tools(let value) = row.kind else { return nil }
            return value
        }
        var finalText: String? {
            guard let row = model.snapshots.first(where: { $0.id == finalID }), case .assistant(let value) = row.kind else { return nil }
            return value.text
        }
    }

    @MainActor
    private final class Paints { var count = 0 }

    @MainActor
    private struct CountingTranscript: View {
        let model: AgentStreamModel
        let paints: Paints
        let layout: AgentTranscriptLayout
        @ObservedObject var gate: AgentPaneGate
        init(model: AgentStreamModel, paints: Paints, layout: AgentTranscriptLayout) {
            self.model = model
            self.paints = paints
            self.layout = layout
            gate = AgentStreamView.sharesComposerGate ? model.paneGate : model.transcriptGate
        }
        var body: some View {
            paints.count += 1
            return AgentStreamView(model: model, layout: layout).preferredColorScheme(.dark)
        }
    }

    @MainActor
    private final class OffscreenWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    @MainActor
    private final class Pane {
        let paints = Paints()
        let window: NSWindow
        let host: NSHostingView<CountingTranscript>
        let scroll: NSScrollView
        let layout: AgentTranscriptLayout
        init?(_ fixture: Fixture, width: CGFloat = 980) {
            layout = fixture.layout
            window = OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            host = NSHostingView(rootView: CountingTranscript(model: fixture.model, paints: paints, layout: fixture.layout))
            host.sizingOptions = []
            window.contentView = host
            window.setContentSize(NSSize(width: width, height: 700))
            window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
            window.orderFront(nil)
            ProbeSupport.settle(0.3)
            func find(_ view: NSView) -> NSScrollView? {
                if let value = view as? NSScrollView,
                   value is TranscriptNativeScrollView || !(value.documentView is NSTextView) { return value }
                return view.subviews.lazy.compactMap(find).first
            }
            guard let found = fixture.layout.bottomEdge.marker?.enclosingScrollView ?? find(host) else { window.orderOut(nil); return nil }
            scroll = found
        }
        func render(after count: Int) -> Bool {
            let deadline = Date().addingTimeInterval(1)
            while (paints.count <= count || (scroll as? TranscriptTableScrollView)?.transcript?.hasPendingLayout == true), Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
            }
            host.layoutSubtreeIfNeeded()
            return paints.count > count
        }
        func close() { window.orderOut(nil) }
        func draw(_ stage: String) {
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            if let path = ProcessInfo.processInfo.environment["TEXO_SHOT"], let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: path + "." + stage + ".png"))
            }
        }
        func atBottom(_ model: AgentStreamModel) -> Bool {
            if scroll.documentView is NSTextView {
                return scroll.contentView.bounds.maxY >= (scroll.documentView?.frame.maxY ?? .infinity) - 24
            }
            return layout.bottomEdge.isVisible(in: scroll)
        }
        func endPosition(_ model: AgentStreamModel) -> CGFloat? {
            ProbeSupport.transcriptEndY(in: scroll, edge: layout.bottomEdge)
        }
        func tailHeight(_ fixture: Fixture) -> CGFloat? {
            let start: CGFloat?
            if let text = scroll.documentView as? NSTextView {
                let range = (text.string as NSString).range(of: "末尾标记。")
                start = range.location == NSNotFound ? nil : TranscriptTextView.Keeper.historyCharacterY(range.location, in: text)
            } else {
                start = layout.history.clipY(for: fixture.finalID)
            }
            guard let start, let end = endPosition(fixture.model) else { return nil }
            return end - start
        }
        func updatedTail(after previous: CGFloat?, fixture: Fixture) -> Bool {
            let deadline = Date().addingTimeInterval(0.25)
            repeat {
                if let current = tailHeight(fixture), let previous,
                   current > previous + 1, atBottom(fixture.model) { return true }
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
            } while Date() < deadline
            return false
        }
    }

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok }
        let fixture = Fixture()
        let model = fixture.model
        defer { model.detach() }
        _ = model.snapshots
        model.park(at: 100)
        model.setScrollInteraction(active: true)
        fixture.feed(["type": "assistant_delta", "item": "live", "text": "缓冲的新内容。"])
        check("incoming content stays buffered during reading", fixture.finalText == "末尾标记。")
        model.toggleGroup(fixture.groupID)
        check("explicit expansion is immediate during scrolling", fixture.group?.expanded == true)
        check("expansion does not release buffered content", fixture.finalText == "末尾标记。")
        model.toggleTool(fixture.groupID)
        let toolExpanded = fixture.group?.entries.contains { if case .call(let call) = $0 { return call.expanded }; return false } == true
        check("nested expansion is immediate during scrolling", toolExpanded)
        model.toggleGroup(fixture.groupID)
        check("collapse is immediate during scrolling", fixture.group?.expanded == false)
        model.setScrollInteraction(active: false)
        check("ending the gesture commits the latest content", ProbeSupport.waitFor(timeout: 1) {
            fixture.finalText?.contains("缓冲的新内容。") == true
        })

        var composerTicks = 0
        var transcriptTicks = 0
        let composerWatch = model.paneGate.objectWillChange.sink { _ in
            MainActor.assumeIsolated { composerTicks += 1 }
        }
        let transcriptWatch = model.transcriptGate.objectWillChange.sink { _ in
            MainActor.assumeIsolated { transcriptTicks += 1 }
        }
        ProbeSupport.settle(0.05)
        let composerBefore = composerTicks
        let transcriptBefore = transcriptTicks
        fixture.feed(["type": "configuration_applied", "model": "only-composer-changed"])
        check("composer-only state still reaches the composer", ProbeSupport.waitFor(timeout: 1) {
            composerTicks > composerBefore && model.modelName == "only-composer-changed"
        })
        ProbeSupport.settle(0.05)
        check("composer-only state does not invalidate the transcript", transcriptTicks == transcriptBefore)
        fixture.feed(["type": "assistant_delta", "item": "live", "text": "消息区自己的更新。"])
        check("message content reaches the scoped transcript gate", ProbeSupport.waitFor(timeout: 1) {
            transcriptTicks > transcriptBefore
        })
        model.paneGate.setVisible(false)
        check("pane visibility reaches both scoped gates", !model.transcriptGate.isVisible)
        model.paneGate.setVisible(true)
        check("revealing restores both scoped gates", model.transcriptGate.isVisible)
        model.jumpToBottom()
        ProbeSupport.settle(0.05)
        let transcriptBeforeParking = transcriptTicks
        model.park(at: 100)
        check("reading-position overlay uses the transcript gate", ProbeSupport.waitFor(timeout: 1) {
            transcriptTicks > transcriptBeforeParking && model.awayFromBottom
        })
        withExtendedLifetime((composerWatch, transcriptWatch)) {}

        let rendered = Fixture(trailing: 8)
        defer { rendered.model.detach() }
        guard let pane = Pane(rendered) else { check("production transcript exists", false); return false }
        defer { pane.close() }
        func rowY(_ id: UInt64) -> CGFloat? {
            guard let text = pane.scroll.documentView as? NSTextView else { return rendered.layout.history.clipY(for: id) }
            guard let storage = text.textStorage else { return nil }
            var location: Int?
            if id == rendered.groupID, let target = TranscriptTextView.url(for: .group(id)) {
                storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
                    if value as? URL == target { location = range.location; stop.pointee = true }
                }
            } else {
                let range = (text.string as NSString).range(of: "末尾标记。")
                if range.location != NSNotFound { location = range.location }
            }
            return location.flatMap { TranscriptTextView.Keeper.historyCharacterY($0, in: text) }
        }
        func distance() -> CGFloat? {
            guard let a = rowY(rendered.groupID), let b = rowY(rendered.finalID) else { return nil }
            return b - a
        }
        // Restore a saved value through the production ViewModel contract;
        // the off-screen group may not have a lazy marker until it is realized.
        rendered.model.park(at: 0)
        rendered.model.viewportAnchor = .init(id: rendered.groupID, offset: 60)
        rendered.layout.history.controller?.contentChanged()
        check("the measured group is inside the viewport", ProbeSupport.waitFor(timeout: 1) {
            let measured = (pane.scroll as? TranscriptTableScrollView)?.transcript.map {
                $0.isMeasured(rendered.groupID) && !$0.hasPendingLayout
            } ?? true
            return measured && (rowY(rendered.groupID).map { abs($0 - pane.scroll.contentView.bounds.minY - 60) < 2 } ?? false)
        })
        pane.draw("collapsed")
        let collapsed = distance()
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: pane.scroll)
        TranscriptScrollProbe.userScroll(pane.scroll, to: pane.scroll.contentView.bounds.minY)
        var paints = pane.paints.count
        rendered.model.toggleGroup(rendered.groupID)
        check("expansion reaches a real SwiftUI update", pane.render(after: paints))
        pane.draw("expanded")
        ProbeSupport.settle(0.05)
        let expanded = distance()
        check("expanded group grows in the production layout (\(String(describing: collapsed)) → \(String(describing: expanded)))", collapsed != nil && expanded != nil && expanded! > collapsed! + 10)
        paints = pane.paints.count
        rendered.model.toggleTool(rendered.groupID)
        check("nested output reaches a real SwiftUI update", pane.render(after: paints))
        pane.draw("detail")
        ProbeSupport.settle(0.05)
        let detail = distance()
        check("expanded output has room below its summary (\(String(describing: expanded)) → \(String(describing: detail)))", detail != nil && expanded != nil && detail! > expanded! + 20)
        paints = pane.paints.count
        rendered.model.toggleGroup(rendered.groupID)
        _ = pane.render(after: paints)
        ProbeSupport.settle(0.05)
        check("collapse restores the original row spacing", distance().map { collapsed != nil && abs($0 - collapsed!) < 2 } ?? false)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: pane.scroll)
        rendered.model.jumpToBottom()
        check("return to latest still works after interaction", ProbeSupport.waitFor(timeout: 1) { pane.atBottom(rendered.model) })
        ok = visibleTailUnseen() && ok
        return ok
    }

    @MainActor
    private static func visibleTailUnseen() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok }
        for width: CGFloat in [480, 980] {
            let fixture = Fixture(turns: 0)
            defer { fixture.model.detach() }
            guard let pane = Pane(fixture, width: width),
                  let controller = fixture.layout.history.controller else { return false }
            let native = (pane.scroll as? TranscriptTableScrollView)?.transcript
            func settled() -> Bool { native?.hasPendingLayout != true }
            defer { pane.close() }
            let model = fixture.model
            check("\(width): short transcript leaves space below the actual tail",
                  (pane.endPosition(model) ?? .infinity) < pane.scroll.contentView.bounds.maxY - 100)

            // Expansion explicitly saves a reading anchor, even when all of
            // the expanded content still fits. Subsequent output is visible.
            model.toggleGroup(fixture.groupID)
            check("\(width): short expansion releases the saved reading position", ProbeSupport.waitFor(timeout: 1) {
                settled() && !model.awayFromBottom && model.scrollOffset == nil
            })
            fixture.feed(["type": "assistant_message", "item": "visible", "text": "已经在视口里的新回复。"])
            check("\(width): visible new reply never leaves an unread badge", ProbeSupport.waitFor(timeout: 1) {
                settled() && pane.atBottom(model) && !model.unseen.any && !model.awayFromBottom
            })

            // Long expanded output genuinely hides the tail. Reading must
            // retain both its anchor and the unseen-message notification.
            fixture.feed(["type": "tool_completed", "call_id": "layout", "success": true,
                          "output": String(repeating: "长输出用于确认正文仍在视口下方。\n", count: 80)])
            model.toggleTool(fixture.groupID)
            check("\(width): long expansion remains in reading mode", ProbeSupport.waitFor(timeout: 1) {
                settled() && !pane.atBottom(model) && model.awayFromBottom
            })
            print("TRACE expanded width=\(width) away=\(model.awayFromBottom) end=\(String(describing: pane.endPosition(model))) clip=\(pane.scroll.contentView.bounds) expanded=\(model.expandedTools[fixture.groupID] == true)")
            let readingY = pane.scroll.contentView.bounds.minY
            fixture.feed(["type": "assistant_message", "item": "hidden", "text": "仍在下方的新回复。"])
            check("\(width): offscreen reply retains unread count and reading position", ProbeSupport.waitFor(timeout: 1) {
                settled() && model.unseen.count == 1 && model.awayFromBottom
                    && abs(pane.scroll.contentView.bounds.minY - readingY) < 1
            })
            model.toggleGroup(fixture.groupID)
            check("\(width): collapse exposing the tail clears unread without another gesture", ProbeSupport.waitFor(timeout: 1) {
                settled() && pane.atBottom(model) && !model.unseen.any && !model.awayFromBottom
            })
            ProbeSupport.settle(0.1) // Let the cleared binding reach the overlay before capturing it.
            pane.draw("visible-tail-\(Int(width))")

            pane.window.setContentSize(NSSize(width: width, height: 200))
            ProbeSupport.settle(0.1)
            TranscriptScrollProbe.userScroll(pane.scroll, to: 0)
            check("\(width): smaller viewport leaves the reader above the tail", ProbeSupport.waitFor(timeout: 1) {
                settled() && model.awayFromBottom && !pane.atBottom(model)
            })
            fixture.feed(["type": "assistant_message", "item": "resize", "text": "调整窗口时的新回复。"])
            check("\(width): smaller viewport keeps unseen content", ProbeSupport.waitFor(timeout: 1) {
                settled() && model.unseen.count == 1
            })
            pane.window.setContentSize(NSSize(width: width, height: 700))
            check("\(width): enlarging the viewport exposes the tail and clears unread", ProbeSupport.waitFor(timeout: 1) {
                settled() && pane.atBottom(model) && !model.unseen.any && !model.awayFromBottom
            })

            // A persisted numeric offset may exceed the extent of a short
            // remounted transcript. It must not leave the same stale badge.
            model.park(at: 2000)
            model.viewportAnchor = nil
            fixture.feed(["type": "assistant_message", "item": "restored", "text": "恢复后可见的回复。"])
            controller.contentChanged()
            check("\(width): clamped saved offset clears unread when the actual tail is visible", ProbeSupport.waitFor(timeout: 1) {
                settled() && pane.atBottom(model) && !model.unseen.any && model.scrollOffset == nil
            })
        }
        return ok
    }

    @MainActor
    static func toolHeader() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok }
        for width: CGFloat in [480, 980] {
            let fixture = Fixture(turns: 2)
            defer { fixture.model.detach() }
            guard let pane = Pane(fixture, width: width) else { return false }
            defer { pane.close() }
            func button(_ id: UInt64) -> TranscriptCollapsedToolHeader? {
                func find(_ view: NSView) -> TranscriptCollapsedToolHeader? {
                    if let header = view as? TranscriptCollapsedToolHeader,
                       header.identifier?.rawValue == "agent-tool-group-\(id)" { return header }
                    return view.subviews.lazy.compactMap(find).first
                }
                return find(pane.host)
            }
            check("\(width): completed group uses a labeled native button", ProbeSupport.waitFor(timeout: 2) {
                button(fixture.groupID)?.accessibilityLabel()?.isEmpty == false
            })
            guard let header = button(fixture.groupID) else { return false }
            header.performClick(nil)
            check("\(width): native button expands its group", ProbeSupport.waitFor(timeout: 2) { fixture.group?.expanded == true })
            check("\(width): expanded details use the component renderer", ProbeSupport.waitFor(timeout: 2) { button(fixture.groupID) == nil })
            fixture.model.toggleGroup(fixture.groupID)
            check("\(width): collapsing reuses the native button", ProbeSupport.waitFor(timeout: 2) { button(fixture.groupID) === header })
            let paints = pane.paints.count
            fixture.feed(["type": "tool_requested", "call_id": "header-live", "name": "shell", "summary": "仍在运行"])
            guard pane.render(after: paints), let live = fixture.model.snapshots.last,
                  case .tools(let group) = live.kind else { return false }
            check("\(width): running group retains the live component renderer", group.active && button(live.id) == nil)
            fixture.feed(["type": "tool_completed", "call_id": "header-live", "success": false, "output": "完整失败详情"])
            check("\(width): completion exposes the failure count", ProbeSupport.waitFor(timeout: 2) {
                button(live.id)?.accessibilityLabel()?.hasSuffix(L10n.tr(" · %lld failed", 1)) == true
            })
            button(live.id)?.performClick(nil)
            check("\(width): reused action opens the correct group", ProbeSupport.waitFor(timeout: 2) {
                guard let row = fixture.model.snapshots.first(where: { $0.id == live.id }), case .tools(let group) = row.kind else { return false }
                return group.expanded && fixture.group?.expanded == false && button(live.id) == nil
            })
            fixture.model.toggleGroup(live.id)
            pane.window.setContentSize(NSSize(width: 160, height: 700))
            check("\(width): overflowing failure summary retains the component header", ProbeSupport.waitFor(timeout: 2) {
                guard let row = fixture.model.snapshots.first(where: { $0.id == live.id }), case .tools(let group) = row.kind else { return false }
                return !group.expanded && button(live.id) == nil && !((pane.scroll as? TranscriptTableScrollView)?.transcript?.hasPendingLayout ?? true)
            })
            pane.window.setContentSize(NSSize(width: 420, height: 700))
            check("\(width): native header fits after a width change", ProbeSupport.waitFor(timeout: 2) {
                guard let header = button(live.id), let parent = header.superview else { return false }
                return header.frame.minX >= 0 && header.frame.maxX <= parent.bounds.width && header.bounds.height > 0
            })
        }
        return ok
    }

    /// Re-enter rows with unchanged content and width through the production
    /// table. Cache hits must not create height/layout transactions while input
    /// owns the viewport. Elapsed times are diagnostics, not compositor FPS.
    @MainActor
    static func userBubble() -> Bool {
        var ok = true
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func check(_ name: String, _ value: Bool) {
            print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok
        }
        let enabled = ProcessInfo.processInfo.environment["TEXO_TRANSCRIPT_NATIVE_USER"] != "0"
        let texts = ["检查第 1 段布局。", "Hello, world!",
            String(repeating: "中文测试 English message wrapping. ", count: 10),
            "第一行\n第二行\n", "👩🏽‍💻 emoji é **literal** https://example.com",
            "  Leading and trailing spaces  ", "مرحبا بالعالم · שלום עולם",
            "https://example.com/" + String(repeating: "abcdefghijklmnopqrstuvwxyz0123456789", count: 4)]
        var records: [[String: Any]] = []
        func save(_ view: NSView, name: String) -> Bool {
            guard let directory = ProcessInfo.processInfo.environment["TEXO_USER_BUBBLE_OUTPUT"] else { return true }
            guard let source = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
            view.cacheDisplay(in: view.bounds, to: source)
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: source.pixelsWide,
                pixelsHigh: source.pixelsHigh, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return false }
            bitmap.size = view.bounds.size
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
            context.cgContext.scaleBy(x: CGFloat(bitmap.pixelsWide) / max(1, view.bounds.width),
                                      y: CGFloat(bitmap.pixelsHigh) / max(1, view.bounds.height))
            NSColor(AppTheme.canvas).setFill()
            NSRect(origin: .zero, size: view.bounds.size).fill()
            let image = NSImage(size: view.bounds.size)
            image.addRepresentation(source)
            image.draw(in: NSRect(origin: .zero, size: view.bounds.size), from: .zero,
                       operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            guard let data = bitmap.representation(using: .png, properties: [:]) else { return false }
            do {
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
                return true
            } catch { return false }
        }
        for width: CGFloat in [320, 480, 980] {
            let events: [[String: Any]] = texts.enumerated().flatMap { index, text in
                [["type": "user_message", "text": text],
                 ["type": "assistant_message", "item": "reply-\(index)", "text": "稳定回复。"]]
            }
            let fixture = Fixture(turns: 0, events: events)
            defer { fixture.model.detach() }
            guard let pane = Pane(fixture, width: width),
                  let scroll = pane.scroll as? TranscriptTableScrollView,
                  let table = scroll.documentView as? NSTableView, let native = scroll.transcript else { return false }
            defer { pane.close() }
            check("\(width): user bubble fixture stays outside every screen", NSScreen.screens.allSatisfy { !pane.window.frame.intersects($0.frame) })
            let entries = fixture.model.transcriptEntries
            let users = entries.enumerated().compactMap { row, entry -> Int? in
                if case .message(let snapshot) = entry.content, case .user = snapshot.kind { return row }
                return nil
            }
            guard users.count == texts.count else { return false }
            for (index, row) in users.enumerated() {
                guard case .message(let snapshot) = entries[row].content else { return false }
                TranscriptScrollProbe.userScroll(scroll, to: table.rect(ofRow: row).minY)
                let measured = ProbeSupport.waitFor(timeout: 2) {
                    !native.hasPendingLayout && native.isMeasured(snapshot.id)
                        && table.view(atColumn: 0, row: row, makeIfNecessary: false) != nil
                }
                check("\(width)/\(index): actual native row is available", measured)
                guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) else { return false }
                cell.layoutSubtreeIfNeeded()
                let bubble = descendants(cell).compactMap { $0 as? TranscriptUserBubble }.first
                check("\(width)/\(index): renderer follows the native user switch", (bubble != nil) == enabled)
                if ProcessInfo.processInfo.environment["TEXO_USER_BUBBLE_OUTPUT"] != nil {
                    check("\(width)/\(index): row screenshot is saved", save(cell, name: "\(Int(width))-\(index)"))
                }
                records.append(["width": width, "case": index, "height": table.rect(ofRow: row).height,
                                "native": bubble != nil, "text": texts[index]])
                if let bubble {
                    check("\(width)/\(index): native text preserves the exact literal input", bubble.textView.string == texts[index])
                    let range = NSRange(location: 0, length: (texts[index] as NSString).length)
                    let responder = pane.window.makeFirstResponder(bubble.textView)
                    bubble.textView.setSelectedRange(range)
                    let pasteboard = NSPasteboard.withUniqueName()
                    check("\(width)/\(index): native selection copies exact text to a private pasteboard",
                        responder && bubble.textView.writeSelection(to: pasteboard, types: bubble.textView.writablePasteboardTypes)
                            && pasteboard.string(forType: .string) == texts[index])
                    pasteboard.releaseGlobally()
                    bubble.textView.setSelectedRange(.init(location: 0, length: 0))
                }
            }
            let configurations = native.configurationCount
            for row in users.reversed() {
                TranscriptScrollProbe.userScroll(scroll, to: table.rect(ofRow: row).minY)
                ProbeSupport.settle(0.03)
            }
            check("\(width): revisiting cached user rows avoids reconfiguration", native.configurationCount == configurations)
            if enabled, let first = users.first,
               let cell = table.view(atColumn: 0, row: first, makeIfNecessary: false),
               let bubble = descendants(cell).compactMap({ $0 as? TranscriptUserBubble }).first {
                let range = NSRange(location: 0, length: 2)
                bubble.textView.setSelectedRange(range)
                TranscriptScrollProbe.userScroll(scroll, to: table.frame.height)
                ProbeSupport.settle(0.05)
                TranscriptScrollProbe.userScroll(scroll, to: table.rect(ofRow: first).minY)
                ProbeSupport.settle(0.05)
                let returned = table.view(atColumn: 0, row: first, makeIfNecessary: false)
                    .flatMap { descendants($0).compactMap { $0 as? TranscriptUserBubble }.first }
                check("\(width): reentry retains the native text view and selection",
                      returned === bubble && returned?.textView.selectedRange() == range)
            }
        }
        for (label, attachment) in [("files", ["id": "probe-file", "name": "说明.txt", "mime": "text/plain"]),
                                     ("images", ["id": "probe-image", "name": "image.png", "mime": "image/png"])] {
            let fixture = Fixture(turns: 0, events: [["type": "user_message", "text": "附件回退", label: [attachment]]])
            defer { fixture.model.detach() }
            guard let pane = Pane(fixture, width: 480), let scroll = pane.scroll as? TranscriptTableScrollView,
                  let native = scroll.transcript else { return false }
            defer { pane.close() }
            check("\(label): attachment snapshot is retained", fixture.model.snapshots.contains { row in
                guard case .user(let message) = row.kind else { return false }
                return label == "files" ? !message.files.isEmpty : !message.images.isEmpty
            })
            check("\(label): attachment user message keeps the original renderer", native.nativeUserContentCount == 0)
        }
        let pending = AgentStreamModel(probeSessionID: "native-user-pending", connection: UserBubbleConnection())
        let fixture = Fixture(turns: 0, events: [], model: pending)
        defer { pending.detach() }
        fixture.feed(["type": "configuration_applied", "model": "probe"])
        fixture.feed(["type": "turn_completed"])
        check("pending: isolated prompt is accepted", pending.send("发送状态必须保持原渲染"))
        guard let pane = Pane(fixture, width: 480), let scroll = pane.scroll as? TranscriptTableScrollView,
              let native = scroll.transcript else { return false }
        defer { pane.close() }
        check("pending: actual local echo has delivery status", pending.snapshots.contains { row in
            if case .user(let message) = row.kind { return message.deliveryStatus != nil }; return false
        })
        check("pending: delivery status keeps the original renderer", native.nativeUserContentCount == 0)
        if let directory = ProcessInfo.processInfo.environment["TEXO_USER_BUBBLE_OUTPUT"] {
            do {
                let data = try JSONSerialization.data(withJSONObject: records, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("geometry.json"))
            } catch { return false }
        }
        return ok
    }

    private final class UserBubbleConnection: AgentPanelConnection, @unchecked Sendable {
        func send(_ object: [String: Any]) throws {}
        func detach() {}
    }

    @MainActor
    static func nativeScrollWork() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok }
        let paneStyle = AgentPaneStyle.current
        var style = AgentProseStyle(bodySize: paneStyle.bodySize, lineSpacing: paneStyle.lineSpacing,
                                    blockSpacing: paneStyle.blockSpacing, itemSpacing: paneStyle.itemSpacing,
                                    foreground: paneStyle.foreground, strongWeight: paneStyle.strongWeight, typeface: .system)
        let pool = NativeMarkdownComponentPool()
        let cache = pool.transcriptBodies
        let source = "A [link](https://example.com)"
        _ = cache.resolve(1, source: source, style: style, dark: false)
        _ = cache.resolve(1, source: source, style: style, dark: false)
        check("unchanged message reuses prepared prose", cache.hits == 1)
        style.bodySize += 1
        _ = cache.resolve(1, source: source, style: style, dark: false)
        _ = cache.resolve(1, source: source, style: style, dark: true)
        check("type and theme changes bypass prepared prose", cache.hits == 1)
        let tableText = "| a | b |\n| --- | --- |\n| 1 | 2 |"
        if case .mixed(let parts) = cache.resolve(1, source: tableText, style: style, dark: true) {
            check("editing prose into a table changes the renderer", parts.contains { if case .table = $0 { return true }; return false })
        } else { check("editing prose into a table changes the renderer", false) }
        _ = cache.resolve(128, source: source, style: style, dark: true)
        _ = cache.resolve(1, source: source, style: style, dark: true)
        check("colliding message IDs never share a cached result", cache.hits == 1)
        pool.purge()
        _ = cache.resolve(1, source: String(repeating: "字", count: 1500), style: style, dark: true)
        check("oversized sources do not enter the pane cache", cache.count == 0)
        for id in 1...300 { _ = cache.resolve(UInt64(id), source: source, style: style, dark: true) }
        check("prepared bodies are bounded", cache.count == 127)
        pool.purge()
        check("component purge releases prepared bodies", cache.count == 0)
        for width: CGFloat in [480, 980] {
            let fixture = Fixture(turns: 400)
            defer { fixture.model.detach() }
            guard let pane = Pane(fixture, width: width),
                  let scroll = pane.scroll as? TranscriptTableScrollView,
                  let native = scroll.transcript, let table = scroll.documentView as? NSTableView,
                  let controller = pane.layout.history.controller else {
                check("production table is available", false); return false
            }
            defer { pane.close() }
            check("\(width): workload uses the production native table", true)
            check("\(width): workload window stays outside every screen", NSScreen.screens.allSatisfy { !pane.window.frame.intersects($0.frame) })
            check("\(width): initial native tail finishes measuring", ProbeSupport.waitFor(timeout: 2) {
                !native.hasPendingLayout && native.isMeasured(fixture.finalID) && pane.atBottom(fixture.model)
            })
            TranscriptScrollInput.shared.deliver(.gestureBegan, to: scroll)
            var travel: CGFloat = 0
            func traverse(steps: Int) -> [Double] {
                var costs: [Double] = []
                for tick in 0..<(steps * 2) {
                    let y = scroll.contentView.bounds.minY
                    let limit = max(0, scroll.contentView.documentRect.maxY - scroll.contentView.bounds.height)
                    let target = min(limit, max(0, y + (tick < steps ? -72 : 72)))
                    let start = ProcessInfo.processInfo.systemUptime
                    TranscriptScrollInput.shared.deliver(.gestureChanged, to: scroll)
                    TranscriptScrollProbe.nativeScroll(scroll, to: target)
                    NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
                    pane.host.layoutSubtreeIfNeeded()
                    costs.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                    travel += abs(scroll.contentView.bounds.minY - y)
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.004))
                }
                return costs
            }
            // Warm a wider interval so the measured pass cannot encounter an
            // unvisited boundary row merely because estimates changed on entry.
            for _ in 0..<2 { _ = traverse(steps: 80); ProbeSupport.settle(0.08) }
            let transactions = native.transactionCount
            let measurements = native.measurementCount
            let traversalConfigurations = native.configurationCount
            let traversalCreated = native.createdContentCount
            let costs = traverse(steps: 60)
            let drained = ProbeSupport.waitFor(timeout: 1) { !native.hasPendingLayout }
            let row: [String: Any] = ["width": width, "events": costs.count,
                "transactions": native.transactionCount - transactions,
                "measurements": native.measurementCount - measurements,
                "stepP95MS": costs.sorted()[Int(Double(costs.count - 1) * 0.95)],
                "stepMaxMS": costs.max()!]
            print("METRIC cached-native-scroll " + String(decoding: try! JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), as: UTF8.self))
            check("\(width): native clip actually traverses historical rows", travel > 8000)
            check("\(width): cached traversal drains without layout polling", drained)
            check("\(width): cached traversal does not process unchanged row heights", native.measurementCount == measurements)
            check("\(width): cached traversal does not submit layout transactions", native.transactionCount == transactions)
            check("\(width): warmed multi-screen history does not reconfigure content", native.configurationCount == traversalConfigurations)
            check("\(width): warmed multi-screen history does not allocate content hosts", native.createdContentCount == traversalCreated)
            check("\(width): native input retains viewport ownership", controller.interactionState == .scrolling)
            var available = 0
            table.enumerateAvailableRowViews { _, _ in available += 1 }
            check("\(width): scrolling retains bounded native row reuse", available > 0 && available < 40)
            TranscriptScrollInput.shared.deliver(.gestureEnded, to: scroll)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            check("\(width): input completion returns to idle", ProbeSupport.waitFor(timeout: 2) { controller.interactionState == .idle })
            fixture.model.jumpToBottom()
            check("\(width): explicit jump still reaches the measured tail", ProbeSupport.waitFor(timeout: 2) { pane.atBottom(fixture.model) && !native.hasPendingLayout })
            TranscriptScrollInput.shared.deliver(.gestureBegan, to: scroll)
            _ = traverse(steps: 12)
            ProbeSupport.settle(0.08)
            func finalProse(in view: NSView) -> AgentProseTextView? {
                if let text = view as? AgentProseTextView, text.built.text.string.contains("末尾标记。") { return text }
                return view.subviews.lazy.compactMap(finalProse).first
            }
            let selected = finalProse(in: pane.host)
            let selection = NSRange(location: 1, length: 2)
            selected?.setSelectedRange(selection)
            let configurations = native.configurationCount
            let created = native.createdContentCount
            _ = traverse(steps: 12)
            ProbeSupport.settle(0.08)
            print("METRIC cached-native-hosts width=\(width) configurations=\(native.configurationCount - configurations) created=\(native.createdContentCount - created) resident=\(native.cachedContentCount)")
            check("\(width): nearby revisits preserve hosted content without reconfiguration", native.configurationCount == configurations)
            check("\(width): nearby revisits allocate no new content hosts", native.createdContentCount == created)
            check("\(width): inactive content cache remains bounded", native.cachedContentCount <= max(128, available))
            check("\(width): viewport reuse preserves the native text view and selection", selected != nil && finalProse(in: pane.host) === selected && selected?.selectedRange() == selection)
            TranscriptScrollInput.shared.deliver(.gestureEnded, to: scroll)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            _ = ProbeSupport.waitFor(timeout: 2) { controller.interactionState == .idle }
            let oldHeight = pane.tailHeight(fixture)
            TranscriptScrollInput.shared.deliver(.gestureBegan, to: scroll)
            TranscriptScrollInput.shared.deliver(.gestureChanged, to: scroll)
            TranscriptScrollProbe.nativeScroll(scroll, to: scroll.contentView.bounds.minY - 1000)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            TranscriptScrollInput.shared.deliver(.gestureEnded, to: scroll)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            let reading = ProbeSupport.waitFor(timeout: 2) { controller.interactionState == .idle && fixture.model.awayFromBottom }
            let reader = pane.layout.history.captureAnchor()
            let updated = "末尾标记。\n\n" + String(repeating: "缓存更新后的正文需要重新排版，不能显示旧内容。", count: 20)
            let paints = pane.paints.count
            fixture.feed(["type": "assistant_message", "item": "live", "text": updated])
            let rendered = pane.render(after: paints)
            let preserved = reader.flatMap { anchor in
                pane.layout.history.viewportOffset(for: anchor.id).map { abs($0 - anchor.offset) < 2 }
            } == true
            check("\(width): offscreen cached updates preserve the reader", reading && rendered && fixture.finalText == updated && selected?.window == nil
                  && preserved)
            fixture.model.jumpToBottom()
            check("\(width): cached reentry applies new content and height", ProbeSupport.waitFor(timeout: 2) {
                guard let height = pane.tailHeight(fixture), let oldHeight else { return false }
                return pane.atBottom(fixture.model) && !native.hasPendingLayout && height > oldHeight + 100
                    && finalProse(in: pane.host)?.built.text.string.contains("缓存更新后的正文") == true
            })
            func mountedRows() -> (count: Int, complete: Bool) {
                var count = 0
                var complete = true
                table.enumerateAvailableRowViews { view, row in
                    guard row >= 0, row < table.numberOfRows else { return }
                    count += 1
                    complete = complete && (view.view(atColumn: 0) as? NSView)?.subviews.isEmpty == false
                }
                return (count, complete)
            }
            let left = NSScreen.screens.map(\.frame.minX).min() ?? 0
            pane.window.setFrameOrigin(NSPoint(x: left - width - 10000, y: -10000))
            pane.window.setContentSize(NSSize(width: width, height: 5000))
            check("\(width): a large viewport retains all required active hosts", ProbeSupport.waitFor(timeout: 2) {
                let mounted = mountedRows()
                return mounted.count > 32 && mounted.complete && !native.hasPendingLayout && native.cachedContentCount <= max(128, mounted.count)
                    && NSScreen.screens.allSatisfy { !pane.window.frame.intersects($0.frame) }
            })
            TranscriptScrollInput.shared.deliver(.gestureBegan, to: scroll)
            _ = traverse(steps: 220)
            TranscriptScrollInput.shared.deliver(.gestureEnded, to: scroll)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            _ = ProbeSupport.waitFor(timeout: 2) { controller.interactionState == .idle }
            fixture.model.jumpToBottom()
            check("\(width): distant history stays bounded and retains complete native rows", ProbeSupport.waitFor(timeout: 2) {
                let mounted = mountedRows()
                return mounted.complete && native.cachedContentCount <= max(128, mounted.count)
                    && !native.hasPendingLayout && pane.atBottom(fixture.model)
            })
            pane.window.setContentSize(NSSize(width: width, height: 700))
            pane.host.layoutSubtreeIfNeeded()
            pane.draw("cache-viewport-shrink")
            // AppKit can keep the enlarged viewport's preheated row views
            // mounted after shrinking. They remain native-owned active rows;
            // do not clear their contents to force a private cache count down.
            let recovered = ProbeSupport.waitFor(timeout: 2) {
                let mounted = mountedRows()
                return native.cachedContentCount <= max(128, mounted.count) && mounted.complete
                    && (native.cachedContentCount <= 32 || native.cachedContentHeight <= scroll.contentView.bounds.height * 16
                        || native.inactiveCachedContentCount == 0)
                    && !native.hasPendingLayout && pane.atBottom(fixture.model)
            }
            print("TRACE viewport-shrink width=\(width) resident=\(native.cachedContentCount) inactive=\(native.inactiveCachedContentCount) mounted=\(mountedRows().count) pending=\(native.hasPendingLayout) bottom=\(pane.atBottom(fixture.model)) state=\(controller.interactionState)")
            check("\(width): shrinking retains no excess inactive content or blank native rows", recovered)
            check("\(width): prepared replies survive view recycling within budget",
                  native.cachedBodyCount > 0 && native.cachedBodyCount <= 127 && native.cachedBodyHits > 0)
            fixture.model.paneGate.setVisible(false)
            check("\(width): hiding a pane releases its extended reading cache", ProbeSupport.waitFor(timeout: 2) {
                native.cachedBodyCount == 0 && native.cachedContentCount <= max(32, mountedRows().count) && !native.hasPendingLayout
            })
            check("\(width): background transcript is natively hidden from tracking and hit testing", scroll.isHidden)
            let parkedY = scroll.contentView.bounds.minY
            fixture.model.paneGate.setVisible(true)
            check("\(width): revealing a pane retains native content and position", ProbeSupport.waitFor(timeout: 2) {
                !scroll.isHidden && mountedRows().complete && !native.hasPendingLayout && pane.atBottom(fixture.model)
                    && abs(scroll.contentView.bounds.minY - parkedY) < 2
            })
        }
        return ok
    }

    /// Exercise the production table, including measured row growth and every
    /// sampled position after a jump. Never infer success from model intent.
    @MainActor
    static func nativeList() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok }
        for width: CGFloat in [480, 980] {
            let fixture = Fixture(turns: 400)
            defer { fixture.model.detach() }
            guard let pane = Pane(fixture, width: width), let scroll = pane.scroll as? TranscriptTableScrollView,
                  let native = scroll.transcript, let table = scroll.documentView as? NSTableView else {
                check("production transcript uses a native table", false); return false
            }
            defer { pane.close() }
            check("\(width): table window stays outside every screen", NSScreen.screens.allSatisfy { !pane.window.frame.intersects($0.frame) })
            check("\(width): native table commits the measured tail", ProbeSupport.waitFor(timeout: 2) {
                !native.hasPendingLayout && native.isMeasured(fixture.finalID) && pane.atBottom(fixture.model)
            })
            check("\(width): native row geometry equals the coordinator height cache", native.hasCoherentRowGeometry)
            check("\(width): custom row geometry preserves responsive scrolling",
                  type(of: table).isCompatibleWithResponsiveScrolling
                  && type(of: scroll).isCompatibleWithResponsiveScrolling
                  && type(of: scroll.contentView).isCompatibleWithResponsiveScrolling
                  && type(of: scroll.contentView) == NSClipView.self)
            check("\(width): stable IDs produce one native row per entry", table.numberOfRows == fixture.model.snapshots.count + 2)
            check("\(width): prose-only assistant messages use the selectable native renderer", native.nativeProseContentCount > 0)
            func availableRows() -> Int {
                var count = 0
                table.enumerateAvailableRowViews { _, _ in count += 1 }
                return count
            }
            check("\(width): long history only mounts viewport rows", availableRows() > 0 && availableRows() < 40)
            let idleTransactions = native.transactionCount
            let idleMeasurements = native.measurementCount
            ProbeSupport.settle(0.12)
            check("\(width): idle list performs no layout polling", native.transactionCount == idleTransactions && native.measurementCount == idleMeasurements)
            let previousHeight = pane.tailHeight(fixture)
            fixture.feed(["type": "assistant_delta", "item": "live", "text": String(repeating: "\n\n流式正文增长后必须完整排版并跟随。", count: 18)])
            check("\(width): streamed content grows the actual native row", ProbeSupport.waitFor(timeout: 2) {
                guard let before = previousHeight, let after = pane.tailHeight(fixture) else { return false }
                return after > before + 100 && !native.hasPendingLayout && pane.atBottom(fixture.model)
            })
            check("\(width): one changed row avoids measuring the history", native.measurementCount - idleMeasurements < 40)
            TranscriptScrollProbe.userScroll(scroll, to: scroll.contentView.bounds.minY - 200)
            check("\(width): native navigation reaches a stable reading position", ProbeSupport.waitFor(timeout: 2) {
                pane.layout.history.controller?.interactionState == .idle && !native.hasPendingLayout
            })
            guard let anchor = pane.layout.history.captureAnchor() else { check("reading anchor exists", false); return false }
            check("\(width): reading intent records the visible message", fixture.model.awayFromBottom && fixture.model.viewportAnchor?.id == anchor.id)
            func stableAnchor(for duration: TimeInterval) -> Bool {
                let deadline = Date().addingTimeInterval(duration)
                var stable = true
                repeat {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                    stable = stable && (pane.layout.history.viewportOffset(for: anchor.id).map { abs($0 - anchor.offset) < 2 } == true)
                } while Date() < deadline
                return stable && !native.hasPendingLayout
            }
            fixture.feed(["type": "assistant_message", "item": "appended", "text": "新增回复不应移动正在阅读的消息。"])
            check("\(width): append preserves every sampled reading offset", stableAnchor(for: 0.2))
            pane.window.setContentSize(NSSize(width: width == 480 ? 420 : 620, height: 700))
            check("\(width): width changes preserve the reading offset", stableAnchor(for: 0.25))
            TranscriptScrollProbe.userScroll(scroll, to: scroll.contentView.documentRect.maxY - scroll.contentView.bounds.height)
            check("\(width): manual native arrival resumes following after row realization", ProbeSupport.waitFor(timeout: 2) {
                !fixture.model.awayFromBottom && !fixture.model.unseen.any && pane.atBottom(fixture.model) && !native.hasPendingLayout
            })
            fixture.model.jumpToBottom()
            check("\(width): explicit jump reaches the committed native tail", ProbeSupport.waitFor(timeout: 2) {
                pane.atBottom(fixture.model) && !native.hasPendingLayout && pane.layout.history.controller?.interactionState == .idle
            })
            var stableTail = true
            for _ in 0..<40 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                stableTail = stableTail && (pane.endPosition(fixture.model).map { abs($0 - scroll.contentView.bounds.maxY) < 2 } == true)
            }
            check("\(width): every post-jump sample stays at the native tail", stableTail)
            fixture.feed(["type": "assistant_message", "item": "live", "text": "缩短后的完整回复。"])
            var coherentShrink = true
            var idleShrink = true
            for _ in 0..<40 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                coherentShrink = coherentShrink && (pane.endPosition(fixture.model).map { abs($0 - scroll.contentView.bounds.maxY) < 2 } == true)
                idleShrink = idleShrink && pane.layout.history.controller?.interactionState == .idle
            }
            check("\(width): shrinking a row at bottom preserves every tail sample", coherentShrink && !native.hasPendingLayout)
            check("\(width): layout shrink never acquires native input ownership", idleShrink && fixture.model.displayRevision == fixture.model.revision)
            let settled = native.transactionCount
            ProbeSupport.settle(0.12)
            check("\(width): settled jump leaves no repeating transactions", native.transactionCount == settled && !native.hasPendingLayout)
            check("\(width): scrolling and resizing retain bounded row reuse", availableRows() < 40)
            pane.window.contentView = nil
            ProbeSupport.settle(0.04)
            check("\(width): detaching releases the native scroll owner", pane.layout.history.controller == nil)
        }
        return ok
    }

    @MainActor
    static func bottomMotion() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok }
        let held = Fixture()
        defer { held.model.detach() }
        _ = held.model.snapshots
        held.model.setScrollInteraction(active: true)
        held.feed(["type": "assistant_delta", "item": "live", "text": "贴底手势中的新内容。"])
        check("incoming content is buffered even when the gesture starts at bottom", held.finalText == "末尾标记。")
        held.model.toggleGroup(held.groupID)
        check("explicit expansion stays immediate at bottom", held.group?.expanded == true)
        held.model.setScrollInteraction(active: false)
        check("gesture completion commits the latest bottom content", ProbeSupport.waitFor(timeout: 1) {
            held.finalText?.contains("贴底手势中的新内容。") == true
        })
        var events: [[String: Any]]?
        if let path = ProcessInfo.processInfo.environment["TEXO_MOTION_EVENTS"] {
            do {
                let contents = try String(contentsOfFile: path, encoding: .utf8)
                events = try contents.split(separator: "\n").map {
                    try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] ?? [:]
                }
                guard events?.isEmpty == false, events?.allSatisfy({ $0["type"] is String }) == true else {
                    check("explicit event replay is valid and nonempty", false); return false
                }
            } catch { check("explicit event replay can be decoded", false); return false }
        }
        var trace = "streaming,frame,tick,origin,document,end,gap,away\n"
        for streaming in [false, true] {
            let fixture = Fixture(turns: 150, events: events)
            defer { fixture.model.detach() }
            if streaming { fixture.feed(["type": "turn_started"]) }
            guard let pane = Pane(fixture) else { check("production transcript exists", false); return false }
            defer { pane.close() }
            guard NSScreen.screens.allSatisfy({ !pane.window.frame.intersects($0.frame) }) else {
                print("TRACE unexpected window=\(pane.window.frame), screens=\(NSScreen.screens.map(\.frame))")
                check("test window stays outside visible screens", false); return false
            }
            check("starts at the measured tail", ProbeSupport.waitFor(timeout: 1) { pane.atBottom(fixture.model) })
            print("TRACE input=real clip geometry and native live-scroll notifications (not physical trackpad input)")
            func move(_ delta: CGFloat, phase: NSEvent.Phase) {
                // Off-screen synthetic wheel events do not reliably carry a
                // target window; responsive NSTextView can also wait for their
                // event queue. Drive the real clip and native lifecycle directly.
                let center = NotificationCenter.default
                if phase == .began { center.post(name: NSScrollView.willStartLiveScrollNotification, object: pane.scroll) }
                if delta != 0 {
                    let bounds = pane.scroll.contentView.bounds
                    let document = pane.scroll.contentView.documentRect
                    let target = min(max(bounds.minY - delta, document.minY), max(document.minY, document.maxY - bounds.height))
                    TranscriptScrollProbe.userScroll(pane.scroll, to: target)
                }
                if phase == .ended { center.post(name: NSScrollView.didEndLiveScrollNotification, object: pane.scroll) }
            }
            move(80, phase: .began)
            for _ in 0..<12 { move(80, phase: .changed); ProbeSupport.settle(0.01) }
            move(0, phase: .ended)
            ProbeSupport.settle(0.2)
            check("scroll input leaves the bottom", !pane.atBottom(fixture.model))
            var settledGaps: [CGFloat] = []
            var gestureGaps: [CGFloat] = []
            for frame in 0..<150 {
                if frame < 90 { move(-40, phase: frame == 0 ? .began : .changed) }
                if frame == 90 { move(0, phase: .ended) }
                if streaming, frame.isMultiple(of: 3) {
                    fixture.feed(["type": "assistant_delta", "item": "live", "text": "\n\n继续输出第 \(frame) 段，检查滚动到末尾时的位移。"])
                }
                for tick in 0..<4 {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.004))
                    let bounds = pane.scroll.contentView.bounds
                    let end = pane.endPosition(fixture.model) ?? .nan
                    let gap = end - bounds.maxY
                    trace += "\(streaming),\(frame),\(tick),\(bounds.minY),\(pane.scroll.contentView.documentRect.maxY),\(end),\(gap),\(fixture.model.awayFromBottom)\n"
                    if frame >= 35, frame < 90 { gestureGaps.append(gap) }
                    // A newly inserted line legitimately precedes its async
                    // follow. Measure stability after two event frames without
                    // another delta, rather than treating that growth as jitter.
                    if frame >= 130, frame % 3 == 2 { settledGaps.append(gap) }
                }
            }
            let span = (settledGaps.max() ?? .infinity) - (settledGaps.min() ?? 0)
            let backtracks = zip(gestureGaps, gestureGaps.dropFirst()).filter { $1 - $0 > 2 }.count
            print("TRACE streaming=\(streaming) opposite movements=\(backtracks), settled gap range=\(span), last=\(settledGaps.last ?? .nan)")
            check("\(streaming ? "streaming" : "static") downward gesture has no opposing tail corrections", gestureGaps.allSatisfy(\.isFinite) && backtracks == 0)
            check("\(streaming ? "streaming" : "static") tail is reached after the gesture", pane.atBottom(fixture.model))
            check("\(streaming ? "streaming" : "static") settled tail stays within two points", span < 2)
            check("native follow aligns with the measured tail target", abs(settledGaps.last ?? .nan) < 2)
            if streaming { check("latest streamed content is displayed after scrolling", fixture.finalText?.contains("第 147 段") == true) }
            pane.draw(streaming ? "motion-streaming" : "motion-static")
        }
        let tracePath = ProcessInfo.processInfo.environment["TEXO_MOTION_TRACE"]
            ?? ProcessInfo.processInfo.environment["TEXO_SHOT"].map { $0 + ".csv" }
        if let path = tracePath {
            try? trace.write(toFile: path, atomically: true, encoding: .utf8)
        }
        return ok
    }

    @MainActor
    static func bottomArrival() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok }
        var csv = "width,growth,trial,phase,origin,document,end,anchor,visibleProse,reveals\n"
        for (width, growth) in [(CGFloat(480), 0), (480, 80), (980, 0), (980, 80)] {
            let fixture = Fixture(turns: 400)
            defer { fixture.model.detach() }
            guard let pane = Pane(fixture, width: width) else { check("arrival pane exists", false); return false }
            defer { pane.close() }
            let outside = NSScreen.screens.allSatisfy { !pane.window.frame.intersects($0.frame) }
            check("\(width)/\(growth): arrival window stays off screen", outside)
            guard outside else { return false }
            if growth > 0 {
                let (events, continuation) = AsyncStream<Int>.makeStream()
                var sent = 0
                let timer = Timer.scheduledTimer(withTimeInterval: 0.008, repeats: true) { timer in
                    let finished = MainActor.assumeIsolated {
                        continuation.yield(sent); sent += 1; return sent == growth
                    }
                    if finished { timer.invalidate(); continuation.finish() }
                }
                var received = 0
                let task = Task { @MainActor in
                    for await index in events {
                        fixture.feed(["type": "assistant_delta", "item": "live", "text": "\n\n第 \(index) 段正文：先让同一条回复增长，再检查停止输出后的手动到底行为。"])
                        received += 1
                    }
                }
                let delivered = ProbeSupport.waitFor(timeout: 10) { received == growth }
                timer.invalidate(); continuation.finish(); task.cancel()
                check("\(width)/\(growth): asynchronous growth is displayed before manual arrival",
                      delivered && fixture.finalText?.contains("第 \(growth - 1) 段正文") == true)
            }
            let ready = ProbeSupport.waitFor(timeout: 1) {
                pane.endPosition(fixture.model).map { abs($0 - pane.scroll.contentView.bounds.maxY) < 2 } == true
            }
            check("\(width)/\(growth): arrival begins at a measured tail", ready)
            guard ready, let controller = fixture.layout.history.controller else { return false }
            check("\(width)/\(growth): arrival uses one coherent row height model",
                  (pane.scroll as? TranscriptTableScrollView)?.transcript?.hasCoherentRowGeometry == true)
            print("TRACE native scroll=\(type(of: pane.scroll)) elasticity=\(pane.scroll.verticalScrollElasticity.rawValue) document=\(pane.scroll.contentView.documentRect.height) viewport=\(pane.scroll.contentView.bounds.height)")
            check("\(width)/\(growth): transcript preserves native elastic scrolling",
                  pane.scroll.verticalScrollElasticity != .none)
            var phase = "prepare"
            var trial = 0
            var reveals = 0
            var measuredReveals = 0
            var blanks = 0
            var releaseAnchors: [CGFloat] = []
            var pressureAnchors: [CGFloat] = []
            func visibleProse(_ view: NSView) -> Int {
                if let prose = view as? AgentProseTextView, prose.window != nil,
                   !prose.isHidden, prose.convert(prose.bounds, to: pane.scroll.contentView).intersects(pane.scroll.contentView.bounds) { return 1 }
                return view.subviews.reduce(0) { $0 + visibleProse($1) }
            }
            func record() {
                let bounds = pane.scroll.contentView.bounds
                let end = pane.endPosition(fixture.model) ?? .nan
                let anchor = fixture.layout.history.viewportOffset(for: fixture.finalID) ?? .nan
                let visible = visibleProse(pane.scroll.documentView!)
                if phase == "release" { releaseAnchors.append(anchor) }
                if phase == "pressure" { pressureAnchors.append(anchor) }
                if phase == "gesture" || phase == "pressure" || phase == "release", visible == 0 { blanks += 1 }
                csv += "\(width),\(growth),\(trial),\(phase),\(bounds.minY),\(pane.scroll.contentView.documentRect.maxY),\(end),\(anchor),\(visible),\(reveals)\n"
            }
            let original = controller.revealEnd
            defer { controller.revealEnd = original }
            controller.revealEnd = {
                reveals += 1
                if pane.endPosition(fixture.model) != nil { measuredReveals += 1 }
                record()
                original()
                record()
            }
            let recorder = Box(record)
            let token = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                object: pane.scroll.contentView, queue: .main) { _ in MainActor.assumeIsolated { recorder.value() } }
            defer { NotificationCenter.default.removeObserver(token) }
            for index in 0..<3 {
                trial = index
                phase = "prepare"
                let start = pane.scroll.contentView.bounds.minY
                NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: pane.scroll)
                TranscriptScrollProbe.userScroll(pane.scroll, to: start - 160)
                NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: pane.scroll)
                ProbeSupport.settle(0.04)
                check("\(width)/\(growth)/\(trial): manual navigation first leaves the bottom",
                      fixture.model.awayFromBottom && abs(pane.scroll.contentView.bounds.minY - start) > 100)
                let end = pane.endPosition(fixture.model) ?? .nan
                print("TRACE arrival width=\(width) growth=\(growth) trial=\(trial) estimatedExcess=\(pane.scroll.contentView.documentRect.maxY - end)")
                phase = "gesture"
                blanks = 0
                NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: pane.scroll)
                var stableArrival = 0
                var approachSteps = 0
                while approachSteps < 400 && stableArrival < 3 {
                    approachSteps += 1
                    let bounds = pane.scroll.contentView.bounds
                    let bottom = pane.scroll.contentView.documentRect.maxY - bounds.height
                    TranscriptScrollProbe.userScroll(pane.scroll, to: min(bounds.minY + 80, bottom))
                    RunLoop.main.run(until: Date().addingTimeInterval(0.008))
                    let aligned = pane.endPosition(fixture.model).map { abs($0 - pane.scroll.contentView.bounds.maxY) < 2 } == true
                    let pending = (pane.scroll as? TranscriptTableScrollView)?.transcript?.hasPendingLayout == true
                    stableArrival = aligned && !pending ? stableArrival + 1 : 0
                }
                check("\(width)/\(growth)/\(trial): bounded native input reaches the actual tail before pressure", stableArrival == 3)
                // Keep applying bounded downward input after arrival, before
                // releasing the gesture. Sample every native bounds change as
                // well as each step; a stationary clip must not make this empty.
                phase = "pressure"
                pressureAnchors = []
                let pressureReveals = reveals
                record()
                var bounded = true
                for _ in 0..<40 {
                    let bounds = pane.scroll.contentView.bounds
                    let document = pane.scroll.contentView.documentRect
                    let bottom = max(document.minY, document.maxY - bounds.height)
                    TranscriptScrollProbe.userScroll(pane.scroll, to: min(bounds.minY + 40, bottom))
                    ProbeSupport.settle(0.008)
                    let current = pane.scroll.contentView.bounds
                    let currentDocument = pane.scroll.contentView.documentRect
                    bounded = bounded && current.minY >= currentDocument.minY - 0.5
                        && current.maxY <= currentDocument.maxY + 0.5
                    record()
                }
                let pressureSpan = (pressureAnchors.max() ?? .infinity) - (pressureAnchors.min() ?? 0)
                print("TRACE pressure width=\(width) growth=\(growth) trial=\(trial) anchorSpan=\(pressureSpan)")
                check("\(width)/\(growth)/\(trial): continued downward input stays inside the native range", bounded)
                check("\(width)/\(growth)/\(trial): continued downward input keeps visible content still",
                      pressureAnchors.count >= 41 && pressureAnchors.allSatisfy(\.isFinite) && pressureSpan < 0.5)
                check("\(width)/\(growth)/\(trial): continued downward input does not request another lazy jump", reveals == pressureReveals)
                releaseAnchors = []
                let before = measuredReveals
                phase = "release"; record()
                NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: pane.scroll)
                ProbeSupport.settle(0.12); record()
                let span = (releaseAnchors.max() ?? .infinity) - (releaseAnchors.min() ?? 0)
                print("TRACE handoff width=\(width) growth=\(growth) trial=\(trial) measuredReveals=\(measuredReveals - before) anchorSpan=\(span) blanks=\(blanks)")
                check("\(width)/\(growth)/\(trial): releasing a measured bottom avoids lazy re-realization", measuredReveals == before)
                check("\(width)/\(growth)/\(trial): handoff never shifts the last message within the viewport",
                      releaseAnchors.count >= 2 && releaseAnchors.allSatisfy(\.isFinite) && span < 0.5)
                check("\(width)/\(growth)/\(trial): visible prose remains mounted through arrival", blanks == 0)
                check("\(width)/\(growth)/\(trial): handoff ends on the actual tail", pane.endPosition(fixture.model).map { abs($0 - pane.scroll.contentView.bounds.maxY) < 2 } == true)
            }
            if ProcessInfo.processInfo.environment["TEXO_SHOT"] != nil { pane.draw("arrival-\(Int(width))-\(growth)") }
        }
        if let path = ProcessInfo.processInfo.environment["TEXO_MOTION_TRACE"]
            ?? ProcessInfo.processInfo.environment["TEXO_SHOT"].map({ $0 + ".csv" }) {
            try? csv.write(toFile: path, atomically: true, encoding: .utf8)
        }
        return ok
    }

    @MainActor
    static func continuousFollow() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok }
        var trace = "scenario,width,tick,origin,document,end,gap,anchor,revision,displayRevision,away,reveals\n"
        let cases: [(String, CGFloat)] = [("paragraph", 480), ("paragraph", 980), ("markdown", 480), ("markdown", 980)]
        let markup = Array(String(repeating: "\n\n### 输出结果\n\n**强调**与普通正文，流式追加时改变折行。\n\n```swift\nlet result = 123\nprint(result)\n```\n\n| 项目 | 结果 |\n| --- | --- |\n| 第一项 | 完成 |\n| 第二项 | 检查中 |\n\n<details><summary>展开详情</summary>\n\n内部正文继续增长。\n\n</details>\n", count: 20))
        for (scenario, width) in cases {
            let fixture = Fixture(turns: 400)
            defer { fixture.model.detach() }
            fixture.feed(["type": "turn_started", "timestamp_ms": Date().timeIntervalSince1970 * 1000])
            guard let pane = Pane(fixture, width: width) else { check("continuous follow exists", false); return false }
            defer { pane.close() }
            check("\(scenario) \(width): window stays off screen", NSScreen.screens.allSatisfy { !pane.window.frame.intersects($0.frame) })
            let initiallyMeasured = ProbeSupport.waitFor(timeout: 1) {
                pane.atBottom(fixture.model) && fixture.layout.history.viewportOffset(for: fixture.finalID) != nil
            }
            check("\(scenario) \(width): initial latest row and tail are measured", initiallyMeasured)
            guard initiallyMeasured else { pane.draw("initial-failed"); return false }
            var reveals = 0
            if let controller = fixture.layout.history.controller {
                let original = controller.revealEnd
                controller.revealEnd = { reveals += 1; original() }
            }
            var previous: CGFloat?
            var previousHeight: CGFloat?
            var shrinks: CGFloat = 0
            var measured = 0
            var measuredTails = 0
            var reversals: [CGFloat] = []
            var frozen = 0
            let revision = fixture.model.revision
            let (ticks, continuation) = AsyncStream<Int>.makeStream()
            var sent = 0
            let timer = Timer.scheduledTimer(withTimeInterval: 0.004, repeats: true) { timer in
                let finished = MainActor.assumeIsolated {
                    continuation.yield(sent)
                    sent += 1
                    return sent == 600
                }
                if finished { timer.invalidate(); continuation.finish() }
            }
            var received = 0
            let task = Task { @MainActor in
                for await tick in ticks {
                    // Sample the preceding render before delivering the next
                    // delta. Never force layout or paint in the timed stream.
                    let bounds = pane.scroll.contentView.bounds
                    let end = pane.endPosition(fixture.model) ?? .nan
                    if end.isFinite { measuredTails += 1 }
                    let anchor = fixture.layout.history.viewportOffset(for: fixture.finalID)
                    if let anchor, let previous, anchor - previous > 2 { reversals.append(anchor - previous) }
                    if let anchor {
                        measured += 1
                        if end.isFinite {
                            let height = end - bounds.minY - anchor
                            if let previousHeight { shrinks += max(0, previousHeight - height) }
                            previousHeight = height
                        }
                    }
                    previous = anchor
                    if fixture.model.displayRevision != fixture.model.revision { frozen += 1 }
                    trace += "\(scenario),\(width),\(tick),\(bounds.minY),\(pane.scroll.contentView.documentRect.maxY),\(end),\(end - bounds.maxY),\(anchor ?? .nan),\(fixture.model.revision),\(fixture.model.displayRevision),\(fixture.model.awayFromBottom),\(reveals)\n"
                    if tick.isMultiple(of: 3) {
                        let start = (tick / 3 * 20) % markup.count
                        let text = scenario == "paragraph" ? "\n\n继续输出片段 \(tick)：这里只追加普通正文，已有内容无需重新解释。" : String(markup[start..<min(start + 20, markup.count)])
                        fixture.feed(["type": "assistant_delta", "item": "live", "text": text])
                    }
                    received += 1
                }
            }
            let deliveryStart = ProcessInfo.processInfo.systemUptime
            let completed = ProbeSupport.waitFor(timeout: 12) { received == 600 }
            print("TRACE delivery scenario=\(scenario), width=\(width), sent=\(sent), received=\(received), deltas=\(fixture.model.revision - revision), seconds=\(ProcessInfo.processInfo.systemUptime - deliveryStart)")
            timer.invalidate()
            continuation.finish()
            task.cancel()
            check("\(scenario) \(width): every asynchronous delta is delivered", completed && fixture.model.revision == revision + 200)
            ProbeSupport.settle(0.1)
            let gap = (pane.endPosition(fixture.model) ?? .nan) - pane.scroll.contentView.bounds.maxY
            print("TRACE continuous scenario=\(scenario), width=\(width), reversals=\(reversals.count), max=\(reversals.max() ?? 0), totalDown=\(reversals.reduce(0, +)), shrink=\(shrinks), frozen=\(frozen), gap=\(gap), reveals=\(reveals)")
            check("\(scenario) \(width): actual message and tail stay measurable", measured == 600 && measuredTails == 600)
            check("\(scenario) \(width): content moves down only when its height shrinks", reversals.reduce(0, +) <= shrinks + 2)
            check("\(scenario) \(width): layout alone never freezes incoming messages", frozen == 0)
            check("\(scenario) \(width): normal output never requests lazy end realization", reveals == 0)
            check("\(scenario) \(width): following ends at the measured latest tail", abs(gap) < 2)
            let beforeJump = fixture.layout.history.viewportOffset(for: fixture.finalID)
            let jumpPaints = pane.paints.count
            fixture.model.jumpToBottom()
            let jumped = ProbeSupport.waitFor(timeout: 1) {
                pane.paints.count > jumpPaints && pane.endPosition(fixture.model).map { abs($0 - pane.scroll.contentView.bounds.maxY) < 2 } == true
            }
            let afterJump = fixture.layout.history.viewportOffset(for: fixture.finalID)
            check("\(scenario) \(width): explicit jump keeps the already followed content in place", jumped && beforeJump != nil && afterJump != nil && abs(afterJump! - beforeJump!) < 2)
            if ProcessInfo.processInfo.environment["TEXO_SHOT"] != nil { pane.draw("continuous-\(scenario)-\(Int(width))") }
        }
        if let path = ProcessInfo.processInfo.environment["TEXO_MOTION_TRACE"] ?? ProcessInfo.processInfo.environment["TEXO_SHOT"].map({ $0 + ".csv" }) {
            try? trace.write(toFile: path, atomically: true, encoding: .utf8)
        }
        return latestRowTransition() && ok
    }

    @MainActor
    private static func latestRowTransition() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok }
        let fixture = Fixture(turns: 40)
        fixture.feed(["type": "assistant_delta", "item": "live", "text": String(repeating: "\n\n选区和阅读位置需要在新增消息后保持。", count: 8)])
        defer { fixture.model.detach() }
        guard let pane = Pane(fixture) else { check("latest row transition exists", false); return false }
        defer { pane.close() }
        func latestProse(in view: NSView) -> AgentProseTextView? {
            if let text = view as? AgentProseTextView, text.string.hasPrefix("末尾标记。") { return text }
            return view.subviews.lazy.compactMap(latestProse).first
        }
        guard let text = latestProse(in: pane.host) else { check("latest native prose exists", false); return false }
        let ready = ProbeSupport.waitFor(timeout: 1) { pane.atBottom(fixture.model) }
        check("transition starts at the measured tail", ready)
        guard ready else { return false }
        TranscriptScrollProbe.userScroll(pane.scroll, to: pane.scroll.contentView.bounds.minY - 80)
        ProbeSupport.settle(0.05)
        let before = fixture.layout.history.viewportOffset(for: fixture.finalID)
        let visible = text.convert(text.bounds, to: pane.scroll.contentView).intersects(pane.scroll.contentView.bounds)
        check("selected latest message is actually visible", visible)
        let selection = NSRange(location: 1, length: 2)
        text.setSelectedRange(selection)
        let oldPaints = pane.paints.count
        fixture.feed(["type": "assistant_message", "item": "next", "text": "下一条回复。"])
        let latestID = UInt64(fixture.seq)
        // The wheel's reading-state repaint can arrive before its transient
        // transcript hold ends. Wait for the actual new row and its layout,
        // rather than treating that unrelated repaint as message delivery.
        let rendered = ProbeSupport.waitFor(timeout: 1) {
            pane.paints.count > oldPaints && fixture.model.snapshots.last?.id == latestID &&
            (pane.scroll as? TranscriptTableScrollView)?.transcript?.hasPendingLayout != true
        }
        ProbeSupport.settle(0.1)
        check("new message moves the latest row into history", rendered && fixture.model.awayFromBottom)
        check("latest to history retains the native text view", latestProse(in: pane.host) === text && text.window != nil)
        check("latest to history retains text selection", text.selectedRange() == selection)
        let after = fixture.layout.history.viewportOffset(for: fixture.finalID)
        print("TRACE latest-to-history before=\(before as Any) after=\(after as Any) anchor=\(fixture.model.viewportAnchor as Any), origin=\(pane.scroll.contentView.bounds.minY)")
        check("latest to history preserves the reading anchor", before != nil && after != nil && abs(after! - before!) < 2)
        fixture.model.jumpToBottom()
        check("new latest message remains reachable", ProbeSupport.waitFor(timeout: 1) {
            guard let end = pane.endPosition(fixture.model) else { return false }
            return abs(end - pane.scroll.contentView.bounds.maxY) < 2 && !fixture.model.awayFromBottom
        })
        pane.draw("latest-to-history")
        return ok
    }

    @MainActor
    static func heldStreamWork() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok }
        func cpu() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        }
        for turns in [40, 400] {
            let fixture = Fixture(turns: turns)
            defer { fixture.model.detach() }
            fixture.feed(["type": "turn_started"])
            guard let pane = Pane(fixture) else { check("work probe transcript exists", false); return false }
            defer { pane.close() }
            let outside = NSScreen.screens.allSatisfy { !pane.window.frame.intersects($0.frame) }
            check("\(turns) turns: work probe stays outside all screens", outside)
            guard outside else { return false }
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: pane.scroll)
            let origin = pane.scroll.contentView.bounds.minY - 100
            TranscriptScrollProbe.userScroll(pane.scroll, to: origin)
            fixture.feed(["type": "assistant_delta", "item": "live", "text": "预热。"])
            ProbeSupport.settle(0.1) // First activity/unseen transitions remain live.
            let frozen = fixture.finalText
            let revision = fixture.model.revision
            let before = pane.paints.count
            let startCPU = cpu()
            let start = CFAbsoluteTimeGetCurrent()
            let rounds = Int(ProcessInfo.processInfo.environment["TEXO_WORK_ROUNDS"] ?? "") ?? 120
            let (events, continuation) = AsyncStream<Int>.makeStream()
            var sent = 0
            let timer = Timer.scheduledTimer(withTimeInterval: 0.008, repeats: true) { timer in
                let finished = MainActor.assumeIsolated {
                    continuation.yield(sent)
                    sent += 1
                    return sent == rounds
                }
                if finished { timer.invalidate(); continuation.finish() }
            }
            var received = 0
            var lowest = origin
            var highest = origin
            let task = Task { @MainActor in
                for await index in events {
                    fixture.feed(["type": "assistant_delta", "item": "live", "text": "输出\(index)。"])
                    let y = origin - 250 * (1 + sin(Double(index) / 12))
                    TranscriptScrollProbe.userScroll(pane.scroll, to: y)
                    lowest = min(lowest, pane.scroll.contentView.bounds.minY)
                    highest = max(highest, pane.scroll.contentView.bounds.minY)
                    received += 1
                }
            }
            let completed = ProbeSupport.waitFor(timeout: Double(rounds) * 0.05 + 2) { received == rounds }
            timer.invalidate()
            continuation.finish()
            task.cancel()
            ProbeSupport.settle(0.04) // Drain deferred updates before counting/cost.
            let cpuMS = (cpu() - startCPU) * 1000
            let bodies = pane.paints.count - before
            print(String(format: "METRIC held-stream messages=%d events=%d bodies=%d processCPU=%.2fms elapsed=%.2fms (off-screen, not FPS)",
                         fixture.model.messages.count, received, bodies, cpuMS, (CFAbsoluteTimeGetCurrent() - start) * 1000))
            check("\(turns) turns: asynchronous output and real clip motion both occur", completed && highest - lowest > 200 && fixture.model.revision == revision + UInt64(rounds))
            check("\(turns) turns: gesture keeps its original content snapshot", fixture.finalText == frozen)
            check("\(turns) turns: buffered deltas do not invalidate the transcript body", bodies <= 2)
            let activityCount = pane.paints.count
            fixture.feed(["type": "model_activity", "phase": "waiting_network"])
            check("\(turns) turns: activity changes still render during the gesture", pane.render(after: activityCount)
                  && fixture.model.activity == .waitingNetwork && fixture.finalText == frozen)
            let beforeRelease = pane.paints.count
            let expectedText = "末尾标记。预热。" + (0..<rounds).map { "输出\($0)。" }.joined()
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: pane.scroll)
            check("\(turns) turns: ending the gesture displays every buffered delta", ProbeSupport.waitFor(timeout: 1) {
                pane.paints.count > beforeRelease && fixture.finalText == expectedText
            })
            fixture.model.jumpTicket += 1
            check("\(turns) turns: explicit jump follows the measured latest tail", ProbeSupport.waitFor(timeout: 1) {
                guard let end = pane.endPosition(fixture.model) else { return false }
                return abs(end - pane.scroll.contentView.bounds.maxY) < 2
                    && !fixture.model.awayFromBottom && !fixture.model.unseen.any
            })
            if ProcessInfo.processInfo.environment["TEXO_SHOT"] != nil {
                ProbeSupport.settle(0.06) // Render the cleared unseen prompt outside timing.
                pane.draw("work-final-\(turns)")
            }
        }
        return ok
    }

    @MainActor
    static func nativeProse() -> Bool {
        let fixture = Fixture(turns: 2)
        defer { fixture.model.detach() }
        let source = "末尾标记。正文 [链接](https://example.com/prose)。\n\n- 项目甲\n- 项目乙\n\n```sh\necho hello\n```\n\n结尾。"
        fixture.feed(["type": "assistant_message", "item": "live", "text": source])
        var opened: [String] = []
        let host = NSHostingView(rootView: AnyView(AgentStreamView(model: fixture.model, layout: fixture.layout)
            .frame(width: 980, height: 1200)
            .preferredColorScheme(.dark)
            .environment(\.openURL, OpenURLAction { url in opened.append(url.absoluteString); return .handled })))
        host.sizingOptions = []
        let window = OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: 980, height: 1200),
                                     styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.orderOut(nil); window.contentView = nil }
        window.contentView = host
        window.setContentSize(NSSize(width: 980, height: 1200))
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderFront(nil)
        func texts(in view: NSView) -> [AgentProseTextView] {
            (view as? AgentProseTextView).map { [$0] } ?? view.subviews.flatMap { texts(in: $0) }
        }
        func target() -> AgentProseTextView? { texts(in: host).first { $0.built.text.string.contains("末尾标记。") } }
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = ok && value }
        check("native prose fixture stays outside all screens", NSScreen.screens.allSatisfy { !window.frame.intersects($0.frame) })
        guard ProbeSupport.waitFor(timeout: 2, { target() != nil }), let first = target() else {
            check("native prose renders", false); return false
        }
        check("native prose renders lists and code through the shared builder", first.built.text.string.contains("•\t项目甲")
              && first.built.decorations.contains { $0.code == "echo hello" })
        ProbeSupport.settle(0.15)
        let range = NSRange(location: 1, length: 2)
        window.makeFirstResponder(first)
        first.setSelectedRange(range)
        print("TRACE native-prose initial range=\(first.selectedRange()) focused=\(window.firstResponder === first)")
        let mixed = source + "\n\n| 甲 | 乙 |\n|---|---|\n| 1 | 2 |"
        fixture.feed(["type": "assistant_message", "item": "live", "text": mixed])
        check("adding a table switches to the component renderer", ProbeSupport.waitFor(timeout: 2) { target() != nil && target() !== first })
        check("component transition retains the unchanged prefix selection", ProbeSupport.waitFor(timeout: 2) { target()?.selectedRange() == range })
        check("component transition retains native keyboard focus", target().map { window.firstResponder === $0 } == true)
        print("TRACE native-prose component range=\(String(describing: target()?.selectedRange())) focused=\(target().map { window.firstResponder === $0 } == true)")
        let component = target()
        fixture.feed(["type": "assistant_message", "item": "live", "text": source])
        check("removing components restores native prose", ProbeSupport.waitFor(timeout: 2) { target() != nil && target() !== component })
        check("returning to native prose retains selection and focus", ProbeSupport.waitFor(timeout: 2) {
            target().map { $0.selectedRange() == range && window.firstResponder === $0 } == true
        })
        let url = URL(string: "https://example.com/prose")!
        if let text = target() { _ = text.textView(text, clickedOnLink: url, at: 0) }
        check("native prose routes links through the pane's OpenURL action", opened == [url.absoluteString])
        return ok
    }

    /// Changing one active tool label exercises the real hosted row, including
    /// native shaping of the preview. Full details remain in the transcript.
    @MainActor
    static func toolPreviewWork() -> Bool {
        let fixture = Fixture(turns: 12)
        defer { fixture.model.detach() }
        guard let pane = Pane(fixture),
              let native = (pane.scroll as? TranscriptTableScrollView)?.transcript else { return false }
        defer { pane.close() }
        let payload = String(repeating: "工具参数 e\u{301} abc/def ", count: 1000)
        var durations: [Double] = []
        var complete = true
        var summary = ""
        for index in 0..<24 {
            summary = "执行 \(index) " + payload + "命令结尾 \(index)"
            let revision = fixture.model.displayRevision
            let configurations = native.configurationCount
            let start = ProcessInfo.processInfo.systemUptime
            fixture.feed(["type": "tool_requested", "call_id": "preview-\(index)", "name": "shell", "summary": summary])
            let deadline = start + 2
            repeat {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
                pane.host.layoutSubtreeIfNeeded()
            } while ProcessInfo.processInfo.systemUptime < deadline
                && (fixture.model.displayRevision == revision || native.configurationCount == configurations || native.hasPendingLayout)
            pane.window.displayIfNeeded()
            CATransaction.flush()
            complete = complete && fixture.model.displayRevision > revision && native.configurationCount > configurations && !native.hasPendingLayout
            durations.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        let sorted = durations.sorted()
        print("METRIC tool-preview " + String(decoding: try! JSONSerialization.data(withJSONObject: [
            "characters": summary.count, "updates": durations.count,
            "p50MS": sorted[sorted.count / 2], "p95MS": sorted[Int(Double(sorted.count - 1) * 0.95)],
            "maxMS": sorted.last!
        ], options: [.sortedKeys]), as: UTF8.self))
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = ok && value }
        check("long-label workload uses production native rows outside every screen", NSScreen.screens.allSatisfy { !pane.window.frame.intersects($0.frame) })
        check("each long-label update completes native content and layout", complete)
        let group = fixture.model.snapshots.compactMap { row -> TranscriptRowSnapshot.ToolGroup? in
            if case .tools(let group) = row.kind { return group }; return nil
        }.last
        check("active group label is bounded before text layout", group?.current.map { $0.count < 260 } == true)
        check("canonical transcript retains the exact long summary", fixture.model.messages.last?.tool?.summary == summary)
        if let group, case .call(let call) = group.entries.last {
            check("long-label snapshot retains exact expandable details", call.detail == summary)
        } else { check("long-label snapshot retains exact expandable details", false) }
        return ok
    }

    /// Per-step input bookkeeping and completed-layout costs, not compositor FPS.
    /// Optional private replay stays outside the source tree and normal gates.
    @MainActor
    static func responsiveness() -> Bool {
        let env = ProcessInfo.processInfo.environment
        let events: [[String: Any]]?
        if let file = env["TEXO_SCROLL_FEEL_EVENTS"] {
            guard let data = try? String(contentsOfFile: file, encoding: .utf8) else { return false }
            events = data.split(separator: "\n").compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            }
            guard events?.isEmpty == false else { return false }
        } else { events = nil }
        let fixture = Fixture(turns: 400, events: events)
        defer { fixture.model.detach() }
        if env["TEXO_SCROLL_FEEL_EXPAND"] == "groups" {
            let groups = fixture.model.snapshots.compactMap { row -> UInt64? in
                if case .tools = row.kind { return row.id }; return nil
            }
            for id in groups { fixture.model.toggleGroup(id) }
        }
        let width = Double(env["TEXO_SCROLL_FEEL_WIDTH"] ?? "") ?? 980
        let trials = Int(env["TEXO_SCROLL_FEEL_TRIALS"] ?? "") ?? 5
        let display = env["TEXO_SCROLL_FEEL_DISPLAY"] == "1"
        let interval = Double(env["TEXO_SCROLL_FEEL_INTERVAL"] ?? "") ?? 0
        guard width.isFinite, width > 0, trials > 0,
              interval.isFinite, interval >= 0, interval <= 0.1 else { return false }
        guard let pane = Pane(fixture, width: width),
              NSScreen.screens.allSatisfy({ !pane.window.frame.intersects($0.frame) }) else { return false }
        defer { pane.close() }
        guard let controller = pane.layout.history.controller else { return false }
        let scroll = pane.scroll
        if env["TEXO_SCROLL_FEEL_LIVE"] == "1" {
            return liveResponsiveness(pane: pane, fixture: fixture)
        }
        var rows: [[String: Any]] = []
        func percentile(_ values: [Double], _ p: Double) -> Double {
            values.sorted()[min(values.count - 1, Int(Double(values.count - 1) * p))]
        }
        for trial in 0..<trials {
            TranscriptScrollInput.shared.deliver(.gestureBegan, to: scroll)
            let initial = max(0, scroll.contentView.documentRect.height - scroll.contentView.bounds.height)
            TranscriptScrollProbe.userScroll(scroll, to: max(0, initial - 200))
            ProbeSupport.settle(0.1)
            var dispatch: [Double] = []
            var layout: [Double] = []
            var total: [Double] = []
            var turns: [Double] = []
            var displayTimes: [Double] = []
            let before = pane.paints.count
            let native = (scroll as? TranscriptTableScrollView)?.transcript
            let transactions = native?.transactionCount ?? 0
            let measurements = native?.measurementCount ?? 0
            let configurations = native?.configurationCount ?? 0
            var unexpectedMotion = 0
            let startY = scroll.contentView.bounds.minY
            let startDocument = scroll.contentView.documentRect.height
            let startAnchor = pane.layout.history.captureAnchor()?.id ?? 0
            for tick in 0..<180 {
                let limit = max(0, scroll.contentView.documentRect.maxY - scroll.contentView.bounds.height)
                let delta: CGFloat = tick < 90 ? -80 : 80
                let requested = min(limit, max(0, scroll.contentView.bounds.minY + delta))
                let start = ProcessInfo.processInfo.systemUptime
                TranscriptScrollInput.shared.deliver(.gestureChanged, to: scroll)
                TranscriptScrollProbe.nativeScroll(scroll, to: requested)
                NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
                let handled = ProcessInfo.processInfo.systemUptime
                let nativeY = scroll.contentView.bounds.minY
                pane.host.layoutSubtreeIfNeeded()
                let laidOut = ProcessInfo.processInfo.systemUptime
                if display {
                    pane.window.displayIfNeeded()
                    CATransaction.flush()
                }
                let committed = ProcessInfo.processInfo.systemUptime
                dispatch.append((handled - start) * 1000)
                layout.append((laidOut - handled) * 1000)
                displayTimes.append((committed - laidOut) * 1000)
                total.append((committed - start) * 1000)
                if abs(scroll.contentView.bounds.minY - nativeY) > 0.5 { unexpectedMotion += 1 }
                if interval > 0 {
                    let deadline = start + interval
                    while ProcessInfo.processInfo.systemUptime < deadline {
                        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(max(0, deadline - ProcessInfo.processInfo.systemUptime)))
                    }
                } else {
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.008))
                }
                turns.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                guard controller.interactionState != .idle else { return false }
            }
            let row: [String: Any] = ["trial": trial, "messages": fixture.model.messages.count,
                "width": width, "events": total.count, "bodyUpdates": pane.paints.count - before,
                "transactions": (native?.transactionCount ?? 0) - transactions,
                "measurements": (native?.measurementCount ?? 0) - measurements,
                "configurations": (native?.configurationCount ?? 0) - configurations,
                "residentContents": native?.cachedContentCount ?? 0,
                "residentHeight": native?.cachedContentHeight ?? 0,
                "startY": startY, "startDocument": startDocument, "startAnchor": startAnchor,
                "endAnchor": pane.layout.history.captureAnchor()?.id ?? 0,
                "dispatchP50MS": percentile(dispatch, 0.5), "dispatchP95MS": percentile(dispatch, 0.95),
                "layoutP95MS": percentile(layout, 0.95), "totalP95MS": percentile(total, 0.95),
                "displayP95MS": percentile(displayTimes, 0.95),
                "displayCommit": display, "intervalMS": interval * 1000,
                "totalMaxMS": total.max()!, "over8MS": total.filter { $0 > 8 }.count,
                "turnP95MS": percentile(turns, 0.95), "turnMaxMS": turns.max()!,
                "layoutMotion": unexpectedMotion]
            rows.append(row)
            print("METRIC responsiveness " + String(decoding: try! JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), as: UTF8.self))
            TranscriptScrollInput.shared.deliver(.gestureEnded, to: scroll)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            guard ProbeSupport.waitFor(timeout: 2, { controller.interactionState == .idle }) else { return false }
        }
        if let path = env["TEXO_SCROLL_FEEL_REPORT"] {
            do {
                try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
                    .write(to: URL(fileURLWithPath: path), options: .atomic)
            } catch { print("FAIL responsiveness could not write numeric report"); return false }
        }
        print("PASS responsiveness uses production transcript outside all screens; metrics are not FPS")
        return true
    }

    /// Opt-in observation of actual wheel input in an isolated visible window.
    /// Does not synthesize input or advance the clip; a run without input fails.
    @MainActor
    private static func liveResponsiveness(pane: Pane, fixture: Fixture) -> Bool {
        guard let screen = NSScreen.main else { return false }
        let seconds = Double(ProcessInfo.processInfo.environment["TEXO_SCROLL_FEEL_SECONDS"] ?? "") ?? 40
        guard seconds.isFinite, seconds >= 5, seconds <= 120 else { return false }
        let frame = screen.visibleFrame
        pane.window.setFrameOrigin(NSPoint(x: frame.midX - pane.window.frame.width / 2,
                                          y: frame.midY - pane.window.frame.height / 2))
        pane.window.title = "texo 滚动诊断（隔离数据）"
        pane.window.level = .floating
        pane.window.makeKeyAndOrderFront(nil)
        let meter = LiveScrollMeter(scroll: pane.scroll)
        let link = pane.host.displayLink(target: meter, selector: #selector(LiveScrollMeter.tick(_:)))
        link.add(to: .main, forMode: .common)
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            if event.window === pane.window { meter.input() }
            return event
        }
        print("READY live-scroll: scroll the isolated window for \(Int(seconds)) seconds")
        let timer = Timer(timeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated {
                NSApp.stop(nil)
                if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero,
                    modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                    NSApp.postEvent(event, atStart: true)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        NSApp.run()
        timer.invalidate()
        link.invalidate()
        if let monitor { NSEvent.removeMonitor(monitor) }
        var report = meter.report(refresh: screen.maximumFramesPerSecond)
        if let native = (pane.scroll as? TranscriptTableScrollView)?.transcript {
            report["configurations"] = native.configurationCount
            report["transactions"] = native.transactionCount
            report["residentContents"] = native.cachedContentCount
        }
        print("live-scroll input: \(meter.events) events, \(meter.travel) points")
        print("METRIC live-scroll " + String(decoding: try! JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
        if let path = ProcessInfo.processInfo.environment["TEXO_SCROLL_FEEL_REPORT"] {
            try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                .write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        return meter.events > 10 && meter.travel > 500
    }

    @MainActor
    private final class LiveScrollMeter: NSObject {
        let scroll: NSScrollView
        private var lastTime: TimeInterval?
        private var lastY: CGFloat
        private var lastInput: TimeInterval = -.infinity
        private var intervals: [Double] = []
        private(set) var events = 0
        private(set) var travel: CGFloat = 0
        private var occludedFrames = 0
        init(scroll: NSScrollView) { self.scroll = scroll; lastY = scroll.contentView.bounds.minY }
        func input() { events += 1; lastInput = ProcessInfo.processInfo.systemUptime }
        @objc func tick(_ link: CADisplayLink) {
            let now = ProcessInfo.processInfo.systemUptime
            let y = scroll.contentView.bounds.minY
            defer { lastTime = now; lastY = y }
            guard now - lastInput < 0.15, let lastTime else { return }
            if scroll.window?.occlusionState.contains(.visible) != true { occludedFrames += 1; return }
            travel += abs(y - lastY)
            intervals.append((now - lastTime) * 1000)
        }
        func report(refresh: Int) -> [String: Any] {
            let sorted = intervals.sorted()
            let maximum: Double = sorted.last ?? 0
            return ["wheelEvents": events, "travel": Double(travel), "frames": sorted.count,
                    "occludedFrames": occludedFrames, "maximumHz": refresh,
                    "callbackP50MS": sorted.isEmpty ? 0 : sorted[sorted.count / 2],
                    "callbackP95MS": sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))],
                    "callbackMaxMS": maximum,
                    "intervalsMS": intervals]
        }
    }

    /// Long, variable-height image history followed by the real ViewModel jump
    /// action. Never sends system input or opens a visible window.
    @MainActor
    static func imageBottom() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-image-bottom-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var files: [URL] = []
        for (index, size) in [NSSize(width: 1200, height: 800), NSSize(width: 360, height: 1800), NSSize(width: 1400, height: 180)].enumerated() {
            let image = NSImage(size: size)
            image.lockFocus()
            NSColor.systemTeal.setFill()
            NSRect(origin: .zero, size: size).fill()
            image.unlockFocus()
            let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
            let file = root.appendingPathComponent("sample-\(index).png")
            try! rep.representation(using: .png, properties: [:])!.write(to: file)
            files.append(file)
        }
        var csv = "kind,width,trial,tick,origin,document,end,gap,visible,interaction\n"
        let replay = ProcessInfo.processInfo.environment["TEXO_IMAGE_SCROLL_EVENTS"]
        for kind in replay == nil ? ["attachment", "markdown", "tool"] : ["replay"] {
            for width: CGFloat in [480, 980] {
                var events: [[String: Any]] = []
                for index in 0..<100 {
                    let file = files[index % files.count]
                    let hasImage = index % 4 == 0
                    var user: [String: Any] = ["type": "user_message", "text": "检查第 \(index) 张图片附近的滚动。"]
                    let reference: [String: Any] = ["id": file.lastPathComponent, "name": file.lastPathComponent, "mime": "image/png", "path": file.path]
                    if hasImage, kind == "attachment" { user["images"] = [reference] }
                    events.append(user)
                    var text = "这一段是可见正文 \(index)。\n\n" + String(repeating: "图片加载会改变真实行高。", count: index % 9 + 1)
                    if hasImage, kind == "markdown" {
                        let path = index.isMultiple(of: 12) ? root.appendingPathComponent("missing-\(index).png").path : file.path
                        text += "\n\n![图片](<\(path)>)"
                    }
                    events.append(["type": "assistant_message", "item": "image-history-\(index)", "text": text])
                    if hasImage, kind == "tool" {
                        events.append(["type": "tool_requested", "call_id": "image-\(index)", "name": "screenshot", "summary": "生成图片"])
                        events.append(["type": "tool_completed", "call_id": "image-\(index)", "success": true, "images": [reference]])
                    }
                }
                if let replay {
                    events = try! String(contentsOfFile: replay, encoding: .utf8).split(separator: "\n").compactMap {
                        try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
                    }
                }
                let fixture = Fixture(events: events)
                defer { fixture.model.detach() }
                let directory = AgentAttachmentService.directory(session: fixture.model.sessionID)
                try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                for file in files { try! FileManager.default.copyItem(at: file, to: directory.appendingPathComponent(file.lastPathComponent)) }
                if let source = ProcessInfo.processInfo.environment["TEXO_IMAGE_SCROLL_ATTACHMENTS"] {
                    for ref in fixture.model.messages.flatMap(\.images) where !ref.id.contains("/") {
                        let destination = directory.appendingPathComponent(ref.id)
                        if !FileManager.default.fileExists(atPath: destination.path) {
                            try? FileManager.default.copyItem(at: URL(fileURLWithPath: source).appendingPathComponent(ref.id), to: destination)
                        }
                    }
                }
                guard let pane = Pane(fixture, width: width) else { check("image history creates a native scroll view", false); return false }
                defer { pane.close() }
                check("\(kind)/\(width): image jump stays outside all screens", NSScreen.screens.allSatisfy { !pane.window.frame.intersects($0.frame) })
                check("\(kind)/\(width): initial image tail is visible", ProbeSupport.waitFor(timeout: 2) { pane.atBottom(fixture.model) })
                func visibleProse(_ view: NSView) -> Int {
                    if let prose = view as? AgentProseTextView, prose.window != nil,
                       prose.convert(prose.bounds, to: pane.scroll.contentView).intersects(pane.scroll.contentView.bounds) { return 1 }
                    return view.subviews.reduce(0) { $0 + visibleProse($1) }
                }
                for trial in 0..<4 {
                    let document = pane.scroll.contentView.documentRect
                    NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: pane.scroll)
                    TranscriptScrollProbe.userScroll(pane.scroll, to: document.minY + (trial == 1 ? document.height / 2 : 0))
                    if trial == 0 {
                        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: pane.scroll)
                        ProbeSupport.settle(0.1)
                    } else if trial == 2 {
                        TranscriptScrollInput.shared.deliver(.momentumBegan, to: pane.scroll)
                    } else if trial == 3 {
                        TranscriptScrollInput.shared.deliver(.momentumBegan, to: pane.scroll)
                        TranscriptScrollProbe.nativeScroll(pane.scroll, to: document.minY - 45)
                    }
                    check("\(kind)/\(width)/\(trial): reading first leaves the tail", fixture.model.awayFromBottom)
                    fixture.model.jumpToBottom()
                    if trial > 0 {
                        fixture.feed(["type": "assistant_delta", "item": "live", "text": "\n\n![跳底时才出现的图片](<\(files[trial % files.count].path)>)\n\n图片之后仍然必须可见的末尾正文。"])
                    }
                    var blankTicks = 0
                    var aligned = false
                    var arrived = false
                    var unstableTicks = 0
                    for tick in 0..<40 {
                        if tick == 4, trial > 0 {
                            if trial == 3 { TranscriptScrollProbe.nativeScroll(pane.scroll, to: pane.scroll.contentView.documentRect.minY) }
                            TranscriptScrollInput.shared.deliver(trial == 1 ? .gestureEnded : .momentumEnded, to: pane.scroll)
                            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: pane.scroll)
                        }
                        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                        let bounds = pane.scroll.contentView.bounds
                        let end = pane.endPosition(fixture.model) ?? .nan
                        let visible = pane.scroll.documentView.map(visibleProse) ?? 0
                        if tick >= 10, visible == 0 { blankTicks += 1 }
                        aligned = end.isFinite && abs(end - bounds.maxY) < 2
                        if arrived, !aligned { unstableTicks += 1 }
                        if tick >= 4, aligned, pane.layout.history.controller?.interactionState == .idle { arrived = true }
                        csv += "\(kind),\(width),\(trial),\(tick),\(bounds.minY),\(pane.scroll.contentView.documentRect.maxY),\(end),\(end - bounds.maxY),\(visible),\(String(describing: pane.layout.history.controller?.interactionState))\n"
                    }
                    check("\(kind)/\(width)/\(trial): explicit jump reaches the actual image tail", aligned)
                    check("\(kind)/\(width)/\(trial): every sample after arrival stays at the image tail", arrived && unstableTicks == 0)
                    check("\(kind)/\(width)/\(trial): image jump keeps visible prose mounted", blankTicks == 0)
                    check("\(kind)/\(width)/\(trial): image jump releases native ownership", pane.layout.history.controller?.interactionState == .idle)
                    if ProcessInfo.processInfo.environment["TEXO_SHOT"] != nil { pane.draw("image-\(kind)-\(Int(width))-\(trial)") }
                }
            }
        }
        if let path = ProcessInfo.processInfo.environment["TEXO_MOTION_TRACE"] { try? csv.write(toFile: path, atomically: true, encoding: .utf8) }
        return ok
    }

    @MainActor
    static func streamCost() -> Bool {
        var ok = true
        for turns in [40, 150, 400] {
            let fixture = Fixture(turns: turns)
            defer { fixture.model.detach() }
            guard let pane = Pane(fixture) else { print("FAIL stream layout exists"); return false }
            defer { pane.close() }
            guard ProbeSupport.waitFor(timeout: 1, {
                pane.tailHeight(fixture) != nil && pane.atBottom(fixture.model)
            }) else { print("FAIL initial stream tail is measured and visible"); return false }
            var costs: [Double] = []
            var delivered = 0
            var followed = 0
            for i in 0..<30 {
                let before = pane.paints.count
                // Compare measured content height independently of the document origin.
                let previousHeight = pane.tailHeight(fixture)
                let start = CFAbsoluteTimeGetCurrent()
                for _ in 0..<3 {
                    fixture.feed(["type": "assistant_delta", "item": "live", "text": "\n\n第 \(i) 次 **流式** 更新，正文继续增长。"])
                }
                if pane.render(after: before) { delivered += 1 }
                if pane.updatedTail(after: previousHeight, fixture: fixture) { followed += 1 }
                else { print("TRACE stream batch=\(i), previous height=\(previousHeight as Any), current height=\(pane.tailHeight(fixture) as Any), atBottom=\(pane.atBottom(fixture.model)), revisions=\(fixture.model.displayRevision)/\(fixture.model.revision)") }
                costs.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
            }
            let sorted = costs.sorted()
            let p95 = sorted[Int(Double(sorted.count) * 0.95)]
            let pass = delivered == 30 && followed == 30 && p95 < 100
            print(String(format: "\(pass ? "PASS" : "FAIL") %d messages: completed off-screen stream layouts %d/30, followed %d/30, latency median %.2fms p95 %.2fms (not compositor FPS)", fixture.model.messages.count, delivered, followed, sorted[sorted.count / 2], p95))
            ok = pass && ok
        }
        return ok
    }
}
