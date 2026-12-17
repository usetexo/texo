import TexoCore
import Foundation
import Testing
@testable import TexoApp

@MainActor
@Suite(.serialized, WorkspaceStoreTestScope())
struct WorkspaceInitialLoadTests {
    private func content() -> Workspaces {
        var layout = SidebarLayout()
        layout.addFolder(name: "Review", id: "load-folder")
        layout.placement["load-session"] = "load-folder"
        layout.setTags(["original"], for: "load-session")
        return Workspaces(list: [Workspace(id: "load-ws", name: "Loaded", layout: layout,
                                           members: ["load-session"])])
    }

    /// Synthetic fixtures share the process-wide `WebCredentialVault` with other
    /// suites in the serial Core runner, so a peer layout can otherwise be
    /// adopted into this case's private store after the vault records an edit.
    /// The flag is the existing probe/test escape hatch for exactly that; it
    /// changes no product assertion.
    private func isolated(_ model: WorkspaceModel) -> WorkspaceModel {
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        return model
    }

    private func command(_ model: WorkspaceModel, _ value: [String: Any]) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: value)
        return try #require(JSONSerialization.jsonObject(with: await model.applyWorkspaceCommand(data)) as? [String: Any])
    }

    @Test func layoutBroadcastAndRestartKeepClickedWorkspacePresentation() async throws {
        var layout = SidebarLayout()
        layout.addFolder(name: "Group", id: "fold-group")
        let seed = Workspaces(list: [Workspace(id: "other", name: "Other"),
            Workspace(id: "fold-ws", name: "Fold", layout: layout, members: ["fold-session"])])
        try #require(WorkspacesStore.save(seed.businessCache))
        try #require(SidebarViewStateStore.save(.init(layout: WorkspaceLocalViewState(seed))))
        let model = isolated(WorkspaceModel(initialWorkspaces: { WorkspacesStore.load() }))
        defer { model.stop() }
        try #require(model.layoutReliabilityOwnsReplica, "fixture must own its workspace store")
        model.activeWindow.workspaceID = "other"
        let clicked = WindowState()
        clicked.workspaceID = "fold-ws"
        model.toggleCollapsed("fold-group", in: clicked)
        model.workspaces.currentID = "fold-ws"
        model.updateLayout(in: clicked) {
            $0.rightPane = "fold-session"
            $0.rightPaneFraction = 0.42
        }
        #expect(await model.flushWorkspaceWrites())
        let saved = try #require(SidebarViewStateStore.load().layout)
        #expect(saved.workspaces["fold-ws"]?.collapsed == ["fold-group"])

        var engine = model.workspaces.businessCache
        engine.updateLayout(of: "fold-ws") { $0.addFolder(name: "New", id: "new") }
        model.restorePersistedWorkspaces(engine, stamp: nil)
        #expect(!model.hasPendingWorkspaceWrites)
        #expect(model.workspaces.currentID == "fold-ws")
        let reloaded = model.layout(in: clicked)
        #expect(reloaded.folder("fold-group")?.collapsed == true)
        #expect(reloaded.folder("new")?.collapsed == false)
        #expect(reloaded.rightPane == "fold-session")
        #expect(reloaded.rightPaneFraction == 0.42)

        model.updateLayout(in: clicked) { $0.rename("new", to: "Renamed") }
        #expect(await model.flushWorkspaceWrites())
        let disk = try #require(WorkspacesStore.load())
        #expect(disk == model.workspaces.businessCache)
        let restarted = try #require(SidebarViewStateStore.load().layout).applying(to: disk)
        #expect(restarted == model.workspaces)
        #expect(restarted["fold-ws"]?.layout.folder("fold-group")?.collapsed == true)
    }

    @Test func startingWithSavedPresentationDoesNotEnqueueAnEngineWrite() async throws {
        var layout = SidebarLayout()
        layout.addFolder(name: "Restart", id: "restart-folder")
        layout.toggleCollapsed("restart-folder")
        let expected = Workspaces(list: [.init(id: "restart-ws", name: "Restart", layout: layout)])
        let cache = expected.businessCache
        #expect(WorkspacesStore.save(cache))
        #expect(SidebarViewStateStore.save(.init(layout: WorkspaceLocalViewState(expected))))
        let model = isolated(WorkspaceModel(initialWorkspaces: { cache }))
        defer { model.stop() }
        #expect(model.workspaces == expected)
        #expect(!model.hasPendingWorkspaceWrites)
        #expect(await model.flushWorkspaceWrites())
        #expect(WorkspacesStore.load() == cache)
    }

    @Test func blockedInitialReadRejectsQueryAndTagTransactionAtTwoSecondDeadline() async throws {
        let original = content()
        #expect(WorkspacesStore.save(original))
        let read = BlockedInitialLayout(original)
        let clock = InitialLayoutTestClock()
        let model = isolated(WorkspaceModel(initialWorkspaces: { nil }, reloadInitialWorkspaces: { read.load() },
            initialWorkspaceNow: { clock.now }, waitForInitialWorkspaceLoad: { await clock.wait() }))
        defer { read.release(); clock.wakeAll(); model.stop() }
        // Startup broker/UI events can populate part of the default tree. Content
        // alone is not proof that the user's persisted layout has been loaded.
        model.workspaces = Workspaces(list: [Workspace(id: "partial", name: "Partial", members: ["partial-session"])])
        model.publishWorkspaceLayout()
        #expect(WorkspacesStore.load() == original)
        let queryData = try JSONSerialization.data(withJSONObject: ["op": "query"])
        // session set --tag enters through this envelope. Admission must reject
        // before journal/quiesce/execute, even before validating its payload.
        let setData = try JSONSerialization.data(withJSONObject: ["op": "layout_transaction", "action": "execute",
            "command": ["op": "manage_session", "session": "load-session",
                        "action": ["kind": "metadata", "tags": ["changed"]]]])
        let query = Task { await model.applyWorkspaceCommand(queryData) }
        let set = Task { await model.applyWorkspaceCommand(setData) }
        await clock.waitForSleepers(2)
        await read.waitUntilStarted()
        // Both requests have armed the production default two-second deadline.
        // A busy host may delay execution, but cannot change this virtual instant.
        clock.advance(by: .milliseconds(1999))
        await clock.waitForSleepers(2)
        #expect(clock.sleeperCount == 2, "both requests still wait before the deadline")
        #expect(read.count == 1, "concurrent requests share one blocked read")
        clock.advance(by: .milliseconds(1))
        let data = await [query.value, set.value]
        let responses = try data.map { try #require(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
        for response in responses {
            #expect(response["outcome"] as? String == "rejected")
            #expect((response["error"] as? String)?.contains("布局正在加载") == true)
            #expect(response["value"] == nil, "unloaded layout must never escape as a successful projection")
        }
        #expect(read.count == 1, "concurrent requests share the blocked read")
        #expect(WorkspacesStore.load() == original, "tag rejection must leave disk membership/folders/tags intact")
        #expect(!FileManager.default.fileExists(atPath: Paths.root() + "/layout-operations/native/receipts.json"))
        // Finish the real worker before retiring this model/test root. The late
        // load may hydrate; neither rejected command is replayed.
        let loading = model.initialWorkspaceLoadTask
        #expect(loading != nil)
        read.release()
        await loading?.value
        #expect(model.workspaces == original)
        #expect(WorkspacesStore.load() == original)
        #expect(!model.hasPendingWorkspaceWrites)
    }

    @Test func queryWaitsForLoadThenReturnsMembershipFolderAndTags() async throws {
        let original = content()
        let read = DelayedInitialLayout(original, delay: 0.15)
        let model = isolated(WorkspaceModel(initialWorkspaces: { nil }, reloadInitialWorkspaces: { read.load() }))
        defer { model.stop() }
        let response = try await command(model, ["op": "query"])
        let object = try #require(response["value"])
        let loaded = try JSONDecoder().decode(Workspaces.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(loaded == original)
        #expect(loaded.owner(of: "load-session") == "load-ws")
        #expect(loaded.currentLayout.tags(of: "load-session") == ["original"])
        #expect(!model.hasPendingWorkspaceWrites, "disk adoption must not invent an unwritten revision")
    }

    @Test func verifiedEmptyLayoutIsReadyWithoutFullReload() async throws {
        let empty = Workspaces()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("verified-empty-" + UUID().uuidString)
        let url = root.appendingPathComponent("workspaces.json")
        #expect(WorkspacesStore.save(empty, to: url))
        defer { try? FileManager.default.removeItem(at: root) }
        let read = DelayedInitialLayout(nil, delay: 0)
        let model = isolated(WorkspaceModel(initialWorkspaces: { empty }, reloadInitialWorkspaces: { read.load() },
                                   storedInitialLayoutHasContent: { WorkspacesStore.storedLayoutHasContent(from: url) }))
        defer { model.stop() }
        let response = try await command(model, ["op": "query"])
        #expect(response["error"] == nil)
        #expect(response["value"] != nil)
        let next = try await command(model, ["op": "query"])
        #expect(next["layoutGeneration"] as? String == response["layoutGeneration"] as? String)
        #expect(read.count == 0, "a confirmed empty disk needs only the read-only witness, not a full reload")
    }

    @Test func emptyInitialSnapshotCannotAnswerOverNonemptyDisk() async throws {
        try await rejectEmptySnapshot(initiallyLoaded: false)
    }

    @Test func emptyReplacementAfterSuccessfulLoadCannotAnswerOverNonemptyDisk() async throws {
        try await rejectEmptySnapshot(initiallyLoaded: true)
    }

    private func rejectEmptySnapshot(initiallyLoaded: Bool) async throws {
        let original = content()
        #expect(WorkspacesStore.save(original))
        let empty = Workspaces()
        let clock = InitialLayoutTestClock()
        let model = isolated(WorkspaceModel(initialWorkspaces: { initiallyLoaded ? original : empty },
                                   reloadInitialWorkspaces: { empty },
                                   initialWorkspaceNow: { clock.now },
                                   waitForInitialWorkspaceLoad: { await clock.wait() }))
        defer { clock.wakeAll(); model.stop() }
        if initiallyLoaded { model.workspaces = empty }
        let query = try JSONSerialization.data(withJSONObject: ["op": "query"])
        let set = try JSONSerialization.data(withJSONObject: ["op": "set_tags", "workspace": "load-ws",
                                                              "session": "load-session", "tags": ["changed"]])
        let queried = Task { await model.applyWorkspaceCommand(query) }
        let written = Task { await model.applyWorkspaceCommand(set) }
        await clock.waitForSleepers(2)
        clock.advance(by: .milliseconds(1999))
        await clock.waitForSleepers(2)
        #expect(clock.sleeperCount == 2)
        clock.advance(by: .milliseconds(1))
        let replies = await [queried.value, written.value]
        for data in replies {
            let response = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(response["outcome"] as? String == "rejected")
            #expect((response["error"] as? String)?.contains("布局正在加载") == true)
            #expect(response["value"] == nil, "empty snapshots must not escape as authoritative layouts")
        }
        await model.initialWorkspaceLoadTask?.value
        #expect(WorkspacesStore.load() == original, "rejected empty snapshots cannot change durable ownership/tags")
    }

    @Test func emptyReplacementRecoversPersistedOwnershipBeforeAnswering() async throws {
        let original = content()
        #expect(WorkspacesStore.save(original))
        let model = isolated(WorkspaceModel(initialWorkspaces: { original }))
        defer { model.stop() }
        model.workspaces = Workspaces()
        let response = try await command(model, ["op": "query"])
        let value = try #require(response["value"])
        let loaded = try JSONDecoder().decode(Workspaces.self, from: JSONSerialization.data(withJSONObject: value))
        #expect(loaded == original)
        #expect(loaded.owner(of: "load-session") == "load-ws")
        #expect(loaded.currentLayout.tags(of: "load-session") == ["original"])
        #expect(!model.hasPendingWorkspaceWrites)
        #expect(WorkspacesStore.load() == original)
    }

    @Test func tagWriteWaitsForLoadAndPreservesOwnership() async throws {
        let original = content()
        #expect(WorkspacesStore.save(original))
        let read = DelayedInitialLayout(original, delay: 0.15)
        let model = isolated(WorkspaceModel(initialWorkspaces: { nil }, reloadInitialWorkspaces: { read.load() }))
        defer { model.stop() }
        let response = try await command(model, ["op": "set_tags", "workspace": "load-ws",
            "session": "load-session", "tags": ["changed"]])
        #expect(response["error"] == nil)
        let saved = try #require(WorkspacesStore.load())
        #expect(saved.owner(of: "load-session") == "load-ws")
        #expect(saved.currentLayout.placement["load-session"] == "load-folder")
        #expect(saved.currentLayout.tags(of: "load-session") == ["changed"])
        let core = try CoreLayoutBridge.hostHandle(root: Paths.root(), machine: MachineIdentity.relayName(), request: ["op": "query"])
        let projected = try JSONDecoder().decode(Workspaces.self, from: JSONSerialization.data(withJSONObject: core))
        #expect(projected.owner(of: "load-session") == "load-ws")
        #expect(projected.currentLayout.tags(of: "load-session") == ["changed"])
    }

    @Test func loadedQueryDoesNotWaitForPendingWrites() async throws {
        let original = content()
        #expect(WorkspacesStore.save(original))
        let model = isolated(WorkspaceModel(initialWorkspaces: { original }))
        let held = FileManager.default.temporaryDirectory.appendingPathComponent("layout-query-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: held, withIntermediateDirectories: true)
        let release = held.appendingPathComponent("persistence-release")
        defer { try? Data().write(to: release); model.stop() }
        // Put the real persistence queue behind its existing private probe gate.
        // The query must succeed before we release it, independent of CPU latency.
        model.holdLayoutReliabilityPersistence(root: held.path)
        model.workspaces.rename("load-ws", to: "Pending edit")
        #expect(model.hasPendingWorkspaceWrites)
        let response = try await command(model, ["op": "query"])
        #expect(response["error"] == nil)
        #expect(response["value"] != nil)
        #expect(model.hasPendingWorkspaceWrites, "query must answer while its write remains pending")
        #expect(!FileManager.default.fileExists(atPath: release.path))
        try Data().write(to: release)
        #expect(await model.flushWorkspaceWrites())
        try FileManager.default.removeItem(at: held)
    }

    @Test func nativeTransactionBridgeKeepsTheGuiMachineIdentity() async throws {
        let original = content()
        #expect(WorkspacesStore.save(original))
        _ = try CoreLayoutBridge.hostHandle(root: Paths.root(), machine: MachineIdentity.relayName(),
                                          seed: original, request: ["op": "query"])
        // Earlier cases now correctly mirror edits into this private Core journal.
        // Establish this case's tag through its real command API, without resetting it.
        _ = try CoreLayoutBridge.hostHandle(root: Paths.root(), machine: MachineIdentity.relayName(),
            request: ["op": "set_tags", "workspace": "load-ws", "session": "load-session", "tags": ["original"]])
        let model = isolated(WorkspaceModel(initialWorkspaces: { original }))
        defer { model.stop() }
        let capReply = try await command(model, ["op": "layout_transaction", "action": "capabilities"])
        let cap = try #require(capReply["value"] as? [String: Any])
        let layout = try JSONDecoder().decode(Workspaces.self,
            from: JSONSerialization.data(withJSONObject: try #require(cap["layout"])))
        #expect(layout.owner(of: "load-session") == "load-ws")
        #expect(layout.currentLayout.tags(of: "load-session") == ["original"])
        let authority = try #require(cap["authority"] as? [String: Any])
        let edit: [String: Any] = ["op": "manage_session", "session": "load-session",
            "expected_workspace": "load-ws", "action": ["kind": "set", "tags": ["changed"]]]
        let editJSON = String(decoding: try JSONSerialization.data(withJSONObject: edit), as: UTF8.self)
        let savedReply = try await command(model, ["op": "layout_transaction", "action": "execute",
            "intent": ["requestID": UUID().uuidString, "identity": try #require(authority["identity"]),
                       "base": try #require(authority["version"]), "commandJSON": editJSON]])
        let saved = try #require(savedReply["value"] as? [String: Any])
        #expect(saved["outcome"] as? String == "saved")
        #expect(await model.flushWorkspaceWrites())
        let disk = try #require(WorkspacesStore.load())
        #expect(disk.owner(of: "load-session") == "load-ws")
        #expect(disk.currentLayout.placement["load-session"] == "load-folder")
        #expect(disk.currentLayout.tags(of: "load-session") == ["changed"])
    }
}


/// Model and clock run on MainActor, so parking both callers is an ordering
/// proof, not a race against a real timer or a loaded executor.
@MainActor
private final class InitialLayoutTestClock {
    private(set) var now = ContinuousClock.now
    private var sleepers: [CheckedContinuation<Void, Never>] = []
    private var observers: [(Int, CheckedContinuation<Void, Never>)] = []
    var sleeperCount: Int { sleepers.count }
    func wait() async {
        await withCheckedContinuation { continuation in
            sleepers.append(continuation)
            let ready = observers.filter { sleepers.count >= $0.0 }
            observers.removeAll { sleepers.count >= $0.0 }
            for (_, observer) in ready { observer.resume() }
        }
    }
    func waitForSleepers(_ count: Int) async {
        if sleepers.count >= count { return }
        await withCheckedContinuation { observers.append((count, $0)) }
    }
    func advance(by duration: Duration) { now = now.advanced(by: duration); wakeAll() }
    func wakeAll() {
        let pending = sleepers
        sleepers.removeAll()
        for continuation in pending { continuation.resume() }
    }
}

private final class BlockedInitialLayout: @unchecked Sendable {
    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)
    private var released = false
    private var reads = 0
    private var observers: [CheckedContinuation<Void, Never>] = []
    private let value: Workspaces
    init(_ value: Workspaces) { self.value = value }
    func load() -> Workspaces? {
        lock.lock()
        reads += 1
        let ready = observers
        observers.removeAll()
        lock.unlock()
        for observer in ready { observer.resume() }
        signal.wait()
        return value
    }
    func waitUntilStarted() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if reads > 0 { lock.unlock(); continuation.resume() }
            else { observers.append(continuation); lock.unlock() }
        }
    }
    func release() {
        lock.lock()
        let first = !released
        released = true
        lock.unlock()
        if first { signal.signal() }
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return reads }
}

private final class DelayedInitialLayout: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private let value: Workspaces?
    private let delay: TimeInterval
    init(_ value: Workspaces?, delay: TimeInterval) { self.value = value; self.delay = delay }
    func load() -> Workspaces? {
        lock.lock(); reads += 1; lock.unlock()
        Thread.sleep(forTimeInterval: delay)
        return value
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return reads }
}
