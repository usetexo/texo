import AppKit
import CEFBridge
import TexoCore
import SwiftUI

/// Repeated representable updates may carry identical immutable row inputs.
/// Stable local section controls retain their hosting views; real input changes still refresh them.
enum SidebarUpdateWorkProbe {
    /// CEF/list integration without creating, ordering or activating a window.
    @MainActor static func cefScrollPriority() -> Bool {
        let root = ProbeSupport.claimProbeRoot("sidebarcef")
        defer { ProbeSupport.releaseProbeRoot(root) }
        WebEngine.bootstrap(rootCache: root.appendingPathComponent("chromium").path)
        guard WebEngine.current == .chromium else { print("FAIL CEF runtime unavailable"); return false }
        var ok = true
        func check(_ value: Bool, _ label: String) { print("\(value ? "PASS" : "FAIL") \(label)"); ok = value && ok }
        check(CTXChromium.probeMessagePumpCoalescing(), "real CEF pump coalesces immediate work")
        check(CTXChromium.probeTranscriptScrollDeferral(), "real CEF pump defers work until the last native gesture ends")
        let model = WorkspaceModel()
        defer { model.stop() }
        let first = NativeSidebarList.Coordinator(model: model, window: WindowState())
        let second = NativeSidebarList.Coordinator(model: model, window: WindowState())
        defer { first.stop(); second.stop() }
        func count() -> Int { CTXChromium.messagePumpMetrics()["deferred"]?.intValue ?? -1 }
        func start(_ list: NativeSidebarList.Coordinator) {
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: list.scroll)
        }
        func end(_ list: NativeSidebarList.Coordinator) {
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: list.scroll)
        }
        check(count() == 0, "fixture begins with no active native gesture")
        start(first); start(first)
        check(count() == 1, "duplicate sidebar start does not acquire the pump twice")
        start(second)
        check(count() == 2, "two independently scrolling sidebars retain their own acquisition")
        end(first); end(first)
        check(count() == 1, "one sidebar ending cannot resume CEF while the other scrolls")
        second.stop()
        check(count() == 0, "tearing down an active sidebar releases its CEF acquisition")
        second.stop()
        check(count() == 0, "duplicate teardown cannot underflow the CEF acquisition")
        start(first); end(first)
        check(count() == 0 && CTXChromium.probeTranscriptScrollDeferral(), "CEF scheduling remains usable after subsequent gestures")
        check(NSApp.windows.allSatisfy { !$0.isVisible }, "integration check creates no visible windows")
        return ok
    }

    @MainActor static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("sidebarupdatework")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = true
        func check(_ value: Bool, _ label: String) { print("\(value ? "PASS" : "FAIL") \(label)"); ok = value && ok }
        let model = WorkspaceModel()
        defer { model.stop() }
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        let sessions = (0..<540).compactMap { i -> Session? in
            var session = ProbeSupport.fakeSession(id: "updates-\(i)", socket: "/tmp/sidebar-updates-\(i)", pid: 0,
                kind: .codex, title: "Session \(i)", agent: i < 3 ? ("codex", "/tmp") : nil)
            if i == 2 { session?.origin = RemoteOrigin(name: "remote", socket: "/tmp/probe-remote") }
            return session
        }
        guard sessions.count == 540 else { return false }
        model.workspaces = Workspaces(list: [Workspace(id: "updates", name: "Updates", members: Set(sessions.map(\.id)))])
        model.ingestForProbe(sessions)
        check(ProbeSupport.flushWorkspaceWrites(model, timeout: 20),
              "existing sidebar inventory is durable before measuring notifications")
        let host = NSHostingView(rootView: SidebarList(model: model).preferredColorScheme(.dark))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 600)
        let window = ProbeSupport.OffscreenWindow(contentRect: host.frame.offsetBy(dx: -10000, dy: -10000),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil) }
        ProbeSupport.settle(0.5)
        guard let table = descendants(host).compactMap({ $0 as? NSTableView }).first else { return false }
        if SidebarNativeList.enabled {
            guard let list = table.delegate as? SidebarNativeListCoordinator else {
                check(false, "production AppKit sidebar is mounted"); return false
            }
            return nativeUpdates(list, window: window) && ok
        }

        // Keep the hosted implementation's controlled comparisons intact.
        guard let list = table.delegate as? NativeSidebarList.Coordinator,
              let snapshot = list.snapshot, let original = list.content else { return false }
        check(snapshot.entries.count >= 540, "work fixture contains the production long sidebar")
        list.move(to: 200); host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.1)
        _ = list.tableView(table, viewFor: table.tableColumns[0], row: snapshot.entries.count)
        if let row = list.index(of: "temporary-section") { _ = list.tableView(table, viewFor: table.tableColumns[0], row: row) }
        var sectionBuilds = 0
        var temporaryBuilds = 0
        let content: (SidebarListSnapshot.Entry?) -> AnyView = { entry in
            if entry == nil { sectionBuilds += 1 }
            if case .temporaryHeader = entry { temporaryBuilds += 1 }
            return original(entry)
        }
        let environment = list.environment
        let indexes = list.indices
        let retained = list.cells.mapValues(ObjectIdentifier.init)
        let offset = list.scroll.contentView.bounds.minY
        let structures = list.structuralUpdateCount
        var times: [Double] = []
        for _ in 0..<120 {
            let start = ProcessInfo.processInfo.systemUptime
            list.update(snapshot, environment: environment, content: content)
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        let optimized = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_SKIP_UNCHANGED"] != "0"
        check(list.structuralUpdateCount - structures == (optimized ? 0 : 120),
              optimized ? "unchanged snapshots avoid full structural passes" : "control exercises all structural passes")
        let reuseChrome = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_REUSE_CHROME"] != "0"
        let unchangedBuilds = reuseChrome ? 0 : 120
        check(sectionBuilds == unchangedBuilds, "unchanged footer work matches the controlled reuse mode")
        check(list.index(of: "temporary-section") != nil && temporaryBuilds == unchangedBuilds,
              "unchanged temporary-section work matches the controlled reuse mode")
        check(list.indices == indexes && list.cells.mapValues(ObjectIdentifier.init) == retained,
              "unchanged snapshots retain row indexes and native cells")
        check(list.scroll.contentView.bounds.minY == offset, "unchanged snapshots preserve the reading offset")
        let sorted = times.sorted()
        print("METRIC sidebarupdatework " + String(decoding: try! JSONSerialization.data(withJSONObject: [
            "rows": snapshot.entries.count, "updates": times.count,
            "structuralPasses": list.structuralUpdateCount - structures,
            "footerBuilds": sectionBuilds, "temporaryBuilds": temporaryBuilds,
            "p50MS": sorted[sorted.count / 2], "p95MS": sorted[Int(Double(sorted.count - 1) * 0.95)],
            "totalMS": times.reduce(0, +)]), as: UTF8.self))
        list.update(snapshot, environment: environment, temporaryTargeted: true, content: content)
        check(temporaryBuilds == unchangedBuilds + 1 && sectionBuilds == (reuseChrome ? 0 : 121), "drag target changes refresh only the temporary section")
        list.update(snapshot, environment: environment, temporaryTargeted: false, content: content)
        check(temporaryBuilds == unchangedBuilds + 2 && sectionBuilds == (reuseChrome ? 0 : 122), "leaving the drag target restores section content")
        var section = snapshot; section.sectionRevision &+= 1
        list.update(section, environment: environment, content: content)
        check(temporaryBuilds == unchangedBuilds + 3 && sectionBuilds == (reuseChrome ? 0 : 123), "external section inputs refresh only their hosting content")
        let priorRevision = list.contentRevision
        var light = environment; light.colorScheme = .light
        list.update(snapshot, environment: light, content: original)
        check(list.contentRevision == priorRevision + 1 && list.environment.colorScheme == .light,
              "theme changes still invalidate retained row content")
        list.update(snapshot, environment: environment, content: original)
        list.scroll.setFrameSize(NSSize(width: 230, height: 600)); list.scroll.tile()
        check(list.width == list.scroll.contentView.bounds.width && list.width == 230
              && list.cells.values.allSatisfy { $0.configuredWidth == 230 },
              "narrowing sidebar viewport updates rows immediately without a snapshot update")
        list.scroll.setFrameSize(NSSize(width: 370, height: 600)); list.scroll.tile()
        check(list.width == list.scroll.contentView.bounds.width && list.width > 300
              && list.cells.values.allSatisfy { $0.configuredWidth == list.width },
              "widening sidebar viewport updates rows immediately without a snapshot update")
        list.update(snapshot, environment: environment, content: original)
        check(list.width == list.scroll.contentView.bounds.width && list.width > 300
              && list.cells.values.allSatisfy { $0.configuredWidth == list.width },
              "unchanged snapshots still propagate viewport width changes")
        let target = snapshot.entries[400].id
        let targeted = SidebarListSnapshot(workspaceID: snapshot.workspaceID, rows: snapshot.rows,
            entries: snapshot.entries, placed: snapshot.placed, hasTemporaryRows: snapshot.hasTemporaryRows,
            scrollTarget: target)
        let beforeTarget = list.structuralUpdateCount
        list.update(targeted, environment: environment, content: original)
        list.update(targeted, environment: environment, content: original)
        check(list.structuralUpdateCount == beforeTarget + 2, "explicit scroll requests bypass the unchanged-snapshot path")
        check(ProbeSupport.waitFor(timeout: 2) {
            guard let row = list.index(of: target) else { return false }
            return abs(list.scroll.contentView.bounds.minY - (table.rect(ofRow: row).midY - list.scroll.contentView.bounds.height / 2)) < 1
        }, "repeated explicit requests still reveal the requested row")
        let beforeMutation = list.structuralUpdateCount
        model.updateLayout { $0.addFolder(name: "Inserted", id: "inserted") }
        check(ProbeSupport.waitFor(timeout: 2) { list.index(of: "f:inserted") != nil },
              "new rows invalidate the unchanged-snapshot path")
        check(list.structuralUpdateCount > beforeMutation, "changed snapshots perform structural reconciliation")
        ok = scrollOwnership(model, list: list, content: original) && ok
        check(ProbeSupport.flushWorkspaceWrites(model, timeout: 20),
              "sidebar structural edits finish durable persistence before teardown")
        return ok
    }

    @MainActor private static func nativeUpdates(_ list: SidebarNativeListCoordinator, window: NSWindow) -> Bool {
        var ok = true
        func check(_ value: Bool, _ label: String) { print("\(value ? "PASS" : "FAIL") \(label)"); ok = value && ok }
        let model = list.model, table = list.table, clip = list.scroll.contentView
        guard let snapshot = list.snapshot, list.items.count >= 541 else {
            check(false, "production sidebar contains 540 sessions and a footer"); return false
        }
        func index(_ id: String) -> Int? { list.items.firstIndex { $0.id == id } }
        func cell(_ row: Int) -> SidebarNativeRowView? {
            table.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarNativeRowView
        }
        func visible() -> [SidebarNativeRowView] {
            guard let rows = Range(table.rows(in: table.visibleRect)) else { return [] }
            return rows.compactMap(cell)
        }
        let ids = list.items.map(\.id)
        check(snapshot.rows.count == 540 && ids.last == "sidebar-footer", "540 sessions and the tail are mounted")
        check(ids == snapshot.rows.map(\.id) + ["sidebar-footer"] && table.numberOfRows == ids.count,
              "the sorting boundary does not add a visible section")
        // Mount the real drop target, not a detached view created by the delegate.
        list.move(to: table.frame.height)
        table.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.1)
        guard let footer = cell(ids.count - 1), let neighbor = cell(ids.count - 2) else { return false }
        let cells = visible(), builds = cells.map(\.buildCount)
        check(cells.last === footer && footer.rowID == "sidebar-footer", "the footer is visible at the tail")
        let offset = clip.bounds.minY, structures = list.structuralUpdateCount
        let configurations = list.configurationCount, transactions = table.heightTransactionCount
        var times: [Double] = []
        for _ in 0..<120 {
            let start = ProcessInfo.processInfo.systemUptime
            list.update(snapshot)
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        check(list.structuralUpdateCount == structures, "unchanged snapshots avoid structural work")
        check(list.configurationCount == configurations && cells.map(\.buildCount) == builds,
              "unchanged sessions and footer avoid configuration and drawing-plan rebuilds")
        check(list.items.map(\.id) == ids && visible().map(ObjectIdentifier.init) == cells.map(ObjectIdentifier.init),
              "unchanged snapshots retain row order and native cells")
        check(table.heightTransactionCount == transactions, "unchanged snapshots skip height updates")
        check(offset > 0 && clip.bounds.minY == offset, "unchanged snapshots preserve the reading offset")
        let sorted = times.sorted()
        print("METRIC sidebarupdatework " + String(decoding: try! JSONSerialization.data(withJSONObject: [
            "rows": ids.count, "updates": times.count, "structuralPasses": list.structuralUpdateCount - structures,
            "configurations": list.configurationCount - configurations, "p50MS": sorted[sorted.count / 2],
            "p95MS": sorted[Int(Double(sorted.count - 1) * 0.95)], "totalMS": times.reduce(0, +)]), as: UTF8.self))

        let footerBuilds = footer.buildCount, neighborBuilds = neighbor.buildCount
        list.setTailTargeted(true); list.setTailTargeted(true)
        check(footer.extras.tailTargeted && footer.buildCount == footerBuilds + 1 && neighbor.buildCount == neighborBuilds,
              "entering the tail target refreshes only the footer once")
        list.setTailTargeted(false)
        check(!footer.extras.tailTargeted && footer.buildCount == footerBuilds + 2 && neighbor.buildCount == neighborBuilds,
              "leaving the tail target restores the footer")
        list.showDrop(.before, on: neighbor.rowID)
        check(neighbor.extras.dropSlot == .before && neighbor.buildCount == neighborBuilds + 1
              && footer.buildCount == footerBuilds + 2, "row drop feedback updates only the target")
        list.clearDrop(rowID: neighbor.rowID)
        check(neighbor.extras.dropSlot == nil && neighbor.buildCount == neighborBuilds + 2, "drop feedback clears")

        table.appearance = NSAppearance(named: .darkAqua)
        guard let dark = Bitmap(view: neighbor) else { return false }
        table.appearance = NSAppearance(named: .aqua)
        guard let light = Bitmap(view: neighbor) else { return false }
        check(cell(ids.count - 2) === neighbor && !dark.sameContent(as: light),
              "theme changes repaint the retained row")
        table.appearance = nil
        func fits(_ width: CGFloat) -> Bool {
            window.contentView?.layoutSubtreeIfNeeded()
            let rows = visible()
            return list.scroll.frame.width == width && table.frame.width == clip.bounds.width
                && !rows.isEmpty && rows.allSatisfy { $0.bounds.width == clip.bounds.width }
        }
        for width: CGFloat in [230, 370] {
            window.setContentSize(NSSize(width: width, height: 600))
            check(fits(width), "viewport resize immediately propagates to rows at \(width) pt")
        }
        list.update(snapshot)
        check(fits(370), "unchanged updates preserve viewport width")

        guard case let .row(targetRow) = neighbor.item, case var .session(changed) = targetRow.row.node else { return false }
        changed.title = "Updated title"
        let beforeTitle = list.configurationCount, footerBeforeTitle = footer.buildCount
        model.updateForProbe(changed)
        check(ProbeSupport.waitFor(timeout: 2) { neighbor.accessibilityLabel() == changed.title }
              && list.configurationCount == beforeTitle + 1 && footer.buildCount == footerBeforeTitle,
              "a changed session refreshes only its retained row")

        func navigate() -> Bool {
            guard let current = list.snapshot, current.entries.indices.contains(400) else { return false }
            let target = current.entries[400].id
            guard let row = index(target) else { return false }
            let writes = list.positionWriteCount
            list.update(SidebarListSnapshot(workspaceID: current.workspaceID, rows: current.rows,
                entries: current.entries, placed: current.placed, hasTemporaryRows: current.hasTemporaryRows,
                scrollTarget: target, entriesRevision: current.entriesRevision))
            return ProbeSupport.waitFor(timeout: 2) {
                list.positionWriteCount == writes + 1 && abs(clip.bounds.midY - table.rect(ofRow: row).midY) < 1
            }
        }
        check(navigate(), "explicit request centers the requested row")
        list.move(to: 200)
        check(navigate(), "a repeated explicit request executes again")
        check(list.structuralUpdateCount == structures, "navigation preserves the row index")
        model.updateLayout { $0.addFolder(name: "Inserted", id: "inserted") }
        check(ProbeSupport.waitFor(timeout: 2) { index("f:inserted") != nil }, "new rows invalidate the unchanged snapshot")
        check(list.structuralUpdateCount > structures, "changed snapshots perform structural reconciliation")

        let center = NotificationCenter.default
        list.move(to: 300); ProbeSupport.settle(0.1)
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: list.scroll)
        check(list.nativeScrolling, "native live scroll owns the sidebar viewport")
        let beforeInsert = list.positionWriteCount
        model.updateLayout { $0.addFolder(name: "Live insert", id: "live-scroll-insert") }
        check(ProbeSupport.waitFor(timeout: 2) { index("f:live-scroll-insert") != nil },
              "sidebar mutations commit during native scrolling")
        check(list.positionWriteCount == beforeInsert, "live insertion does not overwrite the reading position")
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: NSScrollView())
        check(list.nativeScrolling, "another scroll view cannot release sidebar ownership")
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: list.scroll)

        // Queue a real note above the viewport, then begin scrolling before the
        // coalesced snapshot commits. The extra line must not move the clip.
        guard let row = list.items.firstIndex(where: { $0.id.hasPrefix("s:") }),
              case let .row(item) = list.items[row], case let .session(session) = item.row.node else { return false }
        let beforeHeight = list.positionWriteCount, heights = table.heightTransactionCount
        let prior = table.rect(ofRow: row)
        check(prior.maxY < clip.bounds.minY, "note fixture is above the reading anchor")
        model.setNote("Queued note", for: session.id)
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: list.scroll)
        check(ProbeSupport.waitFor(timeout: 2) { table.heightTransactionCount > heights },
              "queued row-height updates commit after native input begins")
        check(list.positionWriteCount == beforeHeight, "queued height updates do not overwrite native scrolling")
        check(abs(table.rect(ofRow: row).height - prior.height - SidebarNativeMetrics.note) < 0.5,
              "the native table receives the extra note line")
        check(navigate(), "explicit navigation still executes during native scrolling")
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: list.scroll)
        check(!list.nativeScrolling, "native scroll completion releases sidebar ownership")
        model.setNote(nil, for: session.id)
        check(ProbeSupport.waitFor(timeout: 2) { table.rect(ofRow: row).height == prior.height },
              "clearing a note restores the original height")
        let beforeRemove = list.positionWriteCount
        let anchor = table.row(at: clip.bounds.origin)
        guard list.items.indices.contains(anchor) else { return false }
        let savedID = list.items[anchor].id, inset = clip.bounds.minY - table.rect(ofRow: anchor).minY
        model.removeFolder("live-scroll-insert")
        check(ProbeSupport.waitFor(timeout: 2) { index("f:live-scroll-insert") == nil }, "idle mutations commit")
        guard let restored = index(savedID) else { return false }
        check(list.positionWriteCount > beforeRemove && abs(clip.bounds.minY - table.rect(ofRow: restored).minY - inset) < 1,
              "idle mutations retain reading-position compensation")
        check(ProbeSupport.flushWorkspaceWrites(model, timeout: 20), "sidebar edits are durable before teardown")
        return ok
    }

    @MainActor private static func scrollOwnership(_ model: WorkspaceModel,
                                                  list: NativeSidebarList.Coordinator,
                                                  content: @escaping (SidebarListSnapshot.Entry?) -> AnyView) -> Bool {
        var ok = true
        func check(_ value: Bool, _ label: String) { print("\(value ? "PASS" : "FAIL") \(label)"); ok = value && ok }
        let center = NotificationCenter.default
        list.move(to: 300)
        ProbeSupport.settle(0.1)
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: list.scroll)
        check(list.nativeScrolling, "native live scroll owns the sidebar viewport")
        let beforeInsert = list.positionWriteCount
        model.updateLayout { $0.addFolder(name: "Live insert", id: "live-scroll-insert") }
        check(ProbeSupport.waitFor(timeout: 2) { list.index(of: "f:live-scroll-insert") != nil },
              "sidebar mutations still commit during native scrolling")
        check(list.positionWriteCount == beforeInsert,
              "live insertion does not write a stale reading anchor to the clip view")
        let other = NSScrollView()
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: other)
        check(list.nativeScrolling, "another scroll view cannot release sidebar ownership")

        // A late geometry report has the same asynchronous queue as a real
        // external/header row. Let the user begin before that queued work runs.
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: list.scroll)
        guard let index = list.index(of: "temporary-section") else { return false }
        let priorHeight = list.measured["temporary-section"]
        let expected = list.tableView(list.table, heightOfRow: index) + 11
        let beforeHeight = list.positionWriteCount
        let transactions = list.heightTransactionCount
        list.measured["temporary-section"] = expected
        list.pendingHeights.insert("temporary-section")
        list.scheduleHeights()
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: list.scroll)
        check(ProbeSupport.waitFor(timeout: 2) { list.heightTransactionCount > transactions },
              "queued row-height updates still commit after native input begins")
        check(list.positionWriteCount == beforeHeight,
              "queued row-height work does not overwrite native scrolling")
        check(abs(list.table.rect(ofRow: index).height - list.table.intercellSpacing.height - expected) < 0.5,
              "the native table receives the completed row measurement")

        guard let snapshot = list.snapshot else { return false }
        let target = snapshot.entries[400].id
        let requested = SidebarListSnapshot(workspaceID: snapshot.workspaceID, rows: snapshot.rows,
            entries: snapshot.entries, placed: snapshot.placed, hasTemporaryRows: snapshot.hasTemporaryRows,
            scrollTarget: target)
        let beforeRequest = list.positionWriteCount
        list.update(requested, environment: list.environment, content: content)
        check(ProbeSupport.waitFor(timeout: 2) {
            guard let row = list.index(of: target) else { return false }
            return list.positionWriteCount > beforeRequest
                && abs(list.scroll.contentView.bounds.minY - (list.table.rect(ofRow: row).midY - list.scroll.contentView.bounds.height / 2)) < 1
        }, "explicit row navigation still executes during native scrolling")
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: list.scroll)
        check(!list.nativeScrolling, "native scroll completion releases sidebar ownership")
        list.measured["temporary-section"] = priorHeight
        list.pendingHeights.insert("temporary-section")
        list.scheduleHeights()
        ProbeSupport.settle(0.1)
        let beforeRemove = list.positionWriteCount
        model.removeFolder("live-scroll-insert")
        check(ProbeSupport.waitFor(timeout: 2) { list.index(of: "f:live-scroll-insert") == nil },
              "idle sidebar mutations still commit")
        check(list.positionWriteCount > beforeRemove,
              "idle sidebar mutations retain reading-position compensation")
        print("METRIC sidebar-scroll-ownership insertWrites=\(beforeHeight - beforeInsert) queuedHeightWrites=\(beforeRequest - beforeHeight)")
        return ok
    }

    @MainActor private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
}
