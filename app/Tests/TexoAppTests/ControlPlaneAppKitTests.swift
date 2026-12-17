import AppKit
import Combine
import Foundation
import Testing
import TexoCore
@testable import TexoApp

@MainActor
@Suite(.serialized, AppKitTestScope())
struct ControlPlaneAppKitTests {
    @Test func testHostContinuesAfterAppKitStopsTheMainLoop() async {
        await withCheckedContinuation { nextTurn in
            DispatchQueue.main.async {
                CFRunLoopStop(CFRunLoopGetMain())
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) {
                    nextTurn.resume()
                }
            }
        }
    }

    private func wait(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition(), "control-plane operation did not finish")
    }
    @Test func tasksAndApprovalsAreInternalOnly() {
        for query in ["任务与审批", "审批", "rwysp", "approvals", "tasks"] {
            #expect(!Omnibar.Destination.controlPlane.matches(query, edition: .external))
            #expect(Omnibar.Destination.controlPlane.matches(query, edition: .internal))
        }
        #expect(Omnibar.Destination.scheduledTasks.matches("定时", edition: .external))
        #expect(Omnibar.Destination.inbox.matches("等我", edition: .external))
        let inbox = NativeInboxButton(frame: .zero)
        let hasTasksButton = inbox.subviews.contains { $0.accessibilityIdentifier() == "control-plane-open" }
        #expect(hasTasksButton == (BuildEdition.current == .internal))
    }

    @Test func externalClientIgnoresDirectTaskWindowRequests() throws {
        try #require(BuildEdition.current == .external)
        let model = WorkspaceModel()
        defer { model.stop() }
        let windows = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        model.openControlPlane(selectingTaskID: "old-task")
        model.openCreateControlPlaneTask()
        #expect(Set(NSApplication.shared.windows.map(ObjectIdentifier.init)) == windows)
    }

    private func fixture() -> (ControlPlaneViewModel, ControlPlaneAppSpy, PassthroughSubject<Void, Never>) {
        let spy = ControlPlaneAppSpy()
        return (ControlPlaneViewModel(client: ControlPlaneClient { await spy.respond($0) }, workspace: "w"), spy, .init())
    }
    @Test func noRequestsUntilOpenAndNoRequestsAfterClose() async throws {
        let (vm, spy, events) = fixture()
        #expect(vm.observerCount == 0 && !vm.active)
        #expect(await spy.requests.isEmpty)
        vm.start(events: events)
        try await wait { !vm.loading }
        #expect(vm.observerCount == 1)
        let count = await spy.requests.count
        vm.stop(); events.send()
        try await Task.sleep(for: .milliseconds(220))
        #expect(vm.observerCount == 0 && !vm.loading && !vm.active)
        #expect(await spy.requests.count == count)
    }
    @Test func controlPlaneEventCoalescesAndManualRefreshWorks() async throws {
        let (vm, spy, events) = fixture(); vm.start(events: events); defer { vm.stop() }
        try await wait { !vm.loading }
        let before = await spy.taskReads
        for _ in 0..<30 { events.send() }
        try await Task.sleep(for: .milliseconds(220))
        try await wait { !vm.loading }
        #expect(await spy.taskReads == before + 1)
        vm.refresh(); try await wait { !vm.loading }
        #expect(await spy.taskReads == before + 2)
    }
    @Test func listFiltersAndWorkspaceQuery() async throws {
        let (vm, spy, events) = fixture(); vm.start(events: events); defer { vm.stop() }
        try await wait { !vm.loading }
        #expect(vm.visibleTasks.count == 3)
        vm.status = .inReview; #expect(vm.visibleTasks.map(\.entityId) == ["review"])
        vm.selection = "review"; vm.status = .queued; #expect(vm.selection == nil)
        vm.allWorkspaces = true; try await wait { !vm.loading }
        let last = await spy.requests.last { req in if case .controlPlaneQuery(let op, _) = req { return op == "task.list" }; return false }
        if case .controlPlaneQuery(_, let args) = last { #expect(args["workspace"] == nil) }
        else { Issue.record("expected task.list") }
    }
    @Test func windowCloseReleasesViewModelAndContent() async throws {
        _ = NSApplication.shared
        let spy = ControlPlaneAppSpy(), events = PassthroughSubject<Void, Never>()
        // AppKit's Objective-C property getters autorelease their results. Drain
        // those temporary references before testing the actual ownership graph.
        let refs = autoreleasepool {
            let vm = ControlPlaneViewModel(client: ControlPlaneClient { await spy.respond($0) }, workspace: "w")
            let controller = ControlPlaneWindow(presentation: vm, events: events)
            let vmRef = ControlPlaneWeak(vm), viewRef = ControlPlaneWeak(controller.window!.contentViewController!)
            #expect(controller.window?.minSize == NSSize(width: 760, height: 520))
            #expect(controller.window?.contentView?.frame.size == NSSize(width: 940, height: 640))
            return (controller, vmRef, viewRef)
        }
        try await wait { refs.1.value?.loading == false }
        let count = await spy.requests.count
        autoreleasepool { refs.0.close() }
        #expect(refs.2.value == nil); #expect(refs.1.value == nil); #expect(refs.0.presentation == nil)
        events.send(); try await Task.sleep(for: .milliseconds(220))
        #expect(await spy.requests.count == count)
    }
    @Test func appKitReviewRejectAndCancelButtons() async throws {
        _ = NSApplication.shared
        let (vm, spy, events) = fixture()
        let window = ControlPlaneWindow(presentation: vm, events: events)
        defer { window.close() }
        try await wait { !vm.loading }
        let view = try #require(window.window?.contentViewController?.view)
        vm.selection = "review"
        let approve = try #require(button(L10n.tr("Pass"), in: view)); approve.performClick(nil)
        try await wait { vm.inFlight.isEmpty && !vm.loading }
        #expect(await spy.commandOps.contains("task.approve"))
        let reject = try #require(button(L10n.tr("Send Back for Rework"), in: view)); reject.performClick(nil)
        #expect(vm.error == "Enter a reason for requesting changes.")
        let note = try #require(descendants(view).compactMap { $0 as? NSTextField }.first { $0.placeholderString == L10n.tr("Note") })
        note.stringValue = "需要补齐证据"; reject.performClick(nil)
        try await wait { vm.inFlight.isEmpty && !vm.loading }
        #expect(await spy.commandOps.contains("task.reject"))
        vm.selection = "queued"
        let cancelTask = try #require(button(L10n.tr("Cancel Task"), in: view))
        let parent = try #require(window.window)
        exerciseConfirmation(cancelTask, in: parent, confirm: false)
        #expect(vm.inFlight.isEmpty)
        #expect(!(await spy.commandOps).contains("task.cancel"))
        exerciseConfirmation(cancelTask, in: parent, confirm: true)
        try await wait { vm.inFlight.isEmpty && !vm.loading }
        #expect(await spy.commandOps.filter { $0 == "task.cancel" }.count == 1)
    }
    @Test func createSelectsNewTaskAndBlocksDoubleClick() async throws {
        let (vm, spy, events) = fixture(); vm.start(events: events); defer { vm.stop() }
        try await wait { !vm.loading }
        vm.create(title: "New", prompt: "Do it", workspace: "w", priority: 0, role: nil, agent: "codex", tags: [])
        vm.create(title: "New", prompt: "Do it", workspace: "w", priority: 0, role: nil, agent: "codex", tags: [])
        try await wait { vm.inFlight.isEmpty && !vm.loading }
        #expect(vm.selection == "created" && vm.selectedTask?.title == "New")
        #expect(await spy.commandOps.filter { $0 == "task.create" }.count == 1)
    }
    @Test func approvalReopenValidationAndOneShotLock() async throws {
        let (vm, spy, events) = fixture(); vm.start(events: events); defer { vm.stop() }
        try await wait { !vm.loading }
        let approval = try #require(vm.approvals.first), option = try #require(approval.options.first)
        vm.resolve(approval, option: option, note: "", head: "")
        #expect(vm.error == "Reopening requires a review commit and note.")
        #expect(await spy.commandOps.isEmpty)
        vm.resolve(approval, option: option, note: "reviewed", head: "abc")
        vm.resolve(approval, option: option, note: "reviewed", head: "abc")
        try await wait { vm.inFlight.isEmpty && !vm.loading }
        #expect(await spy.commandOps == ["approval.resolve"])
    }
    @Test func approvalNetworkFailureHasClearBannerAndStableRetryId() async throws {
        let (vm, spy, events) = fixture(); await spy.failCommands()
        vm.start(events: events); defer { vm.stop() }; try await wait { !vm.loading }
        let approval = try #require(vm.approvals.first), option = try #require(approval.options.first)
        vm.resolve(approval, option: option, note: "reviewed", head: "abc")
        try await wait { vm.inFlight.isEmpty }
        #expect(vm.notice?.contains("Connect to confirm") == true)
        vm.resolve(approval, option: option, note: "reviewed", head: "abc")
        try await wait { vm.inFlight.isEmpty }
        let ids = await spy.commandIds
        #expect(ids.count == 2 && ids[0] == ids[1])
    }
    @Test func offlineCommandsAndStandbyStepDownAreDisabled() async throws {
        let spy = ControlPlaneAppSpy(), events = PassthroughSubject<Void, Never>()
        let vm = ControlPlaneViewModel(client: ControlPlaneClient { await spy.respond($0) }, workspace: "w", offline: true)
        vm.start(events: events); defer { vm.stop() }; try await wait { !vm.loading }
        vm.cancel(try #require(vm.tasks.first)); vm.stepDown()
        #expect(vm.notice?.contains("read-only") == true)
        #expect(await spy.commandOps.isEmpty)
        #expect(vm.ha == nil)
    }
    @Test func oldBrokerErrorDoesNotClearExistingProjection() async throws {
        let (vm, spy, events) = fixture(); vm.start(events: events); defer { vm.stop() }
        try await wait { !vm.loading }; let tasks = vm.tasks
        await spy.useOldBroker(); vm.refresh(); try await wait { !vm.loading }
        #expect(vm.tasks == tasks); #expect(vm.notice?.contains("升级 Core") == true)
    }
    @Test func appKitApprovalConfirmsBeforeConsuming() async throws {
        _ = NSApplication.shared
        let (vm, spy, events) = fixture()
        let controller = ControlPlaneWindow(presentation: vm, events: events)
        defer { controller.close() }
        try await wait { !vm.loading }
        vm.tab = .approvals; vm.selection = "approval"
        let view = try #require(controller.window?.contentView)
        try #require(button("重新开启", in: view)).performClick(nil)
        #expect(vm.error == "Reopening requires a review commit and note.")
        let fields = descendants(view).compactMap { $0 as? NSTextField }
        try #require(fields.first { $0.placeholderString == L10n.tr("Note") }).stringValue = "reviewed"
        try #require(fields.first { $0.accessibilityLabel() == L10n.tr("Review Commit") }).stringValue = "abc"
        let reopen = try #require(button("重新开启", in: view))
        let parent = try #require(controller.window)
        exerciseConfirmation(reopen, in: parent, confirm: false)
        #expect(vm.inFlight.isEmpty)
        #expect(await spy.commandOps.isEmpty)
        exerciseConfirmation(reopen, in: parent, confirm: true)
        try await wait { vm.inFlight.isEmpty && !vm.loading }
        #expect(await spy.commandOps == ["approval.resolve"])
    }
    @Test func createSheetPreservesDraftOnFailure() async throws {
        _ = NSApplication.shared
        let (vm, spy, events) = fixture(); await spy.failCommands()
        let controller = ControlPlaneWindow(presentation: vm, events: events)
        defer { controller.close() }
        try await wait { !vm.loading }
        let view = try #require(controller.window?.contentView)
        try #require(button(L10n.tr("+ New Dispatch"), in: view)).performClick(nil)
        let sheetView = try #require(controller.window?.attachedSheet?.contentView)
        let title = try #require(descendants(sheetView).compactMap { $0 as? NSTextField }.first { $0.placeholderString == L10n.tr("Task Title") })
        controller.window?.attachedSheet?.makeFirstResponder(nil)
        title.stringValue = "keep title"
        try #require(button(L10n.tr("Create Task"), in: sheetView)).performClick(nil)
        #expect(await spy.commandOps.isEmpty)
        let prompt = try #require(descendants(sheetView).compactMap { $0 as? NSTextView }.first { !$0.isFieldEditor })
        prompt.string = "keep prompt"
        try #require(button(L10n.tr("Create Task"), in: sheetView)).performClick(nil)
        try await wait { vm.inFlight.isEmpty }
        #expect(controller.window?.attachedSheet != nil)
        #expect(title.stringValue == "keep title" && prompt.string == "keep prompt")
        #expect(vm.error?.contains("Operation unconfirmed") == true)
    }
    @Test func historySessionJumpUsesInjectedSelection() async throws {
        _ = NSApplication.shared
        let (vm, _, events) = fixture()
        var selected: String?
        let controller = ControlPlaneWindow(presentation: vm, events: events, openSession: { selected = $0 })
        defer { controller.close() }
        try await wait { !vm.loading }; vm.selection = "review"
        let view = try #require(controller.window?.contentView)
        try #require(button("session-1", in: view)).performClick(nil)
        #expect(selected == "session-1")
    }
    @Test func workspaceForwardsActualBrokerEvent() async throws {
        let workspace = WorkspaceModel()
        defer { workspace.stop() }
        var delivered = 0
        let observation = workspace.controlPlaneChanges.sink { delivered += 1 }
        workspace.enqueueForProbe(.controlPlaneChanged(scope: "control_plane", seq: 8))
        workspace.flushEventsForProbe()
        #expect(delivered == 1)
        observation.cancel()
    }
    @Test func inspectorLayoutAndNativeRender() async throws {
        _ = NSApplication.shared
        let (vm, _, events) = fixture()
        let controller = ControlPlaneWindow(presentation: vm, events: events)
        defer { controller.close() }
        try await wait { !vm.loading }
        vm.selection = "attention"
        let view = try #require(controller.window?.contentView)
        view.layoutSubtreeIfNeeded()
        let split = try #require(descendants(view).first { $0 is NSSplitView })
        #expect(split.frame.width >= 700 && split.frame.height > 300)
        #expect(button(L10n.tr("Send Back for Requeue"), in: view) != nil)
        #expect(button(L10n.tr("Cancel Task"), in: view) != nil)
        if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("control-plane-appkit-" + UUID().uuidString + ".png")
            try bitmap.representation(using: .png, properties: [:])?.write(to: url)
            print("ControlPlane AppKit render: " + url.path)
        } else { Issue.record("native AppKit render failed") }
    }
    @Test func autoDispatchToggleAndCreateSheetFolderIsolationChoices() async throws {
        _ = NSApplication.shared
        let (vm, spy, events) = fixture()
        let choices = [
            ControlPlaneWorkspaceChoice(
                id: "w",
                name: "Work",
                cwd: "/tmp/ws",
                folders: [ControlPlaneFolderChoice(id: "fld-1", name: "Backend", resolvedCwd: "/tmp/ws/backend")]
            )
        ]
        let controller = ControlPlaneWindow(presentation: vm, events: events, workspaceChoices: choices)
        defer { controller.close() }
        try await wait { !vm.loading }
        let view = try #require(controller.window?.contentView)
        let toggle = try #require(button(L10n.tr("Enable Auto-Dispatch"), in: view))
        toggle.performClick(nil)
        try await wait { !vm.loading && vm.inFlight.isEmpty }
        #expect(vm.dispatchStatus?.enabled == true)
        #expect(button(L10n.tr("Pause Auto-Dispatch"), in: view) != nil)

        try #require(button(L10n.tr("+ New Dispatch"), in: view)).performClick(nil)
        let sheetView = try #require(controller.window?.attachedSheet?.contentView)
        let popups = descendants(sheetView).compactMap { $0 as? NSPopUpButton }
        let folderPopup = try #require(popups.first { $0.accessibilityLabel() == L10n.tr("Target Folder") })
        folderPopup.selectItem(at: 1)
        folderPopup.sendAction(folderPopup.action, to: folderPopup.target)
        let isoPopup = try #require(popups.first { $0.accessibilityLabel() == L10n.tr("Isolation Method") })
        isoPopup.selectItem(at: 2)
        let title = try #require(descendants(sheetView).compactMap { $0 as? NSTextField }.first { $0.placeholderString == L10n.tr("Task Title") })
        title.stringValue = "With Folder"
        let prompt = try #require(descendants(sheetView).compactMap { $0 as? NSTextView }.first { !$0.isFieldEditor })
        prompt.string = "Run isolated"
        try #require(button(L10n.tr("Create Task"), in: sheetView)).performClick(nil)
        try await wait { vm.inFlight.isEmpty && !vm.loading }
        let createReq = try #require(await spy.requests.reversed().first {
            if case .controlPlaneCommand(_, let op, _) = $0 { return op == "task.create" }
            return false
        })
        if case .controlPlaneCommand(_, _, let args) = createReq {
            #expect(args["folder"] == .string("fld-1"))
            if case .object(let constraints)? = args["constraints"] {
                #expect(constraints["isolation"] == .string("worktree"))
            } else {
                Issue.record("expected constraints object")
            }
        }
    }

    @Test func sidebarProjectionUnattachedAndLinkedTasks() {
        #expect(ControlPlaneSidebarProjection.selectionID(for: "t-1") == "task:t-1")
        #expect(ControlPlaneSidebarProjection.taskID(from: "task:t-1") == "t-1")
        #expect(ControlPlaneSidebarProjection.taskID(from: "s-1") == nil)
        #expect(ControlPlaneSidebarProjection.taskID(from: "task:") == nil)

        let queued = ControlPlaneTask(
            entityId: "t-queued",
            workspace: "ws-a",
            title: "Queued task",
            prompt: "Run check",
            status: .queued,
            priority: 2,
            updatedMs: 100,
            folder: "fld-1",
            waitingReason: "quota_paused"
        )
        let attention = ControlPlaneTask(
            entityId: "t-attn",
            workspace: "ws-a",
            title: "Attention task",
            prompt: "Fix blocker",
            status: .needsAttention,
            priority: 3,
            attentionReason: "missing_project_cwd_binding",
            updatedMs: 90
        )
        let reviewBound = ControlPlaneTask(
            entityId: "t-review",
            workspace: "ws-a",
            title: "Review task",
            prompt: "Verify diff",
            status: .inReview,
            priority: 1,
            sessionId: "sess-live",
            updatedMs: 200
        )
        let olderBound = ControlPlaneTask(
            entityId: "t-old",
            workspace: "ws-a",
            title: "Older bound",
            prompt: "Old",
            status: .running,
            sessionId: "sess-live",
            updatedMs: 50
        )
        let doneTask = ControlPlaneTask(
            entityId: "t-done",
            workspace: "ws-a",
            title: "Done",
            prompt: "Done",
            status: .done,
            sessionId: "sess-done"
        )
        let otherWs = ControlPlaneTask(
            entityId: "t-other",
            workspace: "ws-b",
            title: "Other WS",
            prompt: "Other",
            status: .queued
        )

        let all = [queued, attention, reviewBound, olderBound, doneTask, otherWs]
        let bySession = ControlPlaneSidebarProjection.activeTaskBySession(from: all)
        #expect(bySession["sess-live"]?.entityId == "t-review")
        #expect(bySession["sess-done"] == nil)

        let unattached = ControlPlaneSidebarProjection.unattachedTasks(
            in: "ws-a",
            from: all,
            visibleSessionIDs: ["sess-live"]
        )
        #expect(unattached.map(\.entityId) == ["t-attn", "t-queued"])
        #expect(SidebarLinkedTask(task: reviewBound).inlineLabel == "Awaiting Acceptance")
        #expect(SidebarLinkedTask(task: queued).inlineLabel == "Waiting for Quota")
        #expect(SidebarLinkedTask(task: attention).inlineLabel == "Missing Folder")
    }

    @Test func taskBannerAndDetailViewsRenderWithoutOverlap() throws {
        let model = WorkspaceModel()
        let reviewTask = ControlPlaneTask(
            entityId: "t-banner",
            workspace: "ws-a",
            title: "完成侧栏合一实现",
            prompt: "请把 Task 与 Session 在侧栏统一展示",
            status: .inReview,
            runnerNode: "demo-agent",
            summary: "已完成构建和单测验证",
            isolationMode: "cow"
        )
        let banner = ControlPlaneTaskBannerNSView(frame: NSRect(x: 0, y: 0, width: 560, height: ControlPlaneTaskBannerMetrics.height))
        banner.update(task: reviewTask, model: model, windowState: nil)
        banner.layoutSubtreeIfNeeded()
        #expect(banner.accessibilityIdentifier() == "control-plane-task-banner")
        let approveBtn = try #require(button(L10n.tr("Pass and Archive"), in: banner))
        let rejectBtn = try #require(button(L10n.tr("Send Back"), in: banner))
        let detailBtn = try #require(button(L10n.tr("Details"), in: banner))
        let cancelBtn = try #require(button(L10n.tr("Cancel"), in: banner))
        #expect(!approveBtn.isHidden)
        #expect(!rejectBtn.isHidden)
        #expect(!detailBtn.isHidden)
        #expect(cancelBtn.isHidden)
        #expect(rejectBtn.frame.maxX <= approveBtn.frame.minX)
        #expect(approveBtn.frame.maxX <= detailBtn.frame.minX)

        let queuedTask = ControlPlaneTask(
            entityId: "t-detail",
            workspace: "ws-a",
            title: "待派发任务详情",
            prompt: "检查日志并输出报告",
            status: .queued,
            folder: "fld-1",
            waitingReason: "target_machine_offline",
            dispatchError: "worker offline"
        )
        let detail = ControlPlaneTaskDetailNSView(frame: NSRect(x: 0, y: 0, width: 760, height: 540))
        detail.update(task: queuedTask, folderName: "Backend", resolvedDirectory: "/tmp/backend", model: model, windowState: nil)
        detail.layoutSubtreeIfNeeded()
        #expect(detail.accessibilityIdentifier() == "control-plane-task-detail")
        #expect(button(L10n.tr("Dispatch Now"), in: detail)?.isHidden == false)
        #expect(button(L10n.tr("Pass"), in: detail)?.isHidden == true)
        #expect(button(L10n.tr("Task Overview"), in: detail)?.isHidden == false)
    }

    @Test func createSheetPrefillsFolderAndTitle() throws {
        let (vm, _, _) = fixture()
        let choices = [
            ControlPlaneWorkspaceChoice(
                id: "w",
                name: "Work",
                cwd: "/tmp/ws",
                folders: [ControlPlaneFolderChoice(id: "fld-1", name: "Backend", resolvedCwd: "/tmp/ws/backend")]
            )
        ]
        let sheet = ControlPlaneCreateSheet(
            presentation: vm,
            workspaceChoices: choices,
            initialFolder: "fld-1",
            initialTitle: "跟进：重构侧栏",
            initialPrompt: "请继续处理未完成任务"
        )
        let view = try #require(sheet.window?.contentView)
        let popups = descendants(view).compactMap { $0 as? NSPopUpButton }
        let folderPopup = try #require(popups.first { $0.accessibilityLabel() == L10n.tr("Target Folder") })
        #expect(folderPopup.indexOfSelectedItem == 1)
        let title = try #require(descendants(view).compactMap { $0 as? NSTextField }.first { $0.placeholderString == L10n.tr("Task Title") })
        #expect(title.stringValue == "跟进：重构侧栏")
        let prompt = try #require(descendants(view).compactMap { $0 as? NSTextView }.first { !$0.isFieldEditor })
        #expect(prompt.string == "请继续处理未完成任务")
    }
    private func exerciseConfirmation(_ button: NSButton, in window: NSWindow, confirm: Bool) {
        window.orderFront(nil)
        let result = ConfirmSheetProbe.respond(in: window, open: { button.performClick(nil) }) { panel in
            let id = confirm ? "confirm-sheet-action" : "confirm-sheet-cancel"
            #expect(ConfirmSheetProbe.pressButton(id, in: panel))
        }
        #expect(result.attached)
        #expect(!result.timedOut)
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func button(_ title: String, in view: NSView) -> NSButton? { descendants(view).compactMap { $0 as? NSButton }.first { $0.title == title } }
}

