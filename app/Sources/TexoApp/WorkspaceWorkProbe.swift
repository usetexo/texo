import Combine
import TexoCore
import Foundation

/// Replays broker metadata updates without real sockets or visible windows.
enum WorkspaceWorkProbe {
    @MainActor
    static func run() -> Bool {
        let home = ProbeSupport.claimProbeRoot("workspacework")
        defer { ProbeSupport.releaseProbeRoot(home) }
        var ok = true
        func check(_ value: Bool, _ label: String) {
            print("\(value ? "PASS" : "FAIL") \(label)")
            ok = value && ok
        }
        func session(_ id: String, title: String = "session", touched: [String] = [],
                     cwd: String? = "/tmp/workspacework", since: UInt64 = 1000,
                     command: String = "codex", kind: String = "terminal", state: String = "idle") -> Session {
            var json: [String: Any] = ["id": id, "title": title, "renamed": true,
                "kind": kind, "command": [command], "state": state, "created_at": since,
                "liveness": "hosted", "socket": "/tmp/texo-workspacework-\(id).sock", "touched": touched]
            if let cwd { json["cwd"] = cwd }
            if kind == "web" { json["url"] = "about:blank" }
            return try! JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: json))
        }

        let stateFile = home.appendingPathComponent("state.json")
        do { try Data(#"{"sessions":[{"id":"startup-archived","archived":true}]}"#.utf8).write(to: stateFile) }
        catch { check(false, "startup archive fixture is writable"); return false }
        WorkspacesStore.save(Workspaces(list: [.init(id: "startup", name: "startup", members: ["startup-archived"])]))
        let model = WorkspaceModel()
        defer { model.stop() }
        func flush(_ label: String) {
            let complete = ProbeSupport.flushWorkspaceWrites(model, timeout: 20)
            check(complete, label)
            if !complete { print("DETAIL workspace save: \(model.banner ?? "no feedback")") }
        }
        check(model.workspaces.owner(of: "startup-archived") == nil, "startup normalization removes archived membership in memory")
        check(model.hasPendingWorkspaceWrites, "startup normalization remains pending until its async receipt")
        flush("startup normalization reaches durable completion")
        check(!model.hasPendingWorkspaceWrites && WorkspacesStore.load()?.owner(of: "startup-archived") == nil,
              "startup normalization cannot reload stale archived membership")
        try? FileManager.default.removeItem(at: stateFile)
        let files = (0..<200).map { "/tmp/workspacework/file-\($0).swift" }
        let initial = session("work-query", touched: files)
        let inventory = (0..<600).map { session("work-\($0)", command: "bash") } + [initial]
        model.workspaces = Workspaces(list: [Workspace(id: "work", name: "work",
            members: Set(inventory.map(\.id)))])
        model.ingestForProbe(inventory)
        var publications = 0
        let subscription = model.objectWillChange.sink { publications += 1 }
        defer { subscription.cancel() }
        for _ in 0..<20 { model.updateForProbe(initial) }
        check(publications == 0, "identical broker sessions do not publish workspace changes")
        let duplicatePublications = publications
        let first = model.changes(for: initial)
        check(first.map(\.path) == files, "cache initially contains the reported file paths")
        let calculated = model.changeCalculationCount
        let checks = model.paneOwnershipCheckCount
        var queryMS: [Double] = []
        var deckMS: [Double] = []
        for tick in 0..<120 {
            let next = session(initial.id, title: "title-\(tick)", touched: files,
                               state: tick.isMultiple(of: 2) ? "idle" : "busy")
            model.updateForProbe(next)
            let start = ProcessInfo.processInfo.systemUptime
            let answer = model.changes(for: next)
            let queried = ProcessInfo.processInfo.systemUptime
            let deck = model.webDeckSnapshot(in: model.activeWindow)
            let finished = ProcessInfo.processInfo.systemUptime
            queryMS.append((queried - start) * 1000)
            deckMS.append((finished - queried) * 1000)
            if answer != first || !deck.entries.isEmpty { ok = false }
        }
        check(ok, "title and activity changes retain identical file results and empty web decks")
        check(model.sessions.first { $0.id == initial.id }?.title == "title-119", "metadata updates still reach the model")
        check(model.changeCalculationCount == calculated, "metadata changes do not recompute file queries")
        check(model.paneOwnershipCheckCount == checks, "sessions without web panes need no window-ownership lookup")
        check(publications - duplicatePublications == 120, "metadata publishes once without unchanged attention notifications")

        var changed = session(initial.id, touched: [files[0], "/tmp/workspacework/new.swift"])
        model.updateForProbe(changed)
        check(model.changes(for: changed).map(\.path) == changed.touched, "changed file lists replace cached answers")
        let afterFiles = model.changeCalculationCount
        _ = model.changes(for: changed)
        check(model.changeCalculationCount == afterFiles, "repeated reads reuse the new answer")
        changed = session(initial.id, touched: files, cwd: nil)
        model.updateForProbe(changed)
        check(model.changes(for: changed).isEmpty, "directory removal cannot reuse an old file list")
        changed = session(initial.id, touched: files)
        model.updateForProbe(changed)
        check(model.changes(for: changed).count == files.count, "restoring the directory restores the file query")
        let beforeTime = model.changeCalculationCount
        changed = session(initial.id, touched: files, since: 2000)
        model.updateForProbe(changed)
        _ = model.changes(for: changed)
        check(model.changeCalculationCount == beforeTime + 1, "a different commit time window invalidates the answer")
        let beforeOrigin = model.changeCalculationCount
        changed.origin = RemoteOrigin(name: "work-remote", socket: "/tmp/texo-no-broker.sock")
        model.updateForProbe(changed)
        _ = model.changes(for: changed)
        check(model.changeCalculationCount == beforeOrigin + 1, "remote namespace changes invalidate the answer")
        changed = session(initial.id, touched: files, command: "bash")
        model.updateForProbe(changed)
        check(model.changes(for: changed).isEmpty, "ordinary shells do not inherit agent-only touched files")
        model.removeForProbe(initial.id)
        model.ingestForProbe([initial])
        check(model.changes(for: initial).map(\.path) == files, "removed and re-added identities get the current result")
        let waiting = session(initial.id, touched: files, state: "waiting")
        model.updateForProbe(waiting)
        check(model.wantsAttention(waiting), "a new waiting state remains visible")
        model.acknowledge(waiting)
        check(!model.wantsAttention(waiting), "acknowledging waiting work clears its attention")
        let seen = publications
        model.acknowledge(waiting)
        check(publications == seen, "acknowledging already-seen work sends no redundant notification")
        model.updateForProbe(waiting)
        check(!model.wantsAttention(waiting), "duplicate waiting events preserve acknowledgement")
        model.updateForProbe(session(initial.id, state: "busy"))
        model.updateForProbe(waiting)
        check(model.wantsAttention(waiting), "a subsequent waiting cycle becomes visible again")

        let web = session("work-web", kind: "web")
        model.ingestForProbe([web])
        model.prepareWebPane(for: web)
        let webDeck = model.webDeckSnapshot(in: model.activeWindow)
        check(webDeck.entries.map(\.sessionID) == [web.id], "a real cached web pane stays in the deck")
        check(webDeck.entries.first?.pane === model.webPane(for: web), "web pane identity is preserved")
        let other = WindowState(workspaceID: "other")
        check(model.liveWebPanes(in: other).isEmpty, "another window cannot adopt this pane")
        model.removeForProbe(web.id)
        check(model.liveWebPanes.isEmpty, "removed web sessions leave no resident deck entry")

        func p95(_ values: [Double]) -> Double { values.sorted()[Int(Double(values.count - 1) * 0.95)] }
        let metric: [String: Any] = ["updates": 120, "duplicatePublications": duplicatePublications,
            "queryP95MS": p95(queryMS), "queryTotalMS": queryMS.reduce(0, +),
            "deckP95MS": p95(deckMS), "deckTotalMS": deckMS.reduce(0, +)]
        print("METRIC workspacework " + String(decoding: try! JSONSerialization.data(withJSONObject: metric, options: [.sortedKeys]), as: UTF8.self))
        for _ in 0..<3 { model.publishWorkspaceLayout(); model.adoptSyncedWorkspaces() }
        flush("workspace initialization commits asynchronously")
        check(model.workspaces.owner(of: initial.id) == nil,
              "a stale broadcast cannot repair a confirmed permanent deletion or loop publications")
        let projections = model.syncLayoutProjectionBuilds, adoptions = model.syncLayoutAdoptions
        let idlePublications = publications
        let idleStarted = ProcessInfo.processInfo.systemUptime
        for _ in 0..<30 { model.publishWorkspaceLayout(); model.adoptSyncedWorkspaces() }
        let idleMS = (ProcessInfo.processInfo.systemUptime - idleStarted) * 1000
        check(model.syncLayoutProjectionBuilds == projections, "idle sync reuses the local layout projection")
        check(model.syncLayoutAdoptions == adoptions, "idle sync skips unchanged workspace adoption")
        check(publications == idlePublications, "idle sync emits no workspace UI notification")
        print("METRIC idle-workspace rounds=30 projections=\(model.syncLayoutProjectionBuilds - projections) adoptions=\(model.syncLayoutAdoptions - adoptions) publications=\(publications - idlePublications) warmIdleMS=\(idleMS)")
        let vault = WebCredentialVault.shared
        vault.save(WebCredential(user: "probe", password: "temporary"),
            for: WebCredentialKey(profile: nil, scheme: "https", host: "idle.example.test", port: 443, realm: "test"))
        model.adoptSyncedWorkspaces()
        check(model.syncLayoutAdoptions == adoptions, "an unrelated credential cannot invalidate workspace adoption")
        model.workspaces.rename(model.workspaces.list[0].id, to: "local rename")
        model.publishWorkspaceLayout(); model.adoptSyncedWorkspaces()
        flush("local layout edit reaches the ordered journal")
        check(model.workspaces.list[0].name == "local rename" && model.syncLayoutProjectionBuilds > projections,
              "local layout edits invalidate cached projections")
        do {
            let identity = WorkspaceSyncIdentity(machine: MachineIdentity.relayName())
            var remote = model.workspaces; remote.rename(remote.list[0].id, to: "remote rename")
            try vault.recordWorkspaceEdit(from: WorkspaceSyncProjection(model.workspaces, identity: identity),
                to: WorkspaceSyncProjection(remote, identity: identity), writer: "remote-probe")
            model.adoptSyncedWorkspaces()
            flush("remote adoption reaches durable completion")
            check(model.workspaces.list[0].name == "remote rename", "new remote operations invalidate adoption and reach the UI")
        } catch { check(false, "workspace sync cache recovery: \(error)") }
        return ok
    }
}
