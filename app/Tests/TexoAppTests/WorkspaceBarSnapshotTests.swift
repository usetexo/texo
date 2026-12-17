import AppKit
import TexoCore
import Testing
@testable import TexoApp

@MainActor
@Suite(.serialized, AppKitTestScope())
struct WorkspaceBarSnapshotTests {
    @Test func currentWorkspaceChipKeepsWaitingCountAndHighPriorityAfterSwitching() throws {
        _ = NSApplication.shared
        try autoreleasepool {
            let gpmAsk = try #require(ProbeSupport.fakeSession(
                id: "alpha-ask", socket: "/tmp/no-host-alpha-ask", pid: 1, kind: .claude,
                state: "waiting", why: "Claude needs your permission to use Bash"
            ))
            let gpmDone = try #require(ProbeSupport.fakeSession(
                id: "alpha-done", socket: "/tmp/no-host-alpha-done", pid: 1, kind: .codex,
                state: "waiting", why: SessionState.reviewPendingReason
            ))
            let ptAsk = try #require(ProbeSupport.fakeSession(
                id: "pt-ask", socket: "/tmp/no-host-pt-ask", pid: 1, kind: .claude,
                state: "waiting", why: "Approval Required"
            ))

            var gpmLayout = SidebarLayout()
            gpmLayout.setPriority(.high, for: gpmAsk.id)
            let seed = Workspaces(list: [
                Workspace(id: "alpha", name: "Alpha", layout: gpmLayout, members: [gpmAsk.id, gpmDone.id]),
                Workspace(id: "pt", name: "PT", members: [ptAsk.id]),
                Workspace(id: "empty", name: "com"),
            ], currentID: "empty")
            let model = WorkspaceModel(initialWorkspaces: { seed })
            defer { model.stop() }
            model.ignoreSyncedWorkspaceLayoutForProbe = true
            let window = WindowState(workspaceID: "pt")
            model.register(window)
            defer { model.unregister(window) }
            model.ingestForProbe([gpmAsk, gpmDone, ptAsk])

            // While on PT, both Alpha (non-current) and PT (current) report their waiting counts.
            let atPT = model.workspaceBarSnapshot(in: window)
            let gpmBefore = try #require(atPT.chips.first { $0.workspace.id == "alpha" })
            let ptBefore = try #require(atPT.chips.first { $0.workspace.id == "pt" })
            let emptyBefore = try #require(atPT.chips.first { $0.workspace.id == "empty" })
            #expect(!gpmBefore.isCurrent && gpmBefore.waiting == 2 && gpmBefore.highWaiting)
            #expect(ptBefore.isCurrent && ptBefore.waiting == 1 && !ptBefore.highWaiting)
            #expect(!emptyBefore.isCurrent && emptyBefore.waiting == 0 && !emptyBefore.highWaiting)

            // Switching to Alpha must preserve Alpha's waiting badge and high-priority styling.
            model.switchTo(workspace: "alpha", in: window)
            let atGPM = model.workspaceBarSnapshot(in: window)
            let gpmAfter = try #require(atGPM.chips.first { $0.workspace.id == "alpha" })
            let ptAfter = try #require(atGPM.chips.first { $0.workspace.id == "pt" })
            #expect(gpmAfter.isCurrent && gpmAfter.waiting == 2 && gpmAfter.highWaiting)
            #expect(!ptAfter.isCurrent && ptAfter.waiting == 1 && !ptAfter.highWaiting)

            // WorkspaceBarView actually renders CountBadge on the active chip.
            let bar = WorkspaceBarView(model: model, window: window)
            bar.apply(atGPM)
            let chips = bar.descendants(WorkspaceChipView.self)
            let gpmChipView = try #require(chips.first { $0.workspaceID == "alpha" })
            let ptChipView = try #require(chips.first { $0.workspaceID == "pt" })
            let emptyChipView = try #require(chips.first { $0.workspaceID == "empty" })
            #expect(gpmChipView.descendants(WorkspaceChipView.CountBadge.self).count == 1)
            #expect(ptChipView.descendants(WorkspaceChipView.CountBadge.self).count == 1)
            #expect(emptyChipView.descendants(WorkspaceChipView.CountBadge.self).isEmpty)

            // Clearing waiting sessions removes the badge on the current chip as well.
            let ptBusy = try #require(ProbeSupport.fakeSession(
                id: "pt-ask", socket: "/tmp/no-host-pt-ask", pid: 1, kind: .claude,
                state: "busy"
            ))
            model.switchTo(workspace: "pt", in: window)
            model.updateForProbe(ptBusy)
            let cleared = model.workspaceBarSnapshot(in: window)
            let ptCleared = try #require(cleared.chips.first { $0.workspace.id == "pt" })
            #expect(ptCleared.isCurrent && ptCleared.waiting == 0 && !ptCleared.highWaiting)
        }
    }
}
