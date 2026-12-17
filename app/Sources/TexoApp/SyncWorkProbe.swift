import TexoCore
import Darwin
import Foundation

/// Real model publication and coordinator delivery, with isolated account data.
enum SyncWorkProbe {
    @MainActor static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("syncwork")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = true
        func check(_ value: Bool, _ label: String) { print("\(value ? "PASS" : "FAIL") \(label)"); ok = ok && value }
        // Avoid migrating the developer's legacy layout into this fixture.
        // The later assignment still exercises a real asynchronous layout edit.
        guard WorkspacesStore.save(Workspaces(list: [Workspace(id: "fixture", name: "Fixture")])) else {
            check(false, "isolated initial workspace is persisted"); return false
        }
        func session(_ i: Int, task: String? = nil, title: String? = nil, touched: [String] = [], archived: Bool = false) -> Session {
            let web = i >= 40 && i < 50
            let json: [String: Any] = ["id": "sync-\(i)", "kind": web ? "web" : "terminal", "command": ["bash"],
                "cwd": "/repo", "url": "https://example.com/\(i)", "title": "Session \(i)",
                "content_title": title ?? "Page \(i)", "task": task ?? "Task \(i)", "state": "idle",
                "liveness": "hosted", "socket": root.appendingPathComponent("absent.sock").path,
                "pid": 0, "created_at": 1, "touched": touched, "archived": archived]
            return try! JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let model = WorkspaceModel()
        defer { model.stop() }
        model.settings.telemetryEnabled = false
        model.workspaces = Workspaces(list: [Workspace(id: "sync", name: "Sync")])
        check(model.tabsForSync() == nil && model.sidebarsForSync() == nil, "unknown inventory remains distinct from an empty withdrawal")
        model.inventoryForProbe((0..<550).map { session($0, archived: $0 >= 50) })
        let tasks = model.tasksForSync(), tabs = model.tabsForSync(), sidebars = model.sidebarsForSync()
        check(tasks.count == 40 && tabs?.count == 10, "publication includes active local tasks and web tabs")
        check(Set(tasks.map(\.session)) == Set((0..<40).map { "sync-\($0)" }), "task publication contains the exact active terminal IDs")
        check(Set((tabs ?? []).map(\.session)) == Set((40..<50).map { "sync-\($0)" }), "web publication contains the exact active browser IDs")
        check(sidebars?.flatMap(\.nodes).contains(where: { $0.id == "sync-0" }) == true
              && sidebars?.flatMap(\.nodes).contains(where: { $0.id == "sync-50" }) == false, "sidebar publication excludes archived inventory")
        func counts() -> [Int] { [model.syncTaskSnapshotBuilds, model.syncTabSnapshotBuilds, model.syncSidebarSnapshotBuilds] }
        let reuse = ProcessInfo.processInfo.environment["TEXO_SYNC_SNAPSHOT_REUSE"] != "0"
        let before = counts(), rounds = 100
        func cpu() -> Double {
            var value = timespec(); clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &value)
            return Double(value.tv_sec) + Double(value.tv_nsec) / 1e9
        }
        let start = cpu()
        for _ in 0..<rounds { _ = model.tasksForSync(); _ = model.tabsForSync(); _ = model.sidebarsForSync() }
        let elapsed = (cpu() - start) * 1000
        let work = zip(counts(), before).map { $0.0 - $0.1 }
        check(work == [Int](repeating: reuse ? 0 : rounds, count: 3), "unchanged sync rounds perform only the selected controlled snapshot work")
        print("METRIC syncwork rounds=\(rounds) active=50 archived=500 taskBuilds=\(work[0]) tabBuilds=\(work[1]) sidebarBuilds=\(work[2]) cpuMS=\(elapsed)")
        var baseline = counts()
        model.updateForProbe(session(0, touched: ["/repo/new.swift"]))
        _ = model.tasksForSync(); _ = model.tabsForSync(); _ = model.sidebarsForSync()
        check(zip(counts(), baseline).map { $0.0 - $0.1 } == [Int](repeating: reuse ? 0 : 1, count: 3), "touched-file notifications preserve unrelated account snapshots")
        baseline = counts()
        model.updateForProbe(session(0, task: "Changed task"))
        let changedTasks = model.tasksForSync(); _ = model.tabsForSync(); _ = model.sidebarsForSync()
        check(changedTasks.contains { $0.session == "sync-0" && $0.task == "Changed task" }, "task edits reach their publication snapshot")
        check(zip(counts(), baseline).map { $0.0 - $0.1 } == [1, reuse ? 0 : 1, 1], "task edits rebuild task/sidebar snapshots and retain web metadata")
        baseline = counts()
        model.updateForProbe(session(40, title: "New page title"))
        _ = model.tasksForSync(); let changedTabs = model.tabsForSync(); _ = model.sidebarsForSync()
        check(changedTabs?.first(where: { $0.session == "sync-40" })?.title == "New page title", "web title edits reach their publication snapshot")
        check(zip(counts(), baseline).map { $0.0 - $0.1 } == [reuse ? 0 : 1, 1, reuse ? 0 : 1], "web metadata invalidates only its relevant snapshot inputs")
        model.updateForProbe(session(0, task: "Changed task", archived: true))
        check(!model.tasksForSync().contains(where: { $0.session == "sync-0" })
              && model.sidebarsForSync()?.flatMap(\.nodes).contains(where: { $0.id == "sync-0" }) == false, "archiving retracts task and sidebar entries")
        model.removeForProbe("sync-40")
        check(model.tabsForSync()?.contains(where: { $0.session == "sync-40" }) == false, "removal invalidates cached web publication")