private actor ControlPlaneAppSpy {
    var requests: [BrokerRequest] = []
    var taskReads = 0
    var commandOps: [String] = [], commandIds: [String] = []
    private var fail = false, old = false, created = false, dispatchEnabled = false
    func failCommands() { fail = true }
    func useOldBroker() { old = true }
    func respond(_ req: BrokerRequest) -> BrokerResponse {
        requests.append(req)
        switch req {
        case .controlPlaneQuery(let op, _):
            if old { return .error("unknown variant control_plane_query") }
            switch op {
            case "task.list":
                taskReads += 1
                var tasks = [task("queued", "queued"), task("review", "in_review"), task("attention", "needs_attention")]
                if created { tasks.append(task("created", "queued", title: "New")) }
                return .controlPlaneReply(.array(tasks))
            case "approval.list": return .controlPlaneReply(.array([approval()]))
            case "ha.status": return .controlPlaneReply(.object(["role": .string("standby"), "fencing_token": .integer(2), "expires_at": .integer(100), "leader_node": .string("other")]))
            case "dispatch.status":
                return .controlPlaneReply(.object([
                    "enabled": .bool(dispatchEnabled),
                    "accept_remote_dispatch": .bool(false),
                    "scope_id": .string("global"),
                    "max_concurrent_tasks": .integer(2),
                    "daily_dispatch_cap": .integer(10),
                    "daily_dispatched": .integer(0),
                    "default_agent": .string("antigravity"),
                    "default_isolation": .string("cow"),
                    "ha_role": .null,
                    "dormant": .bool(!dispatchEnabled),
                    "active_tracked": .integer(0),
                    "tracked_tasks": .array([]),
                    "deferred": .array([])
                ]))
            default: return .controlPlaneReply(.object(["queued": .integer(1), "in_review": .integer(1), "needs_attention": .integer(1)]))
            }
        case .engineSettingsGet:
            let data = Data("{\"auto_dispatch\":{\"enabled\":\(dispatchEnabled),\"max_concurrent_tasks\":2}}".utf8)
            return .engineSettings(value: data, revision: 1)
        case .engineSettingsPatch(let patchJSON):
            if let obj = try? JSONSerialization.jsonObject(with: patchJSON) as? [String: Any],
               let ad = obj["auto_dispatch"] as? [String: Any],
               let en = ad["enabled"] as? Bool {
                dispatchEnabled = en
            }
            return .engineSettings(value: patchJSON, revision: 2)
        case .controlPlaneCommand(let id, let op, _):
            commandOps.append(op); commandIds.append(id)
            if fail { return .error("network_required: sync login required") }
            if op == "task.create" { created = true; return .controlPlaneReply(task("created", "queued", title: "New")) }
            if op == "approval.resolve" { return .controlPlaneReply(approval()) }
            return .controlPlaneReply(task("review", "in_review"))
        default: return .error("unexpected request")
        }
    }
    private func task(_ id: String, _ status: String, title: String = "Task") -> ControlPlaneValue {
        .object(["entity_id": .string(id), "title": .string(title), "prompt": .string("prompt"), "workspace": .string("w"), "status": .string(status), "history_sessions": .array([.string("session-1")])])
    }
    private func approval() -> ControlPlaneValue {
        .object(["entity_id": .string("approval"), "title": .string("Approval"), "status": .string("open"),
            "options": .array([.object(["id": .string("reopen"), "label": .string("重新开启"), "effect": .string("reopen_cycle")])])])
    }
}

