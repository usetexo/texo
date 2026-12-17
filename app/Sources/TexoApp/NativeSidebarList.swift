import TexoCore
import AppKit
import CEFBridge
import SwiftUI

@MainActor enum SidebarScrollActivity {
    static var isScrolling = false
}

/// AppKit owns scrolling and row reuse; the existing SwiftUI rows own their
/// controls, menus, drag destinations and accessibility content.
struct NativeSidebarList: NSViewRepresentable {
    let snapshot: SidebarListSnapshot
    let model: WorkspaceModel
    let window: WindowState
    var temporaryTargeted = false
    let content: (SidebarListSnapshot.Entry?) -> AnyView

    func makeCoordinator() -> Coordinator { Coordinator(model: model, window: window) }
    func makeNSView(context: NSViewRepresentableContext<Self>) -> NSScrollView {
        context.coordinator.scroll
    }
    func updateNSView(_ view: NSScrollView, context: NSViewRepresentableContext<Self>) {
        context.coordinator.update(snapshot, environment: context.environment, temporaryTargeted: temporaryTargeted, content: content)
    }
    static func dismantleNSView(_ view: NSScrollView, coordinator: Coordinator) { coordinator.stop() }

    @MainActor final class SidebarTableView: NSTableView {
        override var isOpaque: Bool { backgroundColor.alphaComponent >= 1 }
    }

    @MainActor final class SidebarScrollView: NSScrollView {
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

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let scroll = SidebarScrollView()
        let table = SidebarTableView()
        let model: WorkspaceModel
        let window: WindowState
        let owner = UUID()
        var snapshot: SidebarListSnapshot?
        var environment = EnvironmentValues()
        var content: ((SidebarListSnapshot.Entry?) -> AnyView)?
        var cells: [String: Cell] = [:]
        var recycledCells: [Cell] = []
        weak var lruHead: Cell?
        weak var lruTail: Cell?
        var measured: [String: CGFloat] = [:]
        var indices: [String: Int] = [:]
        var stopped = false
        var generation = 0
        var clock: UInt64 = 0
        let cacheLimit = min(512, max(32, Int(ProcessInfo.processInfo.environment["TEXO_SIDEBAR_CACHE_ROWS"] ?? "") ?? 320))
        var width: CGFloat = 0
        var pendingHeights = Set<String>()
        var heightTask = false
        var contentRevision = 0
        var configurationCount = 0
        var heightTransactionCount = 0
        private(set) var structuralUpdateCount = 0
        private var temporaryTargeted = false
        private static let skipUnchanged = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_SKIP_UNCHANGED"] != "0"
        private static let reuseChrome = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_REUSE_CHROME"] != "0"
        var boundsToken: NSObjectProtocol?
        var frameToken: NSObjectProtocol?
        var gestureToken: NSObjectProtocol?
        var gestureEndToken: NSObjectProtocol?
        private var resizing = false
        private(set) var nativeScrolling = false
        private(set) var positionWriteCount = 0
        private static let preserveNativeScroll = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_PRESERVE_NATIVE_SCROLL"] != "0"

