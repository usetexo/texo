import AppKit
import CEFBridge
import Combine
import TexoCore

/// Pure AppKit sidebar list: `NSTableView` with self-drawn rows
/// ([`SidebarNativeRowView`]). Replaces the per-row `NSHostingView` cells:
/// scrolling a row into view is a value comparison and one layer redraw, with
/// no SwiftUI graph to build, measure or diff.
///
/// The list consumes the same committed [`SidebarListSnapshot`] as before; the
/// window's [`SidebarListViewModel`] still owns derivation. Unplaced Claude /
/// Codex app sessions are flattened into real rows instead of one tall hosted
/// cell, so long external lists are virtualized too.
@MainActor
final class SidebarNativeListCoordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    final class TableView: NSTableView {
        private(set) var heightTransactionCount = 0
        override func noteHeightOfRows(withIndexesChanged indexSet: IndexSet) {
            heightTransactionCount += 1
            super.noteHeightOfRows(withIndexesChanged: indexSet)
        }

        var onKey: ((NSEvent) -> Bool)?
        override func keyDown(with event: NSEvent) {
            if onKey?(event) == true { return }
            super.keyDown(with: event)
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if window?.firstResponder === self, onKey?(event) == true { return true }
            return super.performKeyEquivalent(with: event)
        }
        override var isOpaque: Bool { backgroundColor.alphaComponent >= 1 }
        /// Rows draw their own selection/hover; the table never highlights.
        override func drawBackground(inClipRect clipRect: NSRect) {
            backgroundColor.setFill()
            clipRect.fill()
        }
    }

    final class ScrollView: NSScrollView {
        var onViewportResize: (() -> Void)?
        override func layout() {
            super.layout()
            onViewportResize?()
        }
        override func tile() {
            super.tile()
            onViewportResize?()
        }
    }

    let scroll = ScrollView()
    let table = TableView()
    let model: WorkspaceModel
    let window: WindowState
    let owner = UUID()
    /// Context menus are still described once in the existing menu definitions
    /// and built only when the user right-clicks; nothing here runs while scrolling.
    var menuProvider: ((SidebarNativeItem) -> NSMenu?)?

    private(set) var snapshot: SidebarListSnapshot?
    private(set) var items: [SidebarNativeItem] = []
    private var indices: [String: Int] = [:]
    private var heights: [CGFloat] = []
    private var dropMarker: (row: String, slot: DropSlot)?
    private var tailTargeted = false
    private var cancellables: [AnyCancellable] = []
    private var tokens: [NSObjectProtocol] = []
    private var width: CGFloat = 0
    private var resizing = false
    private var stopped = false
    private var generation = 0
    private(set) var nativeScrolling = false
    private(set) var configurationCount = 0
    private(set) var structuralUpdateCount = 0
    private(set) var positionWriteCount = 0
    private static let preserveNativeScroll = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_PRESERVE_NATIVE_SCROLL"] != "0"

    init(model: WorkspaceModel, window: WindowState) {
        self.model = model
        self.window = window
        super.init()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.hasHorizontalScroller = false
        scroll.horizontalScrollElasticity = .none
        scroll.drawsBackground = !MacShell.glass
        scroll.backgroundColor = SidebarInk.sidebar
        let column = NSTableColumn(identifier: .init("sidebar"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = MacShell.glass ? .clear : SidebarInk.sidebar
        table.intercellSpacing = NSSize(width: 0, height: 1)
        table.selectionHighlightStyle = .none
        table.focusRingType = .none
        table.usesAutomaticRowHeights = false
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.delegate = self
        table.dataSource = self
        scroll.documentView = table
        scroll.contentView.drawsBackground = !MacShell.glass
        scroll.contentView.backgroundColor = SidebarInk.sidebar
        scroll.setAccessibilityIdentifier("sidebar-native-list")
        table.onKey = { [weak self] event in self?.handleKey(event) ?? false }
        model.$sidebarFocusRequests.dropFirst().sink { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.window === self.model.activeWindow else { return }
                self.table.window?.makeFirstResponder(self.table)
            }
        }.store(in: &cancellables)
        ContextMenuIsland.nativeOwners.add(scroll)
        model.windowCoordinator.host(for: window).bindSidebarScroll(owner: owner) { [weak scroll] in
            scroll?.contentView.bounds.minY ?? 0
        }
        scroll.contentView.postsFrameChangedNotifications = true
        scroll.onViewportResize = { [weak self] in self?.resize() }
        let center = NotificationCenter.default
        tokens.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resize() }
        })
        tokens.append(center.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: scroll, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.nativeScrolling { CTXChromium.setTranscriptScrollActive(true) }
                SidebarScrollActivity.isScrolling = true
                self.nativeScrolling = true
                self.generation += 1
            }
        })
        tokens.append(center.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scroll, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.nativeScrolling { CTXChromium.setTranscriptScrollActive(false) }
                SidebarScrollActivity.isScrolling = false
                self.nativeScrolling = false
            }
        })
        // Side channels that change row content without a new list snapshot.
        // Each one refreshes only the visible rows it can affect.
        cancellables.append(model.feedback.changes.sink { [weak self] scope in
            MainActor.assumeIsolated { self?.refreshVisible { item in
                guard case let .row(snapshot) = item, case let .session(session) = snapshot.row.node else { return false }
                return scope.session == nil || scope.session == session.id
            } }
        })
        cancellables.append(model.favicons.objectWillChange.sink { [weak self] _ in
            // objectWillChange fires before the new icon is stored.
            DispatchQueue.main.async { [weak self] in
                self?.refreshVisible { item in
                    guard case let .row(snapshot) = item, case let .session(session) = snapshot.row.node,
                          case .web = session.kind else { return false }
                    return true
                }
            }
        })
    }

    private var presentation: SidebarListViewModel?

    /// Owns the window's list ViewModel and applies each committed snapshot
    /// directly to the table — no SwiftUI body or `updateNSView` in between.
    func bind(_ presentation: SidebarListViewModel) {
        self.presentation = presentation
        presentation.start()
        cancellables.append(presentation.snapshots.sink { [weak self] snapshot in
            MainActor.assumeIsolated { self?.update(snapshot) }
        })
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        generation += 1
        scroll.onViewportResize = nil
        tokens.forEach(NotificationCenter.default.removeObserver)
        tokens.removeAll()
        cancellables.removeAll()
        if nativeScrolling {
            CTXChromium.setTranscriptScrollActive(false)
            SidebarScrollActivity.isScrolling = false
        }
        nativeScrolling = false
        ContextMenuIsland.nativeOwners.remove(scroll)
        model.windowCoordinator.host(for: window).unbindSidebarScroll(owner: owner)
    }

    // MARK: Snapshot → items

    /// `items` index of each `snapshot.entries` index (from the last flatten).
    private var itemIndexOfEntry: [Int] = []

    private func flatten(_ snapshot: SidebarListSnapshot) -> [SidebarNativeItem] {
        var out: [SidebarNativeItem] = []
        out.reserveCapacity(snapshot.entries.count + 2)
        var entryItems: [Int] = []
        entryItems.reserveCapacity(snapshot.entries.count)
        for entry in snapshot.entries {
            entryItems.append(out.count)
            switch entry {
            case let .row(row): out.append(.row(row))
            case let .creation(tab): out.append(.creation(tab))
            case let .task(row): out.append(.task(row))
            case .temporaryHeader:
                break
            }
        }
        out.append(.footer(hasTemporaryRows: snapshot.hasTemporaryRows))
        itemIndexOfEntry = entryItems
        return out
    }

    /// The `.row` / `.creation` item for one snapshot entry (patch path).
    private static func item(for entry: SidebarListSnapshot.Entry) -> SidebarNativeItem? {
        switch entry {
        case let .row(row): .row(row)
        case let .creation(tab): .creation(tab)
        case let .task(row): .task(row)
        case .temporaryHeader: nil
        }
    }

    private func height(of item: SidebarNativeItem) -> CGFloat {
        switch item {
        case let .row(snapshot):
            return SidebarNativeMetrics.height(for: snapshot)
        case .creation, .task: return SidebarNativeMetrics.row
        case let .footer(hasTemporaryRows): return hasTemporaryRows ? 160 : 300
        }
    }

    // MARK: Update

    func update(_ next: SidebarListSnapshot) {
        guard !stopped else { return }
        let previous = snapshot
        snapshot = next
        apply(previous: previous, next: next)
    }

    private func readingAnchor() -> (id: String, inset: CGFloat)? {
        guard canRestoreAnchor, !items.isEmpty else { return nil }
        let y = scroll.contentView.bounds.minY
        let row = table.row(at: NSPoint(x: 0, y: y))
        guard row >= 0, row < items.count else { return nil }
        return (items[row].id, y - table.rect(ofRow: row).minY)
    }

    private func restore(_ anchor: (id: String, inset: CGFloat)?) {
        guard let anchor, canRestoreAnchor, let row = indices[anchor.id] else { return }
        table.layoutSubtreeIfNeeded()
        let y = table.rect(ofRow: row).minY + anchor.inset
        if abs(y - scroll.contentView.bounds.minY) > 0.5 { move(to: y) }
    }

    private func apply(previous: SidebarListSnapshot?, next: SidebarListSnapshot) {
        if let previous, patch(previous: previous, next: next) { return }
        let oldItems = items
        let newItems = flatten(next)
        let workspaceChanged = previous?.workspaceID != next.workspaceID
        let anchor = readingAnchor()
        let sameIDs = !workspaceChanged && previous != nil && oldItems.count == newItems.count
            && (previous!.entriesRevision == next.entriesRevision
                || zip(oldItems, newItems).allSatisfy { $0.sameIdentity(as: $1) })

        if sameIDs {
            // Content-only: indices and retained rows stay. Heights are cheap
            // value reads; only the visible rows are compared and redrawn, so a
            // status tick never deep-compares the whole list.
            var resized = IndexSet()
            for index in newItems.indices {
                let height = height(of: newItems[index])
                if height != heights[index] { heights[index] = height; resized.insert(index) }
            }
            slideSelection(from: oldItems, to: newItems)
            items = newItems
            if !resized.isEmpty {
                table.noteHeightOfRows(withIndexesChanged: resized)
                if next.scrollTarget == nil { restore(anchor) }
            }
            forEachVisibleRow { view, index in
                let item = newItems[index]
                if view.item != item || self.extrasMayDiffer(view, item: item) {
                    self.configure(view, item: item)
                }
            }
            resize()
            if next.scrollTarget != nil { scheduleScroll(next: next, workspaceChanged: false) }
            return
        }

        structuralUpdateCount += 1
        items = newItems
        indices = Dictionary(newItems.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
        heights = newItems.map(height(of:))
        let oldIDs = oldItems.map(\.id)
        let newIDs = newItems.map(\.id)
        if previous == nil || workspaceChanged || oldItems.isEmpty {
            table.reloadData()
        } else {
            // Retained rows stay mounted: an active rename/note editor survives an
            // unrelated session arriving or leaving.
            let difference = newIDs.difference(from: oldIDs)
            let removals = IndexSet(difference.compactMap {
                if case let .remove(index, _, _) = $0 { return index }; return nil
            })
            let insertions = IndexSet(difference.compactMap {
                if case let .insert(index, _, _) = $0 { return index }; return nil
            })
            table.beginUpdates()
            if !removals.isEmpty { table.removeRows(at: removals, withAnimation: []) }
            if !insertions.isEmpty { table.insertRows(at: insertions, withAnimation: []) }
            table.endUpdates()
            // Retained rows whose height changed in the same transaction.
            let oldHeights = Dictionary(zip(oldIDs, oldItems.map(height(of:))), uniquingKeysWith: { a, _ in a })
            let resized = IndexSet(newIDs.enumerated().compactMap { index, id in
                oldHeights[id].map { $0 != heights[index] } == true ? index : nil
            })
            if !resized.isEmpty { table.noteHeightOfRows(withIndexesChanged: resized) }
        }
        let oldByID = Dictionary(zip(oldIDs, oldItems), uniquingKeysWith: { a, _ in a })
        forEachVisibleRow { view, index in
            let item = newItems[index]
            if view.item?.id != item.id || oldByID[item.id] != item || self.extrasMayDiffer(view, item: item) {
                self.configure(view, item: item)
            }
        }
        if !workspaceChanged, previous != nil, next.scrollTarget == nil { restore(anchor) }
        resize()
        if previous == nil || workspaceChanged || next.scrollTarget != nil {
            scheduleScroll(next: next, workspaceChanged: workspaceChanged)
        }
    }

    /// In-place session updates: the ViewModel names the changed entries, so
    /// only those items are replaced, re-measured and (if visible) redrawn.
    private func patch(previous: SidebarListSnapshot, next: SidebarListSnapshot) -> Bool {
        guard let changed = next.changedEntries, previous.workspaceID == next.workspaceID,
              previous.entriesRevision == next.entriesRevision,
              next.scrollTarget == nil,
              itemIndexOfEntry.count == next.entries.count else { return false }
        var replacements: [(index: Int, item: SidebarNativeItem)] = []
        for entry in changed {
            guard entry < next.entries.count, let item = Self.item(for: next.entries[entry]) else { return false }
            let index = itemIndexOfEntry[entry]
            guard index >= 0, index < items.count, items[index].sameIdentity(as: item) else { return false }
            replacements.append((index, item))
        }
        let anchor = readingAnchor()
        var resized = IndexSet()
        for (index, item) in replacements {
            items[index] = item
            let height = height(of: item)
            if height != heights[index] { heights[index] = height; resized.insert(index) }
        }
        if !resized.isEmpty {
            table.noteHeightOfRows(withIndexesChanged: resized)
            restore(anchor)
        }
        for (index, item) in replacements {
            guard index < table.numberOfRows,
                  let view = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? SidebarNativeRowView,
                  view.item != item else { continue }
            configure(view, item: item)
        }
        return true
    }

    private func scheduleScroll(next: SidebarListSnapshot, workspaceChanged: Bool) {
            generation += 1
            let generation = generation
            let saved = workspaceChanged ? model.sidebarScroll(of: next.workspaceID) : nil
            let target = next.scrollTarget
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation else { return }
                self.table.layoutSubtreeIfNeeded()
                if let target, let index = self.indices[target] {
                    let rect = self.table.rect(ofRow: index)
                    self.move(to: rect.midY - self.scroll.contentView.bounds.height / 2)
                } else if let saved {
                    self.move(to: saved)
                } else if workspaceChanged {
                    let selected = self.items.firstIndex {
                        if case let .row(row) = $0 { return row.selected }; return false
                    }
                    self.move(to: selected.map { self.table.rect(ofRow: $0).minY } ?? 0)
                }
                if let target, self.model.scrollTarget == target { self.model.scrollTarget = nil }
            }
    }

    private func extrasMayDiffer(_ view: SidebarNativeRowView, item: SidebarNativeItem) -> Bool {
        guard case let .row(snapshot) = item, case let .session(session) = snapshot.row.node else { return false }
        return extrasMayDiffer(view, session: session)
    }

    /// Feedback and favicons live outside the row snapshot. Cheap identity checks
    /// decide whether a visible session row needs a redraw on an otherwise
    /// unchanged snapshot.
    private func extrasMayDiffer(_ view: SidebarNativeRowView, session: Session) -> Bool {
        if case .web = session.kind,
           view.extras.favicon?.image !== model.favicons.icon(forSession: session.id, page: session.url)?.image {
            return true
        }
        if view.extras.feedback.isEmpty, model.feedback.items.isEmpty { return false }
        return view.extras.feedback != feedbackItems(session: session.id)
    }

    /// The selection slides from the old row to the new one (design spec
    /// v2.5) instead of jumping: a copy of its fill moves under the rows while
    /// the rows themselves cross-fade their own highlight. Both rows must be on
    /// screen; Core Animation only, skipped under Reduce Motion.
    private func slideSelection(from oldItems: [SidebarNativeItem], to newItems: [SidebarNativeItem]) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let host = table.layer else { return }
        func selected(_ list: [SidebarNativeItem]) -> (Int, Int)? {
            for (index, item) in list.enumerated() {
                if case let .row(row) = item, row.selected { return (index, row.row.indent) }
            }
            return nil
        }
        guard let (from, fromDepth) = selected(oldItems), let (to, toDepth) = selected(newItems), from != to else { return }
        let visible = table.rows(in: table.visibleRect)
        guard visible.contains(from), visible.contains(to) else { return }
        func pill(_ row: Int, depth: Int) -> CGRect {
            let rect = table.rect(ofRow: row)
            let x = SidebarNativeMetrics.inset + CGFloat(depth) * SidebarNativeMetrics.indent
            return CGRect(x: rect.minX + x, y: rect.minY,
                          width: max(0, rect.width - SidebarNativeMetrics.inset - x), height: rect.height)
        }
        let start = pill(from, depth: fromDepth), end = pill(to, depth: toDepth)
        let layer = CALayer()
        table.effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.backgroundColor = SidebarInk.surfaceSelected.cgColor
        }
        layer.cornerRadius = MacRadius.medium
        layer.frame = end
        host.insertSublayer(layer, at: 0)
        let duration = 0.2
        CATransaction.begin()
        CATransaction.setCompletionBlock { layer.removeFromSuperlayer() }
        let move = CABasicAnimation(keyPath: "position")
        move.fromValue = NSValue(point: CGPoint(x: start.midX, y: start.midY))
        move.toValue = NSValue(point: CGPoint(x: end.midX, y: end.midY))
        let size = CABasicAnimation(keyPath: "bounds.size")
        size.fromValue = NSValue(size: start.size)
        size.toValue = NSValue(size: end.size)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.beginTime = duration * 0.6
        let group = CAAnimationGroup()
        group.animations = [move, size, fade]
        group.duration = duration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards
        layer.add(group, forKey: "slide")
        CATransaction.commit()
    }

    private func forEachVisibleRow(_ body: (SidebarNativeRowView, Int) -> Void) {
        table.enumerateAvailableRowViews { rowView, index in
            guard index >= 0, index < items.count,
                  let view = rowView.view(atColumn: 0) as? SidebarNativeRowView else { return }
            body(view, index)
        }
    }

    private func refreshVisible(_ predicate: (SidebarNativeItem) -> Bool) {
        guard !stopped else { return }
        forEachVisibleRow { view, index in
            let item = items[index]
            if predicate(item) { configure(view, item: item) }
        }
    }

    // MARK: Row configuration

    private func feedbackItems(session: String) -> [FeedbackItem] {
        let all = model.feedback.items
        guard !all.isEmpty else { return [] }
        let workspace = model.workspaceID(of: window)
        return all.filter { item in
            let scope = item.scope
            guard scope.session == session else { return false }
            let orphaned = scope.workspace.map { model.workspaces.index(of: $0) == nil } == true
            return orphaned ? scope.window == window.id : scope.includes(workspace: workspace, window: window.id)
        }
    }

    private func extras(for item: SidebarNativeItem) -> SidebarRowExtras {
        var extras = SidebarRowExtras()
        if let marker = dropMarker, marker.row == item.id { extras.dropSlot = marker.slot }
        if case .footer = item { extras.tailTargeted = tailTargeted }
        if case let .row(snapshot) = item, case let .session(session) = snapshot.row.node {
            if case .web = session.kind { extras.favicon = model.favicons.icon(forSession: session.id, page: session.url) }
            extras.feedback = feedbackItems(session: session.id)
        }
        return extras
    }

    private func configure(_ view: SidebarNativeRowView, item: SidebarNativeItem) {
        configurationCount += 1
        view.configure(item, extras: extras(for: item))
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        row < heights.count ? max(1, heights[row]) : SidebarNativeMetrics.row
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < items.count else { return nil }
        let view = (tableView.makeView(withIdentifier: SidebarNativeRowView.identifier, owner: nil) as? SidebarNativeRowView)
            ?? SidebarNativeRowView(frame: .zero)
        view.host = self
        let item = items[row]
        // A reused view keeps its layer contents; only a different value redraws.
        if view.item != item || item.needsExtras { configure(view, item: item) }
        return view
    }

    // MARK: Drop indicator (one per list)

    func showDrop(_ slot: DropSlot, on rowID: String) {
        if let marker = dropMarker, marker.row == rowID, marker.slot == slot { return }
        let old = dropMarker?.row
        dropMarker = (rowID, slot)
        if let old, old != rowID { view(for: old)?.setDropSlot(nil) }
        view(for: rowID)?.setDropSlot(slot)
    }

    func clearDrop(rowID: String?) {
        guard let marker = dropMarker else { return }
        if let rowID, marker.row != rowID { return }
        dropMarker = nil
        view(for: marker.row)?.setDropSlot(nil)
    }

    func setTailTargeted(_ targeted: Bool) {
        guard tailTargeted != targeted else { return }
        tailTargeted = targeted
        if targeted { clearDrop(rowID: nil) }
        view(for: "sidebar-footer")?.setTailTargeted(targeted)
    }

    private func view(for id: String) -> SidebarNativeRowView? {
        guard let row = indices[id], row < table.numberOfRows else { return nil }
        return table.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarNativeRowView
    }

    func drop(_ payload: DragPayload, onto node: TreeNode, slot: DropSlot) {
        model.drop(payload, onto: node, slot: slot)
    }

    func moveToTail(_ session: String) {
        model.setTemporary(true, session: session)
    }

    // MARK: Actions

    var openedChange: WorkspaceModel.OpenedChange? { model.openedChange }

    func contextMenu(for item: SidebarNativeItem) -> NSMenu? {
        clearDrop(rowID: nil)
        return menuProvider?(item)
    }

    func perform(_ hit: SidebarNativeRowView.Hit, on item: SidebarNativeItem, from view: SidebarNativeRowView) {
        clearDrop(rowID: nil)
        switch item {
        case let .row(snapshot):
            performRow(hit, snapshot.row, from: view)
        case let .creation(tab):
            if hit == .pendingClose { model.closePendingTab(tab.id) } else { model.selectPendingTab(tab.id, in: window) }
        case let .task(row):
            model.selectControlPlaneTask(row.task.entityId, in: window)
        case .footer:
            break
        }
    }


    private var keyboardRows: [(index: Int, id: String)] {
        items.enumerated().compactMap { index, item in
            switch item {
            case .row, .task: (index, item.id)
            default: nil
            }
        }
    }

    func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let rows = keyboardRows
        let current = window.selection.flatMap { id in rows.firstIndex { $0.id == id } }
        func select(_ position: Int) {
            guard rows.indices.contains(position) else { return }
            model.select(rows[position].id, in: window)
            table.scrollRowToVisible(rows[position].index)
        }
        let selectedRow: Tree.Row? = current.flatMap { position in
            if case let .row(snapshot) = items[rows[position].index] { return snapshot.row }
            return nil
        }
        switch (event.keyCode, modifiers) {
        case (125, []):  // ↓
            select(current.map { $0 + 1 } ?? 0)
            return true
        case (126, []):  // ↑
            select(current.map { $0 - 1 } ?? rows.count - 1)
            return true
        case (36, []), (76, []):  // ↩ opens and focuses a session or toggles a group.
            guard let row = selectedRow else { return true }
            switch row.node {
            case let .folder(folder, _): model.toggleCollapsed(folder.id, in: window)
            case let .session(session): model.open(session, in: window)
            case let .change(file, session): model.openChange(file, of: session)
            case let .subagent(task, session): model.openSubagent(task, of: session, in: window)
            default: break
            }
            return true
        case (123, []):  // ← collapses a group. From a collapsed group or a session, move to the parent group.
            guard let row = selectedRow else { return true }
            switch row.node {
            case let .folder(folder, _):
                if !folder.collapsed { model.toggleCollapsed(folder.id, in: window) }
                else if let parent = folder.parent { model.select(DragPayload.folder(parent).text, in: window) }
            case let .session(session):
                if let parent = model.layout(in: window).placement[session.id] {
                    model.select(DragPayload.folder(parent).text, in: window)
                }
            default: break
            }
            return true
        case (124, []):  // → expands the group.
            if let row = selectedRow, case let .folder(folder, _) = row.node, folder.collapsed {
                model.toggleCollapsed(folder.id, in: window)
            }
            return true
        case (51, [.command]):  // ⌘⌫ follows ⌘W, archiving agent sessions and ending other sessions.
            guard let row = selectedRow, case let .session(session) = row.node, !session.archived else { return true }
            if session.isAgentSession { model.requestArchive(session) } else { model.requestClose(session) }
            return true
        case (53, []):  // Esc returns keyboard focus to the session.
            model.focusPane()
            return true
        default:
            return false
        }
    }

    private func performRow(_ hit: SidebarNativeRowView.Hit, _ row: Tree.Row, from view: SidebarNativeRowView) {
        switch (hit, row.node) {
        case let (.row, .folder(folder, _)), let (.expandAttention, .folder(folder, _)):
            model.toggleCollapsed(folder.id, in: window)
            model.select(row.id, in: window)
        case let (.row, .session(session)): model.open(session, in: window)
        case let (.row, .change(file, session)): model.openChange(file, of: session)
        case let (.row, .subagent(task, session)): model.openSubagent(task, of: session, in: window)
        case let (.status, .session(session)): model.advanceStatus(session.id, in: window)
        case let (.status, .folder(folder, _)): model.advanceStatus(folder.id)
        case let (.documents, .session(session)): model.toggleDocuments(session, in: window)
        case let (.changes, .session(session)): model.toggleExpanded(session)
        case let (.close, .session(session)):
            if session.isAgentSession { model.requestArchive(session) } else { model.requestClose(session) }
        case let (.feedback, .session(session)): showFeedback(session: session.id, from: view)
        case let (.plus, .folder(folder, _)): model.promptForNewSession(in: folder.id, window: window)
        default: break
        }
    }

    func commitEdit(kind: SidebarNativeRowView.EditKind, text: String) {
        switch kind {
        case let .renameSession(id): model.submitRename(session: id, to: text)
        case let .note(id): model.setNote(text, for: id, in: window)
        case let .renameFolder(id): model.rename(folder: id, to: text)
        }
    }

    private func showFeedback(session: String, from view: SidebarNativeRowView) {
        let items = feedbackItems(session: session)
        guard !items.isEmpty else { return }
        SidebarFeedbackPopover.show(items: items, center: model.feedback, from: view)
    }

    // MARK: Geometry

    func resize() {
        guard !resizing else { return }
        let next = floor(scroll.contentView.bounds.width)
        guard next > 0, abs(next - width) > 0.5 else { return }
        resizing = true
        defer { resizing = false }
        width = next
        table.tableColumns.first?.width = next
        table.setFrameSize(NSSize(width: next, height: table.frame.height))
        if abs(scroll.contentView.bounds.minX) > 0.5 {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.contentView.bounds.minY))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    // AppKit may track gestures on its concurrent scrolling thread; writing an
    // anchor back during that interval can undo the user's newer motion.
    private var canRestoreAnchor: Bool { !Self.preserveNativeScroll || !nativeScrolling }

    func move(to y: CGFloat) {
        let reach = max(0, table.frame.height - scroll.contentView.bounds.height)
        positionWriteCount += 1
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(reach, max(0, y))))
        scroll.reflectScrolledClipView(scroll.contentView)
    }
}