@MainActor
private final class ControlPlaneWeak<T: AnyObject> {
    weak var value: T?
    init(_ value: T) { self.value = value }
}

@MainActor
private enum AppKitMainLoopShield {
    private static var installed = false

    static var isSwiftPMTestingHost: Bool {
        ProcessInfo.processInfo.processName == "swiftpm-testing-helper"
    }

    static func installForProcessIfNeeded() async {
        guard !installed else { return }
        installed = true
        await withCheckedContinuation { ready in
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    ready.resume()
                    // Once AppKit is initialized in swiftpm-testing-helper, deferred
                    // window, animation, or event work can call CFRunLoopStop(CFRunLoopGetMain())
                    // long after the AppKit suite finishes. SwiftPM's outer
                    // swift_task_asyncMainDrainQueue() runs a single CFRunLoopRun() and
                    // immediately exits 0 if it returns, truncating later suites. Keep a
                    // nested loop alive for the lifetime of swiftpm-testing-helper; Swift
                    // Testing exits directly from __swiftPMEntryPoint once all suites finish.
                    while true {
                        let ran = autoreleasepool {
                            RunLoop.main.run(mode: .default, before: .distantFuture)
                        }
                        if !ran {
                            Thread.sleep(forTimeInterval: 0.01)
                        }
                    }
                }
            }
        }
    }
}

