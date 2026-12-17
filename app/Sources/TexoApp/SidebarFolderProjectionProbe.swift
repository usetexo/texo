import AppKit
import Combine
import TexoCore
import SwiftUI

/// Real model/projection/native-update boundaries, without creating a window.
enum SidebarFolderProjectionProbe {
    @MainActor static func run() -> Bool {
        let home = ProbeSupport.claimProbeRoot("folderprojection")
        defer { ProbeSupport.releaseProbeRoot(home) }
        let model = WorkspaceModel()
        defer { model.stop() }
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        let projects = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_FOLDER_PROJECTION"] != "0"
        func busy(_ value: String, id: String = "hidden", waiting: Bool = false) -> Session {
            let object: [String: Any] = ["seq": 1, "res": "session", "session": [
                "id": id, "kind": "terminal", "command": ["claude"], "title": id,
                "state": waiting ? "waiting" : "busy", "what": value, "why": value, "liveness": "hosted", "socket": "/tmp/folder-projection-\(id).sock",
                "pid": 0, "created_at": 0]]
            let line = String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
            guard case let .response(_, .session(session))? = try? BrokerDecoder.decode(line: line) else {
                preconditionFailure("invalid projection fixture")
            }
            return session
        }
        let first = ProbeSupport.fakeSession(id: "current", socket: home.appendingPathComponent("missing.sock").path,
            pid: 0, state: "exited", code: 0)!
        model.workspaces = Workspaces(list: [Workspace(id: "x", name: "X", members: [first.id, "hidden"])])
        model.ingestForProbe([first, busy("zero")])
        model.workspaces.updateLayout(of: "x") {
            $0.addFolder(name: "Folded", id: "fold")
            $0.move("hidden", kind: .session, to: "fold", index: 0, sessions: [first.id, "hidden"])
            $0.toggleCollapsed("fold")
        }
        let window = WindowState(workspaceID: "x")
        model.register(window)
        model.select(DragPayload.session(first.id).text, in: window)
        model.setSort(.manual, in: window)
        model.setFilter(SessionFilter(), in: window)
        let list = SidebarListViewModel(model: model, window: window)
        let detail = SessionDetailCoordinator(model: model, window: window, session: first)
        let native = NativeSidebarList.Coordinator(model: model, window: window)
        defer { native.stop() }
        native.scroll.frame = NSRect(x: 0, y: 0, width: 300, height: 600)
        var environment = EnvironmentValues(); environment.colorScheme = .dark
        let content: (SidebarListSnapshot.Entry?) -> AnyView = { AnyView(Text($0?.id ?? "footer")) }
        func settle() { ProbeSupport.settle(0.03) }
        func updateNative() { native.update(list.snapshot, environment: environment, content: content) }
        func resident(_ id: String) {
            guard let row = native.index(of: id) else { return }
            _ = native.tableView(native.table, viewFor: native.table.tableColumns[0], row: row)
        }
        func folder(_ id: String) -> SidebarRowSnapshot? {
            list.snapshot.entries.compactMap { if case .row(let row) = $0 { return row }; return nil }
                .first { $0.row.id == DragPayload.folder(id).text }
        }
        var ok = true, passed = 0
        func check(_ value: Bool, _ label: String) {
            print("\(value ? "PASS" : "FAIL") \(label)")
            if value { passed += 1 }; ok = value && ok
        }
        settle(); updateNative(); settle()
        resident("f:fold"); resident("s:current")
        check(native.cells["f:fold"] != nil && native.cells["s:current"] != nil, "native boundary fixture retains both folder and current row")
        check(list.snapshot.rows.count == 2 && !list.snapshot.rows.contains { $0.id == "s:hidden" }, "collapsed fixture hides the updating session")
        let original = list.snapshot
        let captureBaseline = list.captureCount
        for _ in 0..<10 { model.objectWillChange.send(); settle() }
        check(list.captureCount == captureBaseline, "application-only invalidation never enters sidebar capture")
        let treeBaseline = list.treeCalculationCount
        let calculations = list.rowCalculationCount
        let configurations = native.configurationCount
        let folderGeneration = native.cells["f:fold"]?.generation
        let currentGeneration = native.cells["s:current"]?.generation
        var publications = 0, detailPublications = 0
        let subscriptions = [list.objectWillChange.sink { publications += 1 },
            detail.objectWillChange.sink { detailPublications += 1 }]
        defer { subscriptions.forEach { $0.cancel() } }
        for index in 1...50 {
            model.updateForProbe(busy("value-\(index)")); settle(); updateNative()
        }
        check(!projects || list.treeCalculationCount == treeBaseline, "hidden status updates do not rebuild the sidebar tree")
        let expected = projects ? 0 : 50
        let rowDelta = list.rowCalculationCount - calculations
        let nativeDelta = native.configurationCount - configurations
        let hiddenPublications = publications
        check(model.sessions.first(where: { $0.id == "hidden" })?.state == busy("value-50").state, "business session keeps the latest hidden state")
        check((list.snapshot == original) == projects, "folder projection changes equality only for nonvisual descendants")
        check(rowDelta == expected, "fifty hidden updates have the expected row projection count")
        check(publications == expected, "fifty hidden updates have the expected list publication count")
        check(nativeDelta == expected, "fifty hidden updates have the expected native configuration count")
        check(native.cells["f:fold"]?.generation == folderGeneration.map { $0 + expected }, "retained folder hosting content follows only necessary updates")
        check(native.cells["s:current"]?.generation == currentGeneration && detailPublications == 0, "current session presentation stays untouched")
        let duplicateCounts = [list.rowCalculationCount, publications, native.configurationCount]
        model.updateForProbe(busy("value-50")); settle(); updateNative()
        check(duplicateCounts == [list.rowCalculationCount, publications, native.configurationCount], "exact duplicate business update remains a no-op")

        model.workspaces.updateLayout(of: "x") {
            $0.addFolder(name: "Outer", id: "outer")
            $0.move("fold", kind: .folder, to: "outer", index: 0, sessions: [first.id, "hidden"])
        }
        settle(); updateNative(); settle(); resident("f:outer"); resident("f:fold")
        check(folder("fold")?.row.depth == 1 && folder("outer")?.row.depth == 0, "nested folder projection preserves flattened depths")
        let nestedCalculations = list.rowCalculationCount, nestedConfigurations = native.configurationCount
        model.updateForProbe(busy("nested")); settle(); updateNative()
        check(list.rowCalculationCount - nestedCalculations == (projects ? 0 : 2), "hidden nested update does not rebuild displayed ancestors when projected")
        check(native.configurationCount - nestedConfigurations == (projects ? 0 : 2), "nested ancestor hosting updates match the controlled mode")
        check(model.rows(in: window).contains { row in
            if case .folder(let value, let children) = row.node { return value.id == "fold" && children.count == 1 }
            return false
        }, "business tree retains complete descendants")

        model.workspaces.updateLayout(of: "x") { $0.toggleCollapsed("fold") }; settle(); updateNative()
        check(list.snapshot.rows.contains { row in
            if case .session(let value) = row.node { return value.id == "hidden" && value.state == busy("nested").state }
            return false
        }, "expanding restores the latest hidden session state")
        resident("s:hidden")
        let expandedConfigurations = native.configurationCount
        let structuralUpdates = native.structuralUpdateCount
        model.updateForProbe(busy("visible")); settle(); updateNative()
        check(native.configurationCount - expandedConfigurations == (projects ? 1 : 3), "visible child refreshes while unrelated ancestors stay stable")
        check(native.structuralUpdateCount == structuralUpdates, "status-only refresh preserves native row structure and indices")
        let allOpenTreeCount = list.treeCalculationCount
        model.updateForProbe(busy("需要批准", waiting: true)); settle(); updateNative()
        check(folder("fold")?.row.attention.label == nil && (!projects || list.treeCalculationCount == allOpenTreeCount),
              "visible approval does not rebuild the open folder tree")
        model.toggleCollapsed("fold", in: window); settle(); updateNative()
        check(folder("fold")?.row.attention.label == L10n.tr("Approvals needed: %lld", 1), "collapsing projects the current child approval")
        model.updateForProbe(busy("查看结果", waiting: true)); settle(); updateNative()
        check(folder("fold")?.row.attention.label == L10n.tr("Pending reviews: %lld", 1), "closed header refreshes when hidden approval resolves")
        model.toggleCollapsed("fold", in: window); settle(); updateNative()
        check(folder("fold")?.row.attention.label == nil, "expansion clears the header signal")
        model.workspaces.updateLayout(of: "x") { $0.rename("fold", to: "Renamed") }; settle(); updateNative()
        check(folder("fold").map { if case .folder(let value, _) = $0.row.node { return value.name == "Renamed" }; return false } == true,
              "folder's own renamed label still refreshes")
        model.setStatus(.done, for: "fold", in: window); settle(); updateNative()
        check(folder("fold")?.folder?.status == .done, "folder's own status still refreshes")
        model.renaming = "fold"; settle(); updateNative()
        check(folder("fold")?.folder?.renaming == true, "folder editor state remains projected")
        model.renaming = nil; settle(); updateNative()
        check(folder("fold")?.folder?.renaming == false, "folder editor state clears normally")

        for sort in SortMode.allCases {
            model.setSort(sort, in: window); settle()
            let expectedRows = model.rows(in: window)
            check(list.snapshot.rows.map { "\($0.depth):\($0.id)" } == expectedRows.map { "\($0.depth):\($0.id)" }, "\(sort.rawValue) sorting retains visible identities and depths")
        }
        let raw = model.rows(in: window).first { $0.id == "f:fold" }!
        let displayed = list.snapshot.rows.first { $0.id == "f:fold" }!
        let layout = model.layout(in: window)
        for slot in [DropSlot.into, .before, .after] {
            let source = DragPayload.session(first.id)
            check(layout.plan(drop: source, onto: raw.node, slot: slot, sessions: [first.id, "hidden"])
                  == layout.plan(drop: source, onto: displayed.node, slot: slot, sessions: [first.id, "hidden"]),
                  "folder drop plan retains \(slot) behavior from authoritative layout")
        }
        model.workspaces = Workspaces(list: model.workspaces.list + [Workspace(id: "y", name: "Y", members: ["other"])])
        model.ingestForProbe([busy("other-zero", id: "other")]); settle(); updateNative()
        let scoped = list.snapshot, scopedPublications = publications, scopedConfigurations = native.configurationCount
        model.updateForProbe(busy("other-one", id: "other")); settle(); updateNative()
        check(list.snapshot == scoped && publications == scopedPublications, "other-workspace state changes publish no rows in this window")
        check(native.configurationCount == scopedConfigurations, "other-workspace state changes configure no native rows")
        print("METRIC folder-projection " + String(decoding: try! JSONSerialization.data(withJSONObject: [
            "projected": projects, "updates": 50, "rowCalculations": rowDelta,
            "listPublications": hiddenPublications, "nativeConfigurations": nativeDelta,
            "passed": passed, "windowCreated": false], options: .sortedKeys), as: UTF8.self))
        return ok
    }
}
