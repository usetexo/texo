import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// ```
///
enum DragGapProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }


        guard let short = shortModel() else {
            check(false, "短列表造得出来")
            return false
        }
        let rig = Rig(model: short.model, size: NSSize(width: 280, height: 900))
        defer { rig.dismiss() }
        let base = rig.visibleGaps()
        print("  （\(short.model.rows.count) 行，拖之前视口里的空白带：\(describe(base))）")

        func step(_ what: String, shot: String, _ act: () -> Void) {
            act()
            rig.settle()
            let after = rig.visibleGaps()
            let fresh = newGaps(base, after)
            print("  （\(what)之后：\(describe(after))，共 \(short.model.rows.count) 行）")
            check(fresh.isEmpty, "\(what)，列表里没有多出空白", "多出 \(describe(fresh))")
            rig.shoot(shot)
        }
        let model = short.model
        step("丙挪到甲前面", shot: "draggap-1-before-a") {
            if let a = model.rows.first(where: { $0.id == DragPayload.folder(short.groups[0]).text }) {
                model.drop(.folder(short.groups[2]), onto: a.node, slot: .before)
            }
        }
        step("乙挪到最外层", shot: "draggap-2-to-root") {
            model.drop(.folder(short.groups[1]), onto: nil, slot: .into)
        }
        step("乙挪回分组", shot: "draggap-3-back") {
            if let f = model.rows.first(where: { $0.id == DragPayload.folder(short.folder).text }) {
                model.drop(.folder(short.groups[1]), onto: f.node, slot: .into)
            }
        }
        step("甲挪到丙后面", shot: "draggap-4-after-c") {
            if let c = model.rows.first(where: { $0.id == DragPayload.folder(short.groups[2]).text }) {
                model.drop(.folder(short.groups[0]), onto: c.node, slot: .after)
            }
        }
        let ids = model.rows.map(\.id)
        check(Set(ids).count == ids.count, "树里的行身份没有重复", "\(ids)")
        rig.dismiss()


        guard let long = longModel() else {
            check(false, "长列表造得出来")
            return false
        }
        let longRig = Rig(model: long.model, size: NSSize(width: 280, height: 520))
        defer { longRig.dismiss() }
        long.model.scrollTarget = DragPayload.folder(long.groups[8]).text
        longRig.settle(0.8)
        print("  （长列表 \(long.model.rows.count) 行，滚动偏移 \(longRig.scrollOffset)）")
        let longBefore = longRig.visibleGaps()
        check(longBefore.isEmpty, "滚到中间时视口里没有空白带", describe(longBefore))
        longRig.shoot("draggap-5-long-before")

        if let (from, to) = longRig.twoVisibleGroups() {
            let landed = longRig.realDrag(.folder(from), ontoRow: to, fraction: 0.1)
            check(landed, "真拖那一下落点收下了")
            longRig.settle(0.6)
            let after = longRig.visibleGaps()
            print("  （真拖挪完之后视口里的空白带：\(describe(after))，顺序 \(longRig.orderOfGroups())）")
            check(after.isEmpty, "真拖挪一个子分组之后视口里没有多出空白", describe(after))
            longRig.shoot("draggap-6-long-after-realdrag")
        } else {
            check(false, "视口里找得到两个子分组")
        }
        if let (from, _) = longRig.twoVisibleGroups() {
            long.model.drop(.folder(from), onto: nil, slot: .into)
            longRig.settle(0.6)
            let after = longRig.visibleGaps()
            print("  （挪到最外层之后视口里的空白带：\(describe(after))）")
            check(after.isEmpty, "长列表里挪一个子分组到最外层，视口里没有多出空白", describe(after))
            longRig.shoot("draggap-7-long-to-root")
        }

        return ok
    }

    @MainActor
    static func runReal() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let real = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".texo")
        let fm = FileManager.default
        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }
        let icons = home.appendingPathComponent("favicons")
        try? fm.removeItem(at: icons)
        try? fm.copyItem(at: real.appendingPathComponent("favicons"), to: icons)
        for name in ["web-credentials.json", "web-vault.key", "machine-id", "workspaces.json", "remotes.json"] {
            try? fm.removeItem(at: home.appendingPathComponent(name))
            try? fm.copyItem(at: real.appendingPathComponent(name), to: home.appendingPathComponent(name))
        }
        let vaultDB=real.appendingPathComponent("web-credentials.sqlite3")
        if fm.fileExists(atPath:vaultDB.path) {
            do {try LocalSQLiteSnapshot.copy(from:vaultDB,to:home.appendingPathComponent("web-credentials.sqlite3"))}
            catch {print("✗ 无法创建保险库一致快照：\(error)");return false}
        } else if fm.fileExists(atPath:vaultDB.appendingPathExtension("migrated").path) {
            print("✗ 迁移后的保险库缺失，拒绝旧 JSON 快照");return false
        }
        guard let objects = CoreStateSnapshot.objects(root: real.path)
        else {
            print("✗ 读不到 ~/.texo 的当前会话账本")
            return false
        }
        let sessions: [Session] = objects.compactMap { object in
            guard let data = try? JSONSerialization.data(
                withJSONObject: ["seq": 1, "res": "session", "session": object]
            ), let line = String(data: data, encoding: .utf8),
               case let .response(_, .session(session))? = try? BrokerDecoder.decode(line: line)
            else { return nil }
            return session
        }
        let model = WorkspaceModel()
        model.ingestForProbe(sessions)
        model.favicons.prefetch(sessions: sessions.compactMap { s in s.url.map { (id: s.id, url: $0) } })
        let folders = model.layout.folders
        print("  （工作区「\(model.workspaces[model.workspaces.currentID]?.name ?? "?")」，会话 \(model.currentSessions.count)/\(sessions.count) 条，分组 \(folders.count) 个）")

        func siblings(of folder: SidebarLayout.Folder) -> [SidebarLayout.Folder] {
            folders.filter { $0.id != folder.id && $0.parent == folder.parent }
        }
        let wanted = ProcessInfo.processInfo.environment["TEXO_FOLDER"]
        guard let target = folders.first(where: { folder in
            wanted.map { folder.name.contains($0) } ?? !siblings(of: folder).isEmpty
        }) else {
            print("✗ 当前工作区里没有\(wanted.map { "名字含「\($0)」的" } ?? "有同级的")分组；有的是 \(folders.map(\.name))")
            return false
        }
        let container = target.parent
        let peers = siblings(of: target)
        print("  （靶子「\(target.name)」在容器 \(container ?? "最外层")，同级分组 \(peers.map(\.name))）")

        let rig = Rig(model: model, size: NSSize(width: 300, height: 760))
        defer { rig.dismiss() }
        _ = ProbeSupport.waitFor(timeout: 20) {
            model.rows.contains { if case .external = $0.node { true } else { false } }
        }
        rig.settle(1.0)
        let externals = model.rows.filter { if case .external = $0.node { true } else { false } }.count
        print("  （树 \(model.rows.count) 行，其中外部行 \(externals)）")
        var seenIDs: [String: Int] = [:]
        for row in model.rows { seenIDs[row.id, default: 0] += 1 }
        let dupes = seenIDs.filter { $0.value > 1 }
        print("  （重复的行 id：\(dupes.isEmpty ? "无" : dupes.map { "\($0.key)×\($0.value)" }.joined(separator: " "))）")
        check(dupes.isEmpty, "行身份一个都不重复", "\(dupes)")
        if let at = model.rows.firstIndex(where: { $0.id == DragPayload.folder(target.id).text }) {
            for i in max(at - 2, 0)..<min(at + 10, model.rows.count) {
                let row = model.rows[i]
                let kind: String
                switch row.node {
                case let .folder(f, _): kind = "folder「\(f.name)」"
                case let .session(s): kind = "session「\(s.displayName)」"
                case let .change(f, _): kind = "change \(f.path)"
                case let .subagent(t, _): kind = "subagent \(t.displayTitle)"
                case let .external(e): kind = "external \(e.id) container=\(e.container ?? "nil")"
                }
                print("    [\(i)] depth \(row.depth) \(kind) id=\(row.id)")
            }
        }
        model.scrollTarget = DragPayload.folder(target.id).text
        rig.settle(1.0)
        let before = rig.visibleGaps()
        print("  （拖之前视口里的空白带：\(describe(before))，滚动偏移 \(rig.scrollOffset)）")
        check(before.isEmpty, "还没拖，视口里就不该有整行的空白", describe(before))
        rig.shoot("draggapreal-0-before")

        func step(_ what: String, shot: String, _ act: () -> Void) {
            act()
            rig.settle(0.8)
            let after = rig.visibleGaps()
            print("  （\(what)之后：视口空白带 \(describe(after))，树 \(model.rows.count) 行，滚动偏移 \(rig.scrollOffset)）")
            check(newGaps(before, after).isEmpty, "\(what)，视口里没有多出空白", describe(newGaps(before, after)))
            rig.shoot(shot)
        }
        if let sibling = peers.first,
           let row = model.rows.first(where: { $0.id == DragPayload.folder(sibling.id).text }) {
            step("挪到同级「\(sibling.name)」前面", shot: "draggapreal-1-before-sibling") {
                model.drop(.folder(target.id), onto: row.node, slot: .before)
            }
            if let row2 = model.rows.first(where: { $0.id == DragPayload.folder(sibling.id).text }) {
                step("挪到同级「\(sibling.name)」后面", shot: "draggapreal-2-after-sibling") {
                    model.drop(.folder(target.id), onto: row2.node, slot: .after)
                }
            }
        }
        step("挪到最外层", shot: "draggapreal-3-to-root") {
            model.drop(.folder(target.id), onto: nil, slot: .into)
        }
        if let container, let row = model.rows.first(where: { $0.id == DragPayload.folder(container).text }) {
            step("挪回原来的分组", shot: "draggapreal-4-back") {
                model.drop(.folder(target.id), onto: row.node, slot: .into)
            }
        }
        if let (_, to) = rig.twoVisibleGroups(excluding: target.id, nestedOnly: false) {
            let landed = rig.realDrag(.folder(target.id), ontoRow: to, fraction: 0.1)
            check(landed, "真拖那一下落点收下了")
            rig.settle(0.8)
            let after = rig.visibleGaps()
            print("  （真拖之后：视口空白带 \(describe(after))）")
            check(newGaps(before, after).isEmpty, "真拖之后视口里没有多出空白", describe(newGaps(before, after)))
            rig.shoot("draggapreal-5-realdrag")
        }
        return ok
    }

    typealias Gap = (top: CGFloat, height: CGFloat)

    private static func describe(_ gaps: [Gap]) -> String {
        gaps.isEmpty ? "无" : gaps.map { String(format: "%.0f+%.0f", $0.top, $0.height) }.joined(separator: " ")
    }

    private static func newGaps(_ before: [Gap], _ after: [Gap]) -> [Gap] {
        after.filter { gap in
            !before.contains { abs($0.top - gap.top) <= 2 && abs($0.height - gap.height) <= 2 }
        }
    }


    @MainActor
    private static func makeGroups(
        _ model: WorkspaceModel, named names: [(String, String?)], firstSession: inout Int, prefix: String
    ) -> [String]? {
        var groups: [String] = []
        var all: [Session] = []
        for (name, parent) in names {
            model.newFolder(under: parent)
            guard let id = model.renaming else { return nil }
            model.rename(folder: id, to: name)
            groups.append(id)
            for k in 0..<2 {
                firstSession += 1
                guard let session = ProbeSupport.fakeSession(
                    id: String(format: "%@%05d", prefix, firstSession), socket: "/tmp/gap\(prefix)\(firstSession).sock",
                    pid: UInt32(1000 + firstSession), title: "\(name) 的会话 \(k + 1)", createdAt: UInt64(firstSession)
                ) else { return nil }
                all.append(session)
                model.layout.placement[session.id] = id
            }
        }
        model.ingestForProbe(all)
        model.selection = nil
        return groups
    }

    @MainActor
    private static func shortModel() -> (model: WorkspaceModel, folder: String, groups: [String])? {
        let model = WorkspaceModel()
        model.workspaces = Workspaces(list: [Workspace(id: "probe-short", name: "甲工作区")])
        var layout = SidebarLayout()
        let folder = layout.addFolder(name: "一个分组", id: "grp")
        model.layout = layout
        var n = 0
        guard let groups = makeGroups(
            model, named: [("网络页面问题修复", folder), ("track 崩溃问题修复", folder), ("SaaS 版本发布", folder), ("最外层那组", nil)],
            firstSession: &n, prefix: "s"
        ) else { return nil }
        guard let loose1 = ProbeSupport.fakeSession(id: "loose1", socket: "/tmp/l1.sock", pid: 900, title: "散着的一", createdAt: 900),
              let loose2 = ProbeSupport.fakeSession(id: "loose2", socket: "/tmp/l2.sock", pid: 901, title: "散着的二", createdAt: 901)
        else { return nil }
        model.ingestForProbe([loose1, loose2])
        return (model, folder, groups)
    }

    @MainActor
    private static func longModel() -> (model: WorkspaceModel, groups: [String])? {
        let model = WorkspaceModel()
        model.workspaces = Workspaces(list: [Workspace(id: "probe-long", name: "长工作区")])
        var layout = SidebarLayout()
        var names: [(String, String?)] = []
        for f in 0..<3 {
            let folder = layout.addFolder(name: "第 \(f + 1) 组", id: "grp-\(f)")
            for k in 0..<6 { names.append(("第 \(f + 1) 组的小组 \(k + 1)", folder)) }
        }
        model.layout = layout
        var n = 0
        guard let groups = makeGroups(model, named: names, firstSession: &n, prefix: "L") else { return nil }
        return (model, groups)
    }


    @MainActor
    private final class Rig {
        let window: NSWindow
        let hosting: NSHostingView<SidebarView>
        let model: WorkspaceModel

        init(model: WorkspaceModel, size: NSSize) {
            self.model = model
            window = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            hosting = NSHostingView(rootView: SidebarView(model: model))
            hosting.frame = NSRect(origin: .zero, size: size)
            window.contentView = hosting
            window.makeKeyAndOrderFront(nil)
            hosting.layoutSubtreeIfNeeded()
            settle(0.5)
        }

        var scrollView: NSScrollView? { Self.find(in: hosting) }
        var scrollOffset: String {
            scrollView.map { String(format: "%.0f", $0.documentVisibleRect.origin.y) } ?? "?"
        }

        private static func find(in view: NSView) -> NSScrollView? {
            if let s = view as? NSScrollView { return s }
            for sub in view.subviews { if let f = find(in: sub) { return f } }
            return nil
        }

        func settle(_ seconds: TimeInterval = 0.4) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                RunLoop.main.run(mode: .default, before: min(deadline, Date().addingTimeInterval(0.02)))
            }
            hosting.layoutSubtreeIfNeeded()
        }

        func dismiss() { window.orderOut(nil) }

        func rowRect(_ index: Int) -> NSRect? {
            guard let scroll = scrollView, let doc = scroll.documentView else { return nil }
            let top = CGFloat(index) * (RowView.rowHeight + 1)
            let inDoc = NSRect(x: 9, y: top, width: doc.bounds.width - 18, height: RowView.rowHeight)
            return doc.convert(inDoc, to: nil)
        }

        var viewportRect: NSRect? {
            guard let scroll = scrollView else { return nil }
            return scroll.contentView.convert(scroll.contentView.bounds, to: nil)
        }

        func twoVisibleGroups(
            excluding skipped: String? = nil, nestedOnly: Bool = true
        ) -> (String, Tree.Row)? {
            guard let viewport = viewportRect else { return nil }
            var seen: [(String, Tree.Row)] = []
            for (i, row) in model.rows.enumerated() {
                guard case let .folder(folder, _) = row.node, !nestedOnly || folder.parent != nil,
                      folder.id != skipped,
                      let rect = rowRect(i),
                      viewport.contains(NSPoint(x: rect.midX, y: rect.midY)) else { continue }
                seen.append((folder.id, row))
            }
            guard seen.count >= 2 else { return nil }
            return (seen[0].0, seen[min(2, seen.count - 1)].1)
        }

        func orderOfGroups() -> String {
            model.rows.compactMap { row -> String? in
                if case let .folder(folder, _) = row.node, folder.parent != nil {
                    return String(folder.name.suffix(5))
                }
                return nil
            }.joined(separator: ",")
        }

        func realDrag(_ payload: DragPayload, ontoRow row: Tree.Row, fraction: CGFloat) -> Bool {
            guard let index = model.rows.firstIndex(where: { $0.id == row.id }),
                  let rect = rowRect(index) else { return false }
            let point = NSPoint(x: rect.midX, y: rect.maxY - rect.height * fraction)
            let pasteboard = NSPasteboard(name: .drag)
            pasteboard.clearContents()
            pasteboard.setString(payload.text, forType: .string)
            let info = GapFakeDrag(pasteboard: pasteboard, location: point, window: window)
            var targets: [NSView] = []
            Self.collectDropTargets(in: hosting, into: &targets)
            let hit = targets.last { $0.convert($0.bounds, to: nil).contains(point) }
            print("  （注册了拖放的 view 有 \(targets.count) 只，命中 \(hit.map { String(describing: type(of: $0)) } ?? "无")，落点窗口坐标 \(point)）")
            guard let hit else { return false }
            let target: NSDraggingDestination = hit
            _ = target.draggingEntered?(info)
            _ = target.draggingUpdated?(info)
            _ = target.prepareForDragOperation?(info)
            let ordered = orderOfGroups()
            guard target.performDragOperation?(info) == true else { return false }
            return ProbeSupport.waitFor(timeout: 2) { orderOfGroups() != ordered }
        }

        private static func collectDropTargets(in view: NSView, into out: inout [NSView]) {
            if !view.registeredDraggedTypes.isEmpty { out.append(view) }
            for sub in view.subviews { collectDropTargets(in: sub, into: &out) }
        }

        func visibleGaps() -> [Gap] {
            guard let bitmap = Bitmap(view: hosting), let viewport = viewportRect else { return [] }
            let hostingRect = hosting.convert(viewport, from: nil)
            let topPx = max(Int(hostingRect.minY * bitmap.scale), 0)
            let bottomPx = min(Int(hostingRect.maxY * bitmap.scale), bitmap.height)
            let reference = NSColor(AppTheme.sidebar)
            let edgeX = bitmap.width - 2
            var samples: [NSColor] = []
            for y in stride(from: topPx, to: bottomPx, by: 7) { samples.append(bitmap.pixel(x: edgeX, y: y)) }
            let base = samples.min { distance($0, reference) < distance($1, reference) } ?? reference
            var gaps: [Gap] = []
            var start: Int?
            func flush(_ end: Int) {
                if let s = start {
                    let height = CGFloat(end - s) / bitmap.scale
                    if height > RowView.rowHeight { gaps.append((CGFloat(s - topPx) / bitmap.scale, height)) }
                    start = nil
                }
            }
            for y in topPx..<bottomPx {
                var blank = true
                for x in stride(from: 0, to: bitmap.width, by: 2) where distance(bitmap.pixel(x: x, y: y), base) > 0.03 {
                    blank = false
                    break
                }
                if blank { if start == nil { start = y } } else { flush(y) }
            }
            flush(bottomPx)
            return gaps
        }

        func shoot(_ name: String) {
            hosting.layoutSubtreeIfNeeded()
            guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            guard let data = rep.representation(using: .png, properties: [:]) else { return }
            let dir = ProcessInfo.processInfo.environment["TEXO_SHOT_DIR"] ?? NSTemporaryDirectory()
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).png")
            try? data.write(to: url)
            print("  （图：\(url.path)）")
        }

        private func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
            guard let a = a.usingColorSpace(.sRGB), let b = b.usingColorSpace(.sRGB) else { return 1 }
            return abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent)
                + abs(a.blueComponent - b.blueComponent)
        }
    }
}

@MainActor
private final class GapFakeDrag: NSObject, @preconcurrency NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    var draggingLocation: NSPoint
    var draggingDestinationWindow: NSWindow?

    init(pasteboard: NSPasteboard, location: NSPoint, window: NSWindow) {
        draggingPasteboard = pasteboard
        draggingLocation = location
        draggingDestinationWindow = window
    }

    var draggingSourceOperationMask: NSDragOperation = [.move, .copy]
    var draggingSequenceNumber = 1
    var draggingSource: Any?
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }

    func resetSpringLoading() {}
    func slideDraggedImage(to _: NSPoint) {}
    func enumerateDraggingItems(
        options _: NSDraggingItemEnumerationOptions,
        for _: NSView?,
        classes _: [AnyClass],
        searchOptions _: [NSPasteboard.ReadingOptionKey: Any],
        using _: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}
