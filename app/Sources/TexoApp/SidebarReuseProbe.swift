import AppKit
import TexoCore
import SwiftUI

/// Exercise real inline editors while the list changes around them. This also
/// catches full reloads that silently commit or reset a partially typed draft.
enum SidebarReuseProbe {
    @MainActor static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("sidebarreuse")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = true
        func check(_ condition: Bool, _ message: String) {
            print("\(condition ? "PASS" : "FAIL") \(message)"); ok = ok && condition
        }
        let model = WorkspaceModel()
        defer { model.stop() }
        let sessions = (0..<32).compactMap {
            ProbeSupport.fakeSession(id: "reuse-\($0)", socket: "/tmp/sidebar-reuse-\($0)", pid: 0,
                kind: .codex, title: "Session \($0)")
        }
        guard sessions.count == 32 else { return false }
        model.workspaces = Workspaces(list: [Workspace(id: "reuse", name: "Reuse", members: Set(sessions.map(\.id)))])
        model.ingestForProbe(sessions)
        check(ProbeSupport.flushWorkspaceWrites(model), "initial sidebar inventory is durable")
        let host = NSHostingView(rootView: SidebarList(model: model).preferredColorScheme(.dark))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 600)
        let window = ProbeSupport.OffscreenWindow(contentRect: host.frame.offsetBy(dx: -10000, dy: -10000),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        ProbeSupport.settle(0.5)
        guard let table = SidebarScrollCostProbe.descendants(host).compactMap({ $0 as? NSTableView }).first,
              let list = table.delegate as? SidebarNativeListCoordinator else {
            check(false, "production sidebar uses the native row container"); return false
        }
        check(true, "production sidebar uses the native row container")
        let target = sessions[0]
        let rowID = "s:" + target.id
        func index() -> Int? { list.items.firstIndex { $0.id == rowID } }
        func cellAt(_ row: Int) -> SidebarNativeRowView? {
            table.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarNativeRowView
        }
        func targetCell() -> SidebarNativeRowView? { index().flatMap(cellAt) }
        guard let row = index() else { return false }
        list.move(to: table.rect(ofRow: row).minY)
        ProbeSupport.settle(0.2)
        if ProcessInfo.processInfo.environment["TEXO_SIDEBAR_ICON_HELP"] != "0" {
            let center = NSPoint(x: SidebarNativeMetrics.inset + SidebarNativeMetrics.lead + 8,
                                 y: SidebarNativeMetrics.row / 2)
            func tooltip(_ cell: SidebarNativeRowView) -> String {
                cell.view(cell, stringForToolTip: 0, point: center, userData: nil)
            }
            let tooltipReady = ProbeSupport.waitFor(timeout: 2) {
                targetCell().map { tooltip($0).hasSuffix("/tmp") } == true
            }
            check(tooltipReady, "session details use a native tooltip in the production row")
            guard let cell = targetCell(), let tip = cell.tipsForProbe.first(where: { $0.text == tooltip(cell) })
            else { return false }
            // The 16 pt icon has 2 pt horizontal and 4 pt vertical hover insets.
            check(tip.rect == CGRect(x: center.x - 10, y: center.y - 12, width: 20, height: 24)
                && cell.bounds.contains(tip.rect) && cell.toolTip == nil,
                "session tooltip is confined to the leading icon")
            check(cell.hitTest(cell.convert(center, to: cell.superview)) === cell,
                "session tooltip leaves row clicks and dragging to the existing handlers")
            guard let waiting = ProbeSupport.fakeSession(id: target.id, socket: "/tmp/sidebar-reuse-0",
                pid: 0, kind: .codex, title: target.title, state: "waiting", why: "sidebar-tooltip-update")
            else { return false }
            var changed = sessions
            changed[0] = waiting
            model.ingestForProbe(changed)
            let refreshed = ProbeSupport.waitFor(timeout: 2) {
                tooltip(cell).contains("sidebar-tooltip-update")
            }
            check(refreshed && targetCell() === cell && cell.window === window,
                "retained session tooltip refreshes when its state changes")
            model.ingestForProbe(sessions)
            ProbeSupport.settle(0.2)
        }
        for noting in [false, true] {
            if noting { model.notingSession = target.id } else { model.renamingSession = target.id }
            let ready = ProbeSupport.waitFor(timeout: 2) {
                window.firstResponder is NSTextView && targetCell()?.window === window && targetCell()?.isEditing == true
            }
            check(ready, "\(noting ? "note" : "rename") editor obtains keyboard focus")
            guard let editor = window.firstResponder as? NSTextView, let cell = targetCell() else { return false }
            editor.selectAll(nil); editor.insertText("unfinished draft", replacementRange: editor.selectedRange())
            editor.setSelectedRange(NSRange(location: 3, length: 4))
            ProbeSupport.settle(0.1)
            guard let snapshot = list.snapshot else { return false }
            for _ in 0..<20 { list.update(snapshot) }
            check(targetCell() === cell && window.firstResponder === editor
                && editor.string == "unfinished draft" && editor.selectedRange() == NSRange(location: 3, length: 4),
                "unchanged updates preserve the active editor, draft and selection")
            let before = table.numberOfRows
            let extra = "extra-\(noting)"
            model.updateLayout { $0.addFolder(name: "Unrelated folder", id: extra) }
            ProbeSupport.settle(0.3)
            check(table.numberOfRows == before + 1, "unrelated insertion reaches the table")
            check(targetCell() === cell && window.firstResponder === editor
                && editor.string == "unfinished draft" && editor.selectedRange() == NSRange(location: 3, length: 4),
                "unrelated insertion preserves editor, draft and selection")
            model.removeFolder(extra)
            ProbeSupport.settle(0.3)
            check(table.numberOfRows == before, "unrelated removal reaches the table")
            check(targetCell() === cell && window.firstResponder === editor
                && editor.string == "unfinished draft" && editor.selectedRange() == NSRange(location: 3, length: 4),
                "unrelated removal preserves editor, draft and selection")
            if noting {
                guard let row = index(), let field = cell.subviews.compactMap({ $0 as? NSTextField }).first else { return false }
                let expected = SidebarNativeMetrics.row + SidebarNativeMetrics.note
                check(abs(table.rect(ofRow: row).height - table.intercellSpacing.height - expected) < 0.5,
                    "inline note editor retains its additional line height")
                check(abs(cell.bounds.height - expected) < 0.5 && field.currentEditor() === editor
                    && field.frame.minY >= SidebarNativeMetrics.row && cell.bounds.contains(field.frame),
                    "the active note field fits inside the additional line of the native cell")
            }
            // End the editor intentionally only after the mutation checks.
            window.makeFirstResponder(nil)
            model.renamingSession = nil; model.notingSession = nil
            ProbeSupport.settle(0.2)
        }
        for y in [CGFloat(120), 0] {
            list.move(to: y); host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.1)
        }
        // AppKit recycles offscreen cells. Every row that stays in the
        // viewport during the entire excursion must retain its drawing plan.
        let overlap = table.visibleRect.intersection(table.visibleRect.offsetBy(dx: 0, dy: 120))
        guard let retained = Range(table.rows(in: overlap)) else { return false }
        let transactions = list.table.heightTransactionCount
        let cells = retained.compactMap(cellAt)
        let builds = cells.map(\.buildCount)
        let frames = list.items.indices.map { table.rect(ofRow: $0) }
        check(!cells.isEmpty && cells.count == retained.count, "overlapping rows are mounted before scrolling")
        for y in [CGFloat(120), 0, 120, 0] {
            list.move(to: y); host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.05)
            check(abs(list.scroll.contentView.bounds.minY - y) < 1
                  && zip(retained, cells).allSatisfy { cellAt($0) === $1 } && cells.map(\.buildCount) == builds,
                  "revisiting retained rows does not rebuild their drawing plans")
            check(list.table.heightTransactionCount == transactions
                  && list.items.indices.map { table.rect(ofRow: $0) } == frames,
                  "unchanged row heights preserve table geometry throughout scrolling")
        }
        check(ProbeSupport.flushWorkspaceWrites(model), "sidebar edits finish before teardown")
        return ok
    }
}