private extension SidebarNativeItem {
    /// Same row identity as `id`, compared without building the id strings.
    func sameIdentity(as other: SidebarNativeItem) -> Bool {
        switch (self, other) {
        case let (.row(a), .row(b)):
            switch (a.row.node, b.row.node) {
            case let (.session(x), .session(y)): return x.id == y.id
            case let (.folder(x, _), .folder(y, _)): return x.id == y.id
            case let (.change(x, s), .change(y, t)): return s == t && x.path == y.path && x.repoRoot == y.repoRoot
            case let (.subagent(x, s), .subagent(y, t)): return s == t && x.id == y.id
            default: return false
            }
        case let (.creation(a), .creation(b)): return a.id == b.id
        case let (.task(a), .task(b)): return a.id == b.id
        case (.footer, .footer): return true
        default: return false
        }
    }

    /// Items whose extras (watch state, model lookups) must be re-read whenever
    /// the row is (re)displayed.
    var needsExtras: Bool {
        switch self {
        case let .row(snapshot):
            if case .session = snapshot.row.node { return true }
            return false
        default: return false
        }
    }
}

// MARK: - Feedback popover

/// AppKit version of the row's feedback popover (`WorkspaceFeedbackButton`).
@MainActor
final class SidebarFeedbackPopover: NSViewController {
    private let items: [FeedbackItem]
    private let center: FeedbackCenter
    private weak var popover: NSPopover?