struct AppKitTestScope: SuiteTrait, TestScoping {
    @MainActor
    static func withScope(_ body: @Sendable () async throws -> Void) async throws {
        if AppKitMainLoopShield.isSwiftPMTestingHost {
            await AppKitMainLoopShield.installForProcessIfNeeded()
            try await body()
            return
        }
        // Non-SwiftPM hosts (such as Xcode's xctest runner) manage their own
        // outer run loop lifetime; keep the nested loop scoped to this suite.
        var running = true
        await withCheckedContinuation { ready in
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    ready.resume()
                    while running {
                        let ran = autoreleasepool {
                            RunLoop.main.run(mode: .default, before: .distantFuture)
                        }
                        if !ran {
                            Thread.sleep(forTimeInterval: 0.01)
                        }
                    }
                }
            }
        }
        defer {
            running = false
            RunLoop.main.perform {}
        }
        try await body()
    }

    @MainActor
    func provideScope(
        for test: Test, testCase: Test.Case?, performing body: @Sendable () async throws -> Void
    ) async throws {
        try await Self.withScope(body)
    }
}

@MainActor
@Suite(.serialized)
struct PostAppKitMainLoopTests {
    @Test func testHostSurvivesMainLoopStopAfterAppKitScopeExits() async throws {
        try await AppKitTestScope.withScope {}
        guard AppKitMainLoopShield.isSwiftPMTestingHost else { return }
        await withCheckedContinuation { nextTurn in
            DispatchQueue.main.async {
                CFRunLoopStop(CFRunLoopGetMain())
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) {
                    nextTurn.resume()
                }
            }
        }
    }
}