        init(model: WorkspaceModel, window: WindowState) {
            self.model = model; self.window = window
            super.init()
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.hasHorizontalScroller = false
            scroll.horizontalScrollElasticity = .none
            let sidebarBg = NSColor(AppTheme.sidebar)
            scroll.drawsBackground = true
            scroll.backgroundColor = sidebarBg
            let column = NSTableColumn(identifier: .init("sidebar"))
            column.resizingMask = .autoresizingMask
            table.addTableColumn(column)
            table.headerView = nil
            table.style = .plain
            table.backgroundColor = sidebarBg
            table.intercellSpacing = NSSize(width: 0, height: 1)
            table.selectionHighlightStyle = .none
            table.focusRingType = .none
            table.usesAutomaticRowHeights = false
            table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
            table.delegate = self; table.dataSource = self
            scroll.documentView = table
            scroll.contentView.drawsBackground = true
            scroll.contentView.backgroundColor = sidebarBg
            model.windowCoordinator.host(for: window).bindSidebarScroll(owner: owner) { [weak scroll] in
                scroll?.contentView.bounds.minY ?? 0
            }
            scroll.contentView.postsBoundsChangedNotifications = true
            scroll.contentView.postsFrameChangedNotifications = true
            scroll.onViewportResize = { [weak self] in self?.resize() }
            boundsToken = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                object: scroll.contentView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resize() }
            }
            frameToken = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
                object: scroll.contentView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resize() }
            }
            gestureToken = NotificationCenter.default.addObserver(forName: NSScrollView.willStartLiveScrollNotification,
                object: scroll, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if !self.nativeScrolling { CTXChromium.setTranscriptScrollActive(true) }
                    SidebarScrollActivity.isScrolling = true
                    self.nativeScrolling = true
                    self.generation += 1
                }
            }
            gestureEndToken = NotificationCenter.default.addObserver(forName: NSScrollView.didEndLiveScrollNotification,
                object: scroll, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.nativeScrolling { CTXChromium.setTranscriptScrollActive(false) }
                    SidebarScrollActivity.isScrolling = false
                    self.nativeScrolling = false
                }
            }
        }

        func stop() {
            stopped = true
            generation += 1
            scroll.onViewportResize = nil
            boundsToken.map(NotificationCenter.default.removeObserver)
            frameToken.map(NotificationCenter.default.removeObserver)
            gestureToken.map(NotificationCenter.default.removeObserver)
            gestureEndToken.map(NotificationCenter.default.removeObserver)
            if nativeScrolling {
                CTXChromium.setTranscriptScrollActive(false)
                SidebarScrollActivity.isScrolling = false
            }
            nativeScrolling = false
            model.windowCoordinator.host(for: window).unbindSidebarScroll(owner: owner)
            cells.removeAll()
            recycledCells.removeAll()
            lruHead = nil
            lruTail = nil
        }

        func update(_ next: SidebarListSnapshot, environment: EnvironmentValues, temporaryTargeted: Bool = false,
                    content: @escaping (SidebarListSnapshot.Entry?) -> AnyView) {
            let previous = snapshot
            let targetChanged = self.temporaryTargeted != temporaryTargeted
            self.temporaryTargeted = temporaryTargeted
            let sectionChanged = targetChanged || previous?.workspaceID != next.workspaceID
                || previous?.sectionRevision != next.sectionRevision || previous?.placed != next.placed
            let footerChanged = previous?.hasTemporaryRows != next.hasTemporaryRows
            if Self.skipUnchanged, previous == next, next.scrollTarget == nil,
               self.environment.colorScheme == environment.colorScheme {
                self.environment = environment
                self.content = content
                // Local drag state is explicit; stable chrome keeps its hosting
                // tree, menus and measurements across unrelated model events.
                if !Self.reuseChrome || sectionChanged, let cell = cells["temporary-section"], let row = index(of: "temporary-section") {
                    configure(cell, row: row, force: true)
                }
                if !Self.reuseChrome, let cell = cells["sidebar-footer"], let row = index(of: "sidebar-footer") {
                    configure(cell, row: row, force: true)
                }
                resize()
                return
            }
            if let previous, previous.workspaceID == next.workspaceID,
               previous.entries.map(\.id) == next.entries.map(\.id), next.scrollTarget == nil,
               self.environment.colorScheme == environment.colorScheme {
                // Content-only updates retain geometry, indices and native rows.
                // No whole-list height scan or layout transaction on a status tick.
                let y = scroll.contentView.bounds.minY
                let anchorRow = canRestoreAnchor ? table.row(at: NSPoint(x: 0, y: y)) : -1
                let anchor = anchorRow >= 0 ? id(at: anchorRow) : nil
                let anchorInset = anchorRow >= 0 ? y - table.rect(ofRow: anchorRow).minY : 0
                let changed = next.entries.indices.filter { previous.entries[$0] != next.entries[$0] }
                let oldHeights = Dictionary(uniqueKeysWithValues: changed.map {
                    ($0, tableView(table, heightOfRow: $0))
                })
                snapshot = next; self.environment = environment; self.content = content
                for row in changed where !needsDynamicMeasurement(next.entries[row]) {
                    measured[next.entries[row].id] = nil
                }
                for (id, cell) in cells {
                    guard let row = index(of: id) else { continue }
                    let force = id == "temporary-section" ? sectionChanged || !Self.reuseChrome
                        : id == "sidebar-footer" && (footerChanged || !Self.reuseChrome)
                    if force || cell.entry != entry(at: row) || cell.dependencies != dependencies(for: entry(at: row)) {
                        configure(cell, row: row, force: force)
                    }
                }
                let resized = IndexSet(changed.filter { oldHeights[$0] != tableView(table, heightOfRow: $0) })
                if !resized.isEmpty {
                    table.noteHeightOfRows(withIndexesChanged: resized)
                    if canRestoreAnchor, let anchor, let row = index(of: anchor) {
                        table.layoutSubtreeIfNeeded()
                        move(to: table.rect(ofRow: row).minY + anchorInset)
                    }
                }
                resize()
                return
            }
            structuralUpdateCount += 1
            let workspaceChanged = previous?.workspaceID != next.workspaceID
            let oldIDs = (previous?.entries.map(\.id) ?? []) + ["sidebar-footer"]
            let newIDs = next.entries.map(\.id) + ["sidebar-footer"]
            let y = scroll.contentView.bounds.minY
            let anchorRow = canRestoreAnchor ? table.row(at: NSPoint(x: 0, y: y)) : -1
            let anchor = anchorRow >= 0 ? id(at: anchorRow) : nil
            let anchorInset = anchorRow >= 0 ? y - table.rect(ofRow: anchorRow).minY : 0
            if self.environment.colorScheme != environment.colorScheme {
                contentRevision += 1
                let sidebarColor = NSColor(AppTheme.sidebar)
                scroll.backgroundColor = sidebarColor
                scroll.contentView.backgroundColor = sidebarColor
                table.backgroundColor = sidebarColor
            }
            let oldHeights = Dictionary(uniqueKeysWithValues: oldIDs.enumerated().map {
                ($0.element, tableView(table, heightOfRow: $0.offset))
            })
            snapshot = next; self.environment = environment; self.content = content
            let valid = Set(next.entries.map(\.id) + ["sidebar-footer"])
            for (key, cell) in cells where !valid.contains(key) {
                lruDetach(cell)
                cells.removeValue(forKey: key)
                cell.generation &+= 1
                let recyclable = canRecycle(cell.entry)
                cell.entry = nil
                cell.rowKey = ""
                cell.isEditingRow = false
                if recyclable, cell.superview == nil, recycledCells.count < Self.recycledCellLimit {
                    recycledCells.append(cell)
                }
            }
            measured = measured.filter { valid.contains($0.key) }
            let previousEntries = Dictionary(uniqueKeysWithValues: (previous?.entries ?? []).map { ($0.id, $0) })
            for entry in next.entries where previousEntries[entry.id] != entry && !needsDynamicMeasurement(entry) {
                measured[entry.id] = nil
            }
            indices = Dictionary(uniqueKeysWithValues: next.entries.enumerated().map { ($0.element.id, $0.offset) })
            indices["sidebar-footer"] = next.entries.count
            if previous == nil || workspaceChanged {
                table.reloadData()
            } else if oldIDs != newIDs {
                // Keep retained rows mounted. reloadData would end an active
                // rename/note editor when an unrelated session arrives.
                let difference = newIDs.difference(from: oldIDs)
                let removals = IndexSet(difference.compactMap {
                    if case .remove(let index, _, _) = $0 { return index }; return nil
                })
                let insertions = IndexSet(difference.compactMap {
                    if case .insert(let index, _, _) = $0 { return index }; return nil
                })
                table.beginUpdates()
                if !removals.isEmpty { table.removeRows(at: removals, withAnimation: []) }
                if !insertions.isEmpty { table.insertRows(at: insertions, withAnimation: []) }
                table.endUpdates()
            }
            for (id, cell) in cells {
                guard let index = index(of: id) else { continue }
                configure(cell, row: index, force: entry(at: index).map {
                    if case .temporaryHeader = $0 { return !Self.reuseChrome || sectionChanged }; return false
                } ?? (!Self.reuseChrome || footerChanged))
            }
            let changed = IndexSet(newIDs.enumerated().compactMap { index, id in
                oldHeights[id].map { $0 != tableView(table, heightOfRow: index) } == true ? index : nil
            })
            if !changed.isEmpty { table.noteHeightOfRows(withIndexesChanged: changed) }
            if !workspaceChanged, next.scrollTarget == nil, oldIDs != newIDs, canRestoreAnchor,
               let anchor, let row = index(of: anchor) {
                table.layoutSubtreeIfNeeded()
                move(to: table.rect(ofRow: row).minY + anchorInset)
            }
            resize()
            if workspaceChanged || next.scrollTarget != nil {
                generation += 1
                let generation = generation
                let saved = workspaceChanged ? model.sidebarScroll(of: next.workspaceID) : nil
                let target = next.scrollTarget
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == generation else { return }
                    self.table.layoutSubtreeIfNeeded()
                    if let target, let index = self.index(of: target) {
                        let rect = self.table.rect(ofRow: index)
                        self.move(to: rect.midY - self.scroll.contentView.bounds.height / 2)
                    } else if let saved { self.move(to: saved) }
                    else if workspaceChanged {
                        let selected = next.entries.firstIndex {
                            if case .row(let row) = $0 { return row.selected }; return false
                        }
                        self.move(to: selected.map { self.table.rect(ofRow: $0).minY } ?? 0)
                    }
                    if let target, self.model.scrollTarget == target { self.model.scrollTarget = nil }
                }
            }
        }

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
            measured.removeAll()
            for (id, cell) in cells {
                if let row = index(of: id) { configure(cell, row: row) }
            }
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<numberOfRows(in: table)))
        }

        func numberOfRows(in tableView: NSTableView) -> Int { (snapshot?.entries.count ?? 0) + 1 }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
        func index(of id: String) -> Int? {
            indices[id]
        }
        func id(at row: Int) -> String {
            guard let snapshot, row < snapshot.entries.count else { return "sidebar-footer" }
            return snapshot.entries[row].id
        }
        func entry(at row: Int) -> SidebarListSnapshot.Entry? {
            guard let snapshot, row < snapshot.entries.count else { return nil }
            return snapshot.entries[row]
        }
        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            if let height = measured[id(at: row)] { return height }
            switch entry(at: row) {
            case .row(let row):
                return RowView.height(for: row)
            case .creation, .task: return 31
            case .temporaryHeader: return 55
            case nil: return snapshot?.hasTemporaryRows == true ? 160 : 300
            }
        }
        private static let recycledCellLimit = 48

        private func isCellEditing(_ cell: Cell) -> Bool {
            if cell.isEditingRow { return true }
            if case .row(let row) = cell.entry {
                return row.session?.renaming == true || row.session?.noting == true || row.folder?.renaming == true
            }
            return false
        }

        enum RecycleKind: Equatable {
            case session, folder, change, subagent, creation
        }

        private func recycleKind(for entry: SidebarListSnapshot.Entry?) -> RecycleKind? {
            switch entry {
            case let .row(row):
                switch row.row.node {
                case .session: return .session
                case .folder: return .folder
                case .change: return .change
                case .subagent: return .subagent
                case .external: return nil
                }
            case .creation, .task:
                return .creation
            case .temporaryHeader, nil:
                return nil
            }
        }

        private func canRecycle(_ entry: SidebarListSnapshot.Entry?) -> Bool {
            recycleKind(for: entry) != nil
        }

        private func dequeueRecycledCell(for targetKind: RecycleKind?) -> Cell? {
            guard let targetKind, !recycledCells.isEmpty else { return nil }
            if let exact = recycledCells.lastIndex(where: { $0.recycleKind == targetKind }) {
                return recycledCells.remove(at: exact)
            }
            return recycledCells.popLast()
        }

        private func fixedContentHeight(for entry: SidebarListSnapshot.Entry?, at rowIndex: Int) -> CGFloat? {
            switch entry {
            case let .row(row):
                if case .external = row.row.node { return nil }
                return tableView(table, heightOfRow: rowIndex)
            case .creation, .task:
                return tableView(table, heightOfRow: rowIndex)
            case .temporaryHeader, nil:
                return nil
            }
        }

        @ViewBuilder
        private func framedContent<Content: View>(_ content: Content, width: CGFloat, fixedHeight: CGFloat?) -> some View {
            if let fixedHeight {
                content.frame(width: width, height: fixedHeight, alignment: .leading)
            } else {
                content
                    .frame(width: width, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        private func lruDetach(_ cell: Cell) {
            let prev = cell.lruPrev
            let next = cell.lruNext
            if let prev { prev.lruNext = next } else if lruHead === cell { lruHead = next }
            if let next { next.lruPrev = prev } else if lruTail === cell { lruTail = prev }
            cell.lruPrev = nil
            cell.lruNext = nil
        }

        private func lruTouch(_ cell: Cell) {
            if lruTail === cell { return }
            lruDetach(cell)
            cell.lruPrev = lruTail
            cell.lruNext = nil
            lruTail?.lruNext = cell
            lruTail = cell
            if lruHead == nil { lruHead = cell }
        }

        private func evictOneLRU(excludingKey id: String, returnIfRecyclableFor targetEntry: SidebarListSnapshot.Entry?) -> Cell? {
            let targetKind = recycleKind(for: targetEntry)
            var fallbackVictim: Cell?
            var cursor = lruHead
            var remaining = cells.count
            while let victim = cursor, remaining > 0 {
                remaining -= 1
                let next = victim.lruNext
                guard victim.superview == nil,
                      !victim.rowKey.isEmpty,
                      cells[victim.rowKey] === victim,
                      victim.rowKey != id,
                      !isCellEditing(victim) else {
                    if victim.rowKey.isEmpty || cells[victim.rowKey] !== victim {
                        lruDetach(victim)
                    }
                    cursor = next
                    continue
                }
                if let targetKind {
                    let vKind = recycleKind(for: victim.entry)
                    if vKind == targetKind {
                        return finalizeEviction(victim, targetRecyclable: true)
                    }
                    if fallbackVictim == nil { fallbackVictim = victim }
                    cursor = next
                    continue
                }
                return finalizeEviction(victim, targetRecyclable: false)
            }
            if let fallbackVictim {
                return finalizeEviction(fallbackVictim, targetRecyclable: targetKind != nil)
            }
            return nil
        }

        private func finalizeEviction(_ victim: Cell, targetRecyclable: Bool) -> Cell? {
            lruDetach(victim)
            cells.removeValue(forKey: victim.rowKey)
            let victimKind = recycleKind(for: victim.entry)
            if let victimKind { victim.recycleKind = victimKind }
            victim.generation &+= 1
            victim.entry = nil
            victim.rowKey = ""
            victim.isEditingRow = false
            if targetRecyclable, victimKind != nil {
                return victim
            }
            if victimKind != nil, recycledCells.count < Self.recycledCellLimit {
                recycledCells.append(victim)
            }
            return nil
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let id = id(at: row)
            let targetEntry = entry(at: row)
            let targetKind = recycleKind(for: targetEntry)
            let cell: Cell
            if let existing = cells[id] {
                cell = existing
            } else {
                var reused: Cell?
                if cells.count >= cacheLimit {
                    reused = evictOneLRU(excludingKey: id, returnIfRecyclableFor: targetEntry)
                }
                if let exact = reused, exact.recycleKind == targetKind {
                    cell = exact
                } else {
                    if let candidate = reused, candidate.recycleKind != nil, recycledCells.count < Self.recycledCellLimit {
                        recycledCells.append(candidate)
                        reused = nil
                    }
                    if let pooled = dequeueRecycledCell(for: targetKind) {
                        cell = pooled
                    } else if let fallback = reused {
                        cell = fallback
                    } else {
                        cell = Cell()
                    }
                }
                cell.rowKey = id
                cells[id] = cell
            }
            clock += 1; cell.lastUse = clock
            lruTouch(cell)
            configure(cell, row: row)
            while cells.count > cacheLimit {
                let before = cells.count
                _ = evictOneLRU(excludingKey: id, returnIfRecyclableFor: nil)
                if cells.count >= before { break }
            }
            return cell
        }

        private func needsDynamicMeasurement(_ entry: SidebarListSnapshot.Entry?) -> Bool {
            switch entry {
            case .row:
                return false
            case .temporaryHeader:
                return true
            case .creation, .task, nil:
                return false
            }
        }

        func configure(_ cell: Cell, row: Int, force: Bool = false) {
            guard let content else { return }
            let id = id(at: row), entry = entry(at: row)
            let dependencies = dependencies(for: entry)
            let width = max(1, floor(scroll.contentView.bounds.width))
            guard force || cell.configuredWidth != width || cell.entry != entry
                || cell.contentRevision != contentRevision || cell.dependencies != dependencies else { return }
            configurationCount += 1
            cell.generation += 1
            let generation = cell.generation
            cell.configuredWidth = width; cell.contentRevision = contentRevision
            cell.entry = entry
            if let rk = recycleKind(for: entry) { cell.recycleKind = rk }
            cell.dependencies = dependencies
            cell.isEditingRow = if case let .row(snap) = entry {
                snap.session?.renaming == true || snap.session?.noting == true || snap.folder?.renaming == true
            } else {
                false
            }
            var badgeWidth: CGFloat = 0
            if case let .row(snap) = entry, case let .folder(folder, _) = snap.row.node,
               !cell.isEditingRow, let label = snap.row.attention.label {
                badgeWidth = cell.showAttention(label, failed: snap.row.attention.kind == .failed,
                    width: width) { [weak self] in
                        guard let self else { return }
                        self.model.toggleCollapsed(folder.id, in: self.window)
                        self.model.select(id, in: self.window)
                    }
            } else {
                cell.hideAttention()
            }
            let fixedHeight = fixedContentHeight(for: entry, at: row)
            let body = framedContent(
                content(entry).environment(\.self, environment),
                width: max(1, width - badgeWidth),
                fixedHeight: fixedHeight
            )
            // Ordinary rows already share their exact height with RowView and
            // drag/drop. Only external content and the section header need a
            // geometry observer; scrolling must not remeasure every plain row.
            let measuresContent = needsDynamicMeasurement(entry)
            if measuresContent {
                cell.host.rootView = AnyView(body.onGeometryChange(for: CGSize.self) { $0.size } action: { [weak self, weak cell] size in
                    guard let self, !self.stopped, let cell, self.cells[id] === cell, cell.generation == generation,
                          size.height.isFinite,
                          abs(size.width - max(1, floor(self.scroll.contentView.bounds.width))) < 0.5 else { return }
                    let height = max(1, ceil(size.height))
                    guard self.measured[id] != height else { return }
                    guard let row = self.index(of: id) else { return }
                    let previous = self.tableView(self.table, heightOfRow: row)
                    self.measured[id] = height
                    guard previous != height else { return }
                    self.pendingHeights.insert(id)
                    self.scheduleHeights()
                }.id(id))
            } else {
                cell.host.rootView = cell.isEditingRow ? AnyView(body.id(id)) : AnyView(body)
            }
            // NSTableView owns the cell frame. Predicting the new host height
            // here would apply the same delta again through autoresizing when
            // the table resizes its cell (31 -> 46 could produce a 61pt host).
            cell.host.frame = cell.bounds
        }

        private func dependencies(for entry: SidebarListSnapshot.Entry?) -> RowDependencies {
            RowDependencies()
        }

        func scheduleHeights() {
            guard !heightTask else { return }
            heightTask = true
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.stopped else { return }
                self.heightTask = false
                self.heightTransactionCount += 1
                let y = self.scroll.contentView.bounds.minY
                let row = self.canRestoreAnchor ? self.table.row(at: NSPoint(x: 0, y: y)) : -1
                let anchor = row >= 0 ? self.id(at: row) : nil
                let inset = row >= 0 ? y - self.table.rect(ofRow: row).minY : 0
                let indices = IndexSet(self.pendingHeights.compactMap { self.index(of: $0) })
                self.pendingHeights.removeAll()
                self.table.noteHeightOfRows(withIndexesChanged: indices)
                self.table.layoutSubtreeIfNeeded()
                if self.canRestoreAnchor, let anchor, let row = self.index(of: anchor) {
                    self.move(to: self.table.rect(ofRow: row).minY + inset)
                }
            }
        }
        // AppKit may track gestures on its concurrent scrolling thread. The
        // main-thread clip bounds can lag the displayed position; writing an
        // anchor back during that interval can undo the user's newer motion.
        // Explicit workspace/row navigation still uses its existing path.
        private var canRestoreAnchor: Bool { !Self.preserveNativeScroll || !nativeScrolling }
        func move(to y: CGFloat) {
            let reach = max(0, table.frame.height - scroll.contentView.bounds.height)
            positionWriteCount += 1
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(reach, max(0, y))))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    struct RowDependencies: Equatable {}
    final class Cell: NSView {
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        var rowKey: String = ""
        var isEditingRow = false
        var recycleKind: Coordinator.RecycleKind?
        weak var lruPrev: Cell?
        weak var lruNext: Cell?
        var entry: SidebarListSnapshot.Entry?
        var lastUse: UInt64 = 0
        var configuredWidth: CGFloat = 0
        var contentRevision = -1
        var dependencies = RowDependencies()
        var generation = 0
        private var attentionButton: NSButton?
        private var attentionWidth: CGFloat = 0
        private var openFolder: (() -> Void)?

        func showAttention(_ text: String, failed: Bool, width: CGFloat, action: @escaping () -> Void) -> CGFloat {
            let button = attentionButton ?? NSButton(title: "", target: self, action: #selector(expandFolder))
            if attentionButton == nil {
                button.isBordered = false
                button.font = .monospacedDigitSystemFont(ofSize: MacType.caption, weight: .semibold)
                addSubview(button)
                attentionButton = button
            }
            button.title = text
            button.contentTintColor = NSColor(failed ? AppTheme.stateFailed : AppTheme.stateWaiting)
            button.setAccessibilityLabel(text + L10n.tr(", expand group"))
            button.isHidden = false
            attentionWidth = min(width * 0.6, ceil(button.intrinsicContentSize.width) + 8)
            openFolder = action
            needsDisplay = true
            needsLayout = true
            return attentionWidth
        }

        func hideAttention() {
            guard attentionWidth != 0 else { return }
            attentionButton?.isHidden = true
            attentionWidth = 0
            openFolder = nil
            needsDisplay = true
            needsLayout = true
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard attentionWidth > 0, case let .row(snapshot) = entry, snapshot.selected else { return }
            let leading = CGFloat(snapshot.row.depth) * SidebarRowMetrics.indent
            let selection = NSRect(x: leading, y: 0, width: max(0, bounds.width - leading), height: bounds.height)
            NSColor(AppTheme.surfaceSelected).setFill()
            NSBezierPath(roundedRect: selection, xRadius: MacRadius.medium, yRadius: MacRadius.medium).fill()
        }

        @objc private func expandFolder() { openFolder?() }

        init() {
            super.init(frame: .zero)
            host.sizingOptions = []; host.safeAreaRegions = []
            host.autoresizingMask = [.width, .height]
            addSubview(host)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func layout() {
            let body = NSRect(x: 0, y: 0, width: max(1, bounds.width - attentionWidth), height: bounds.height)
            if host.frame != body { host.frame = body }
            if attentionWidth > 0 {
                attentionButton?.frame = NSRect(x: body.maxX, y: 0, width: attentionWidth, height: bounds.height)
            }
            super.layout()
        }
    }
}