    static func show(items: [FeedbackItem], center: FeedbackCenter, from view: NSView, edge: NSRectEdge = .maxX) {
        let controller = SidebarFeedbackPopover(items: items, center: center)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        controller.popover = popover
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: edge)
    }

    init(items: [FeedbackItem], center: FeedbackCenter) {
        self.items = items
        self.center = center
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        let header = NSStackView()
        header.orientation = .horizontal
        let title = NSTextField(labelWithString: "Needs Attention")
        title.font = .boldSystemFont(ofSize: MacType.list)
        let close = NSButton(title: L10n.tr("Close"), target: self, action: #selector(closePopover))
        close.bezelStyle = .rounded
        header.addArrangedSubview(title)
        header.addArrangedSubview(NSView())
        header.addArrangedSubview(close)
        stack.addArrangedSubview(header)
        header.widthAnchor.constraint(equalToConstant: 288).isActive = true
        for item in items {
            stack.addArrangedSubview(details(item))
        }
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = stack
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: 320).isActive = true
        let height = min(360, stack.fittingSize.height)
        scroll.frame = NSRect(x: 0, y: 0, width: 320, height: max(80, height))
        view = scroll
        preferredContentSize = scroll.frame.size
    }

    private func details(_ item: FeedbackItem) -> NSView {
        let box = NSStackView()
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 8
        let title = NSTextField(wrappingLabelWithString: item.title)
        title.font = .boldSystemFont(ofSize: MacType.list)
        title.preferredMaxLayoutWidth = 288
        box.addArrangedSubview(title)
        let message = NSTextField(wrappingLabelWithString: item.message)
        message.isSelectable = true
        message.preferredMaxLayoutWidth = 288
        box.addArrangedSubview(message)
        if item.occurrences > 1 {
            let count = NSTextField(labelWithString: L10n.tr("Occurrences of this issue: %lld", item.occurrences))
            count.font = .systemFont(ofSize: MacType.caption)
            count.textColor = SidebarInk.muted
            box.addArrangedSubview(count)
        }
        let buttons = NSStackView()
        buttons.orientation = .horizontal
        if let recovery = item.recoveryTitle {
            let button = SidebarClosureButton(title: recovery) { [weak self] in self?.center.recover(item.id) }
            buttons.addArrangedSubview(button)
        }
        let diagnostics = item.diagnostics
        let copy = SidebarClosureButton(title: "Copy Diagnostics") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(diagnostics, forType: .string)
        }
        buttons.addArrangedSubview(copy)
        box.addArrangedSubview(buttons)
        return box
    }

    @objc private func closePopover() { popover?.performClose(nil) }
}

@MainActor
private final class SidebarClosureButton: NSButton {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .rounded
        target = self
        action = #selector(fire)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func fire() { handler() }
}
