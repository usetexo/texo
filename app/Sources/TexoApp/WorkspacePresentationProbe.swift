import AppKit
import Combine
import TexoCore
import SwiftUI

/// Contract tests for committed projections. No real sockets or visible windows.
enum WorkspacePresentationProbe {
    @MainActor
    static func run() -> Bool {
        let home = ProbeSupport.claimProbeRoot("workspacepresentation")
        defer { ProbeSupport.releaseProbeRoot(home) }
        var constructions = 0
        let lifetime = WorkspaceLifetime { constructions += 1; return WorkspaceModel() }
        let wasLazy = constructions == 0
        let model = lifetime.model
        let stableLifetime = model === lifetime.model && constructions == 1
        defer { model.stop() }
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        let first = ProbeSupport.fakeSession(id: "first", socket: home.appendingPathComponent("missing.sock").path,
            pid: 0, state: "exited", code: 0)!
        let second = ProbeSupport.fakeSession(id: "second", socket: home.appendingPathComponent("missing.sock").path,
            pid: 0, state: "exited", code: 0)!
        model.workspaces = Workspaces(list: [Workspace(id: "a", name: "A", members: [first.id], cwd: "/tmp/A"),
                                            Workspace(id: "b", name: "B", members: [second.id], cwd: "/tmp/B")])
        model.ingestForProbe([first, second])
        let a = WindowState(workspaceID: "a"), b = WindowState(workspaceID: "b")
        model.register(a); model.register(b)
        let list = SidebarListViewModel(model: model, window: a)
        let chrome = SidebarChromeViewModel(model: model, window: a)
        let root = WorkspaceRootCoordinator(model: model, window: a)
        let window = WorkspaceWindowViewModel(model: model, window: a)
        let detail = SessionDetailCoordinator(model: model, window: a, session: first)
        var counts = [0, 0, 0, 0, 0]
        let subscriptions = [list.objectWillChange.sink { counts[0] += 1 },
            chrome.objectWillChange.sink { counts[1] += 1 }, root.objectWillChange.sink { counts[2] += 1 },
            window.objectWillChange.sink { counts[3] += 1 }, detail.objectWillChange.sink { counts[4] += 1 }]
        defer { subscriptions.forEach { $0.cancel() } }
        var ok = true
        func check(_ value: Bool, _ label: String) {
            print("\(value ? "PASS" : "FAIL") \(label)"); ok = value && ok
        }
        check(wasLazy && stableLifetime, "scene lifetime defers services until after startup guards and creates them once")
        func settle() { ProbeSupport.settle(0.04) }
        func row() -> SidebarRowSnapshot? {
            list.snapshot.entries.compactMap { if case let .row(value) = $0 { return value }; return nil }
                .first { $0.row.id == DragPayload.session(first.id).text }
        }
        check(detail.snapshot.session.id == first.id, "detail presentation is bound to its session identity")
        settle(); counts = [0, 0, 0, 0, 0]
        let derivations = [list.derivationCount, chrome.derivationCount]
        let captures = [list.captureCount, chrome.captureCount]
        for _ in 0..<100 { model.churnForProbe() }
        settle()
        check(counts == [0, 0, 0, 0, 0], "unrelated source burst publishes no workspace presentation")
        check([list.derivationCount, chrome.derivationCount] == derivations,
              "unrelated invalidations do not rebuild trees or sidebar chrome")
        check([list.captureCount, chrome.captureCount] == captures,
              "unrelated updates never enter sidebar or chrome capture")
        check(list.snapshot.rows.count == 1, "window list contains only its own workspace")
        model.activate(b); settle()
        check(root.snapshot.welcome.directory == "/tmp/A", "inactive window start directory remains scoped to its workspace")
        model.select(DragPayload.session(second.id).text, in: b); settle()
        check(row()?.selected == false, "another window selection does not select this list")
        model.select(DragPayload.session(first.id).text, in: a); settle()
        check(row()?.selected == true && root.snapshot.left?.id == first.id, "selection commits to row and root after willSet")
        model.setNote("note", for: first.id, in: a); settle()
        check(row()?.note == "note", "note changes refresh row height input")
        model.setStatus(.done, for: first.id, in: a); settle()
        check(row()?.session?.status == .done, "row status changes reach the snapshot")
        model.rename(workspace: "a", to: "Renamed"); settle()
        check(window.snapshot.title == "Renamed", "window title refreshes from committed workspace data")
        model.workspaces.updateLayout(of: "a") { layout in
            layout.addFolder(name: "Group", id: "group")
            layout.move(first.id, kind: .session, to: "group", index: 0, sessions: [first.id])
        }
        settle()
        check(list.snapshot.rows.count == 2, "expanded group exposes its child")
        model.workspaces.updateLayout(of: "a") { $0.toggleCollapsed("group") }; settle()
        check(list.snapshot.rows.count == 1, "collapsed group hides its child")
        model.workspaces.updateLayout(of: "a") { $0.toggleCollapsed("group") }; settle()
        check(list.snapshot.rows.count == 2 && row()?.note == "note", "re-expansion restores the complete row presentation")
        let before = counts
        for _ in 0..<20 { model.objectWillChange.send() }
        settle()
        check(counts == before, "equal derived snapshots suppress manual source invalidations")
        let native = model.windowCoordinator.host(for: a)
        let old = UUID(), replacement = UUID()
        native.bindSidebarScroll(owner: old) { 12 }
        native.bindSidebarScroll(owner: replacement) { 34 }
        native.unbindSidebarScroll(owner: old)
        check(native.sidebarScrollY == 34, "late native teardown cannot remove a replacement scroll binding")
        native.unbindSidebarScroll(owner: replacement)
        check(native.sidebarScrollY == nil, "native scroll binding releases on owning teardown")
        model.unregister(b)
        check(model.windowCoordinator.existingHost(for: b) == nil, "closing a window releases its native capabilities")
        let nativeWindow = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 260, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        guard NSScreen.screens.allSatisfy({ !$0.frame.intersects(nativeWindow.frame) }) else {
            check(false, "sidebar rendering fixture stays outside every display"); return false
        }
        check(true, "sidebar rendering fixture stays outside every display")
        let oldBinding = UUID(), newBinding = UUID()
        native.bindWindow(nativeWindow, owner: oldBinding)
        native.bindWindow(nativeWindow, owner: newBinding)
        native.unbindWindow(owner: oldBinding)
        check(native.window === nativeWindow, "late binder teardown preserves a replacement binding to the same native window")
        native.unbindWindow(owner: newBinding)
        check(native.window == nil, "owning binder teardown releases the native window capability")
        let hosting = NSHostingView(rootView: SidebarList(model: model, window: a).frame(width: 260, height: 600))
        nativeWindow.contentView = hosting
        nativeWindow.orderBack(nil)
        defer { nativeWindow.orderOut(nil); nativeWindow.contentView = nil }
        func layout() { hosting.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.1); hosting.layoutSubtreeIfNeeded() }
        func appKitRows(_ view: NSView) -> [SidebarNativeRowView] {
            let own: [SidebarNativeRowView] = (view as? SidebarNativeRowView).map { [$0] } ?? []
            return own + view.subviews.flatMap(appKitRows)
        }
        func nativeRows() -> [NSView] {
            // Pure AppKit rows: one row view per visible tree row.
            if SidebarNativeList.enabled {
                return appKitRows(hosting).filter {
                    if case .row? = $0.item { return !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty }
                    return false
                }
                .sorted { $0.convert(NSPoint.zero, to: nil).y > $1.convert(NSPoint.zero, to: nil).y }
            }
            return ContextMenuIsland.registered.allObjects.filter {
                $0.window === nativeWindow && !$0.catchAll && !$0.isHiddenOrHasHiddenAncestor
                    && !$0.visibleRect.isEmpty
            }
                .sorted { $0.convert(.zero, to: nil).y > $1.convert(.zero, to: nil).y }
        }
        layout()
        let notedHeight = nativeRows().last?.frame.height ?? 0
        check(nativeRows().count == 2, "expanded folder mounts both native row hit regions")
        model.workspaces.updateLayout(of: "a") { $0.toggleCollapsed("group") }; layout()
        print("DETAIL collapsed regions " + ContextMenuIsland.registered.allObjects
            .filter { $0.window === nativeWindow && !$0.catchAll }
            .map { "hidden=\($0.isHiddenOrHasHiddenAncestor) frame=\($0.frame) visible=\($0.visibleRect)" }.joined(separator: "; "))
        check(nativeRows().count == 1, "collapsed child has no visible native hit region")
        model.workspaces.updateLayout(of: "a") { $0.toggleCollapsed("group") }; layout()
        let expandedHeight = nativeRows().last?.frame.height ?? 0
        model.setNote(nil, for: first.id, in: a); layout()
        let plainHeight = nativeRows().last?.frame.height ?? 0
        check(nativeRows().count == 2 && abs(expandedHeight - notedHeight) < 1 && notedHeight > plainHeight + 1,
              "re-expansion restores the complete note height and note removal updates layout")
        let emptyWindow = WindowState(workspaceID: "a")
        let welcome = WorkspaceRootCoordinator(model: model, window: emptyWindow)
        check(WelcomeView.quickStarts.contains(.program(.claudePanel))
              && WelcomeView.quickStarts.contains(.program(.claudeInteractive)), "welcome exposes Claude and Claude TUI")
        let recentBefore = welcome.snapshot.welcome
        let recentRenamed = ProbeSupport.fakeSession(id: first.id, socket: home.appendingPathComponent("missing.sock").path,
            pid: 0, title: "recent-renamed", state: "exited", code: 0)!
        model.updateForProbe(recentRenamed); settle()
        check(welcome.snapshot.welcome != recentBefore
              && welcome.snapshot.welcome.recentSessions.first(where: { $0.id == first.id })?.title == "recent-renamed",
              "welcome projection refreshes changed recent-session metadata")
        // Keep multiple unchanged rows resident while changing one session.
        let batch = (0..<40).map { index in
            ProbeSupport.fakeSession(id: "cache-\(index)", socket: home.appendingPathComponent("missing.sock").path,
                pid: 0, state: "exited", code: 0)!
        }
        model.ingestForProbe(batch); settle()
        check(list.snapshot.rows.count == 42, "row cache fixture contains the group, child and forty unchanged siblings")
        let calculations = list.rowCalculationCount
        let renamed = ProbeSupport.fakeSession(id: batch[20].id, socket: home.appendingPathComponent("missing.sock").path,
            pid: 0, title: "cache-renamed", state: "exited", code: 0)!
        model.updateForProbe(renamed); settle()
        let updated: Bool
        let changedRow = list.snapshot.entries.compactMap { entry -> SidebarRowSnapshot? in
            if case let .row(value) = entry, value.row.id == DragPayload.session(renamed.id).text { return value }
            return nil
        }.first
        if case let .session(value)? = changedRow?.row.node { updated = value.title == "cache-renamed" }
        else { updated = false }
        check(updated && list.rowCalculationCount == calculations + 1,
              "one metadata update replaces its row without recalculating forty-one unchanged rows")
        if ProcessInfo.processInfo.environment["TEXO_SIDEBAR_PERF"] == "1" {
            measureInteractions(model: model, window: a, list: list, home: home)
            check(ProbeSupport.flushWorkspaceWrites(model, timeout: 20),
                  "workspace presentation edits reach durable completion before teardown")
            return ok
        }
        func verifyInteraction(_ label: String, changedRows: Int, _ change: () -> Void) {
            let calculations = list.rowCalculationCount
            let trees = list.treeCalculationCount
            change()
            list.start()
            let fresh = list.snapshot.entries.allSatisfy { entry in
                guard case let .row(value) = entry else { return true }
                return value == model.rowSnapshot(value.row, in: a)
            }
            check(fresh && list.rowCalculationCount == calculations + changedRows
                  && list.treeCalculationCount == trees, label)
        }
        list.start()
        verifyInteraction("selection only refreshes the former and new selected rows", changedRows: 2) {
            a.selection = DragPayload.session(batch[0].id).text
        }
        verifyInteraction("starting rename retains the tree and unaffected rows", changedRows: 1) {
            model.renamingSession = batch[5].id
        }
        verifyInteraction("moving rename refreshes both editing rows", changedRows: 2) {
            model.renamingSession = batch[6].id
        }
        verifyInteraction("ending rename clears its cached editing state", changedRows: 1) {
            model.renamingSession = nil
        }
        verifyInteraction("starting note editing updates only its target", changedRows: 1) {
            model.notingSession = batch[7].id
        }
        verifyInteraction("ending note editing restores only its target", changedRows: 1) {
            model.notingSession = nil
        }
        verifyInteraction("folder editing refreshes its own row", changedRows: 1) {
            model.renaming = "group"
        }
        verifyInteraction("ending folder editing clears its row", changedRows: 1) {
            model.renaming = nil
        }
        verifyInteraction("scroll target does not rematerialize rows or rebuild the tree", changedRows: 0) {
            model.scrollTarget = DragPayload.session(batch[10].id).text
        }
        let waiting = ProbeSupport.fakeSession(id: batch[8].id, socket: home.appendingPathComponent("missing.sock").path,
            pid: 0, state: "waiting", why: "确认")!
        model.updateForProbe(waiting); list.start()
        // Real selection also acknowledges attention; both affected rows must
        // match authoritative material after the action has committed.
        verifyInteraction("selection and attention acknowledgement retain unchanged siblings", changedRows: 2) {
            model.select(DragPayload.session(waiting.id).text, in: a)
        }
        model.renamingSession = first.id; list.start()
        model.workspaces.updateLayout(of: "a") { $0.toggleCollapsed("group") }; list.start()
        model.renamingSession = nil; list.start()
        model.workspaces.updateLayout(of: "a") { $0.toggleCollapsed("group") }; list.start()
        check(row()?.session?.renaming == false,
              "reappearing rows cannot reuse stale interaction state from before collapse")
        let beforeExpansion = list.treeCalculationCount
        model.toggleExpanded(sessionID: batch[9].id); list.start()
        check(list.treeCalculationCount == beforeExpansion + 1,
              "expanding file children invalidates the tree")
        model.setNote("changed", for: batch[10].id, in: a); list.start()
        check(list.snapshot.entries.allSatisfy { entry in
            guard case let .row(value) = entry else { return true }
            return value == model.rowSnapshot(value.row, in: a)
        }, "material changes still invalidate all dependent row presentations")
        check(ProbeSupport.flushWorkspaceWrites(model, timeout: 20),
              "workspace presentation edits reach durable completion before teardown")
        return ok
    }

    /// Measures committed presentation work, not display frames or input latency.
    @MainActor
    private static func measureInteractions(model: WorkspaceModel, window: WindowState,
                                            list: SidebarListViewModel, home: URL) {
        let sessions = (0..<500).map { index in
            ProbeSupport.fakeSession(id: "perf-\(index)", socket: home.appendingPathComponent("missing.sock").path,
                pid: 0, state: "exited", code: 0)!
        }
        model.ingestForProbe(sessions)
        list.start()
        var times: [Double] = []
        let before = list.rowCalculationCount
        for index in 0..<120 {
            let start = ProcessInfo.processInfo.systemUptime
            window.selection = DragPayload.session(sessions[index % sessions.count].id).text
            list.start()
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        times.sort()
        print(String(format: "SIDEBAR_PERF rows=%d updates=%d materialized=%d median_ms=%.4f p95_ms=%.4f max_ms=%.4f",
            list.snapshot.rows.count, times.count, list.rowCalculationCount - before,
            times[times.count / 2], times[Int(Double(times.count) * 0.95)], times.last ?? 0))
    }
}
