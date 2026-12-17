import AppKit
import TexoCore

/// `TEXO_PROBE=sidebarincremental`: differential check of the incremental list
/// capture. After every event the long-lived ViewModel's snapshot (patched in
/// place when possible) must equal a full capture by a fresh ViewModel.
enum SidebarIncrementalProbe {
    @MainActor
    static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("sidebarincremental")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = true
        func check(_ value: Bool, _ label: String) { print("\(value ? "PASS" : "FAIL") \(label)"); ok = value && ok }
        let model = WorkspaceModel()
        defer { model.stop() }
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        let kinds: [ProbeSupport.FakeKind] = [.codex, .claude, .agentStream(), .web, .terminal]
        func make(_ i: Int, step: Int = 0, state: String = "idle", title: String? = nil) -> Session? {
            ProbeSupport.fakeSession(id: "inc-\(i)", socket: "/tmp/sidebar-inc-\(i)", pid: 0, kind: kinds[i % kinds.count],
                                     title: title ?? "Session \(i)", state: state, createdAt: UInt64(1_700_000_000 + i),
                                     why: state == "waiting" ? "批准" : nil,
                                     agent: i % 5 < 3 ? (i % 5 == 1 ? "claude" : "codex", "/tmp") : nil)
        }
        let sessions = (0..<160).compactMap { make($0) }
        let ids = sessions.map(\.id)
        model.workspaces = Workspaces(list: [
            Workspace(id: "a", name: "A", members: Set(ids.prefix(120))),
            Workspace(id: "b", name: "B", members: Set(ids.suffix(40)))])
        model.ingestForProbe(sessions)
        model.updateLayout { layout in
            for f in 0..<6 { layout.addFolder(name: "G\(f)", id: "g\(f)") }
            for i in 0..<100 { layout.move(ids[i], kind: .session, to: "g\(i % 6)", index: i / 6, sessions: Array(ids.prefix(120))) }
            layout.toggleCollapsed("g2")
            layout.setNote("note", for: ids[7])
            layout.setTags(["x"], for: ids[9])
        }
        _ = ProbeSupport.flushWorkspaceWrites(model, timeout: 10)
        let window = model.activeWindow
        let vm = SidebarListViewModel(model: model, window: window)
        vm.start()
        ProbeSupport.settle(0.3)

        func comparable(_ s: SidebarListSnapshot) -> SidebarListSnapshot {
            var copy = s
            copy.contentRevision = 0; copy.changedEntries = nil; copy.entriesRevision = 0; copy.sectionRevision = 0
            return copy
        }
        var mismatches = 0
        var rng = SystemRandomNumberGenerator()
        for step in 1...240 {
            let i = Int.random(in: 0..<160, using: &rng)
            switch step % 12 {
            case 11 where step == 143:
                // Structural: a new session in workspace A.
                if let added = make(160) {
                    model.workspaces = Workspaces(list: [
                        Workspace(id: "a", name: "A", members: Set(ids.prefix(120)).union(["inc-160"])),
                        Workspace(id: "b", name: "B", members: Set(ids.suffix(40)))])
                    model.ingestForProbe([added])
                }
            case 7 where step == 199:
                model.removeForProbe(ids[3])
            case 5:
                model.updateLayout { $0.setNote("n\(step)", for: ids[i]) }
            default:
                let state = ["busy", "idle", "waiting", "busy"][step % 4]
                if let changed = make(i, step: step, state: state, title: step % 3 == 0 ? "Retitled \(i) · \(step)" : nil) {
                    model.updateForProbe(changed)
                }
            }
            ProbeSupport.settle(0.01)
            let fresh = SidebarListViewModel(model: model, window: window)
            if comparable(vm.snapshot) != comparable(fresh.snapshot) {
                mismatches += 1
                if mismatches <= 3 { print("DETAIL mismatch at step \(step) (session \(i))") }
            }
        }
        print("METRIC sidebar-incremental steps=240 incremental=\(vm.incrementalCount) derivations=\(vm.derivationCount) trees=\(vm.treeCalculationCount) mismatches=\(mismatches)")
        check(mismatches == 0, "incremental snapshots always equal a full recapture")
        check(vm.incrementalCount > 120, "most in-place updates take the incremental path")
        return ok
    }
}