        let vault = WebCredentialVault(url: root.appendingPathComponent("delivery/vault.json"), keySource: FixedVaultKey())
        let coordinator = SyncCoordinator(vault: vault)
        var notifications: [VaultChangeDomains] = []
        coordinator.onVaultChanged = { notifications.append($0) }
        coordinator.notifyVaultChangesForProbe()
        check(notifications == [.all], "initial account delivery initializes all consumers")
        for _ in 0..<100 { coordinator.notifyVaultChangesForProbe() }
        check(notifications.count == 1, "empty pulls send zero consumer notifications")
        vault.publishTasks([.init(machine: "peer", machineName: "Peer", session: "s", task: "new", cwd: "/repo")], from: "peer")
        coordinator.notifyVaultChangesForProbe()
        check(notifications.last == .tasks, "task changes notify only their domain")
        vault.publishTabs([.init(machine: "peer", machineName: "Peer", session: "web", url: "https://example.com", title: "Page")], from: "peer")
        coordinator.notifyVaultChangesForProbe()
        check(notifications.last == .tabs, "web changes notify only their domain")
        var writesCompleted = true
        for _ in 0..<5 {
            // A notification can enqueue publication and adoption work. Wait for
            // its durable completion instead of assuming 50 ms was sufficient.
            writesCompleted = ProbeSupport.flushWorkspaceWrites(model)
            if !writesCompleted { break }
            let previous = model.sync.vaultNotificationCount
            model.sync.notifyVaultChangesForProbe()
            if previous == model.sync.vaultNotificationCount { break }
        }
        if writesCompleted { writesCompleted = ProbeSupport.flushWorkspaceWrites(model) }
        let quiet = model.sync.vaultNotificationCount
        model.sync.notifyVaultChangesForProbe()
        check(writesCompleted && model.sync.vaultNotificationCount == quiet,
              "workspace initialization settles without repeated empty delivery")
        let histories = model.historyAccessRefreshCount, adoptions = model.syncLayoutAdoptions
        WebCredentialVault.shared.publishTasks([.init(machine: "peer", machineName: "Peer", session: "s", task: "new", cwd: "/repo")], from: "peer")
        model.sync.notifyVaultChangesForProbe()
        check(model.historyAccessRefreshCount == histories && model.syncLayoutAdoptions == adoptions,
              "real workspace consumers retain history access and layout on task-only delivery")
        WebCredentialVault.shared.save(WebCredential(user: "fixture", password: "fixture"),
            for: WebCredentialKey(profile: nil, scheme: "https", host: "example.com", port: 443, realm: nil))
        model.sync.notifyVaultChangesForProbe()
        check(model.historyAccessRefreshCount == histories && model.syncLayoutAdoptions == adoptions,
              "credential-only delivery does not reload workspace/history consumers")
        coordinator.configure(server: nil)
        return ok
    }
}
