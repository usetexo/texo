import Foundation
import SQLite3
import Testing
@testable import TexoCore

@Suite("Workspace persistence isolation", .serialized)
struct WorkspacePersistenceTests {
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        private var failing = false
        func append(_ value: String) { lock.lock(); defer { lock.unlock() }; values.append(value) }
        func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return values }
        func fail(_ value: Bool) { lock.lock(); defer { lock.unlock() }; failing = value }
        func shouldFail() -> Bool { lock.lock(); defer { lock.unlock() }; return failing }
    }

    private func edit(_ name: String) -> WorkspacePersistence.Edit {
        .init(before: Workspaces(list: [.init(id: "w", name: "before")]),
              after: Workspaces(list: [.init(id: "w", name: name)]), identity: nil,
              excluded: [], writer: "test", automatic: false, moving: [], removedFolders: [])
    }

    @Test func presentationOnlyEditsSkipEngineAndSurviveBusinessReload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("workspaces.json")
        let viewURL = root.appendingPathComponent("view-state.json")
        var layout = SidebarLayout()
        layout.addFolder(name: "Group", id: "group")
        let before = Workspaces(list: [.init(id: "first", name: "First"),
                                       .init(id: "w", name: "Second", layout: layout)])
        var after = before
        after.currentID = "w"
        after.updateLayout(of: "w") {
            $0.toggleCollapsed("group")
            $0.rightPane = "session"
            $0.rightPaneFraction = 0.42
        }
        let state = State()
        let writer = WorkspacePersistence(url: url, localPresentation: true)
        writer.setEngineSaver { _, _ in state.append("engine-save"); return nil }
        let view = SidebarViewState(layout: WorkspaceLocalViewState(after))
        writer.enqueueOperation({
            guard SidebarViewStateStore.save(view, to: viewURL) else { throw CocoaError(.fileWriteUnknown) }
        }, completed: { _ in })
        writer.enqueue(.init(before: before, after: after, identity: nil, excluded: [], writer: "test",
                             automatic: false, moving: [], removedFolders: []), revision: 1) { _ in }
        #expect(await writer.flush())
        #expect(state.snapshot().isEmpty)
        let persisted = try #require(SidebarViewStateStore.load(from: viewURL).layout)
        #expect(persisted.workspaces["w"]?.collapsed == ["group"])
        #expect(persisted.applying(to: after.businessCache) == after)
    }

    @Test @MainActor func slowWriterDoesNotOccupyUIExecutor() async {
        let gate = DispatchSemaphore(value: 0)
        let state = State()
        let writer = WorkspacePersistence { edit in
            state.append(Thread.isMainThread ? "main" : "worker")
            gate.wait()
            state.append(edit.after.current.name)
            return nil
        }
        writer.enqueue(edit("saved"), revision: 1) { _ in }
        // This callback must run while the disk writer is deliberately blocked.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { state.append("UI responded"); continuation.resume() }
        }
        #expect(state.snapshot().contains("UI responded"))
        #expect(!state.snapshot().contains("saved"))
        gate.signal()
        #expect(await writer.flush())
        #expect(!state.snapshot().contains("main"))
        #expect(state.snapshot().last == "saved")
    }

    @Test func failedEditCannotBeOvertakenAndRetryPreservesOrder() async {
        let state = State(); state.fail(true)
        let writer = WorkspacePersistence { edit in
            if state.shouldFail() { throw CocoaError(.fileWriteNoPermission) }
            state.append(edit.after.current.name)
            return nil
        }
        writer.enqueue(edit("first"), revision: 1) { _ in }
        writer.enqueueOperation({ state.append("sync") }, completed: { _ in })
        writer.enqueue(edit("second"), revision: 2) { _ in }
        #expect(await writer.flush() == false)
        #expect(state.snapshot().isEmpty)
        state.fail(false)
        writer.retry()
        #expect(await writer.flush())
        #expect(state.snapshot() == ["first", "sync", "second"])
    }

    @Test func searchAndSettingsCoalesceWithoutDroppingOrderedEdits() async {
        let gate = DispatchSemaphore(value: 0)
        let state = State()
        let writer = WorkspacePersistence { edit in state.append(edit.after.current.name); return nil }
        writer.enqueueOperation({ gate.wait() }, completed: { _ in })
        for value in 0..<100 {
            writer.submitLatest(key: "search") { state.append("search:\(value)") }
        }
        writer.enqueue(edit("layout"), revision: 1) { _ in }
        writer.submitLatest(key: "settings") { state.append("settings") }
        gate.signal()
        #expect(await writer.flush())
        #expect(state.snapshot() == ["search:99", "layout", "settings"])
    }

    @Test func realFileRoundTripKeepsLatestLayoutInSQLite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-persistence-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("workspaces.json")
        let writer = WorkspacePersistence(url: url)
        writer.enqueue(edit("first"), revision: 1) { _ in }
        writer.enqueue(edit("second"), revision: 2) { _ in }
        #expect(await writer.flush())
        #expect(WorkspacesStore.load(from: url)?.current.name == "second")
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("workspaces.sqlite3").path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("workspaces.sqlite3.migrated").path))
    }

    @Test func guiTagSaveSurvivesLaterCoreTransaction() async throws {
        try await checkGuiTagReplay()
    }

    @Test func previouslyRecordedNativeTagStillReachesCore() async throws {
        try await checkGuiTagReplay(alreadyRecorded: true)
    }

    @Test func failedCoreMirrorRetriesTheOriginalDurableOperations() async throws {
        try await checkGuiTagReplay(blockCore: true)
    }

    @Test func coreClockAheadOfNativeVaultDoesNotRestoreAnOlderTag() async throws {
        try await checkGuiTagReplay(coreClockAhead: true)
    }

    @Test func reassertedNativeTagSurvivesAnAheadCoreClock() async throws {
        try await checkGuiTagReplay(alreadyRecorded: true, coreClockAhead: true)
    }

    @Test func nativeOwnedSessionMissingFromCoreIsCompleteAtAcknowledgement() async throws {
        try await checkGuiTagReplay(coreHasSession: false)
    }

    @Test func nativeWorkspaceAndFolderDependenciesReachCoreAtAcknowledgement() async throws {
        try await checkGuiTagReplay(coreHasLayout: false)
    }

    private func checkGuiTagReplay(alreadyRecorded: Bool = false, blockCore: Bool = false, coreClockAhead: Bool = false, coreHasSession: Bool = true, coreHasLayout: Bool = true) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gui-core-tags-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("workspaces.json")
        let identity = WorkspaceSyncIdentity(machine: "mac-replay")
        var layout = SidebarLayout()
        if !coreHasLayout { layout.addFolder(name: "Parent", id: "p") }
        layout.addFolder(name: "Review", parent: coreHasLayout ? nil : "p", id: "f")
        layout.placement["s"] = "f"
        layout.setTags(["original"], for: "s")
        let before = Workspaces(list: [Workspace(id: "w", name: "Work", layout: layout, members: ["s"])])
        var after = before
        after["w"]?.layout.setTags(["fresh"], for: "s")
        #expect(WorkspacesStore.save(before, to: url))
        var coreSeed = before
        if !coreHasSession {
            var emptyLayout = SidebarLayout()
            emptyLayout.addFolder(name: "Review", id: "f")
            coreSeed = Workspaces(list: [Workspace(id: "w", name: "Work", layout: emptyLayout)])
        }
        if !coreHasLayout { coreSeed = Workspaces() }
        _ = try CoreLayoutBridge.hostHandle(root: root.path, machine: identity.machine, seed: coreSeed, request: ["op": "query"])
        if coreClockAhead {
            for _ in 0..<8 {
                _ = try CoreLayoutBridge.hostHandle(root: root.path, machine: identity.machine,
                    request: ["op": "set_tags", "workspace": "w", "session": "s", "tags": ["original"]])
            }
        }
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: FixedVaultKey())
        if coreHasLayout {
            try vault.collectWorkspaceOperations(local: .init(before, identity: identity), writer: identity.machine)
        } else {
            // Structure and ownership belong to different immutable operations.
            var structure = before
            structure["w"]?.members = []
            structure["w"]?.layout.placement = [:]
            structure["w"]?.layout.setTags([], for: "s")
            try vault.collectWorkspaceOperations(local: .init(structure, identity: identity), writer: identity.machine)
            try vault.recordWorkspaceEdit(from: .init(structure, identity: identity), to: .init(before, identity: identity), writer: identity.machine)
        }
        if alreadyRecorded {
            try vault.recordWorkspaceEdit(from: .init(before, identity: identity), to: .init(after, identity: identity), writer: identity.machine)
        }
        let core = root.appendingPathComponent("layout-host")
        var failureDB: OpaquePointer?
        defer { if let failureDB { sqlite3_close(failureDB) } }
        if blockCore {
            let database = try #require(FileManager.default.contentsOfDirectory(at: core, includingPropertiesForKeys: nil)
                .first { $0.pathExtension == "sqlite3" && $0.lastPathComponent != "transactions.sqlite3" })
            #expect(sqlite3_open(database.path, &failureDB) == SQLITE_OK)
            #expect(sqlite3_exec(failureDB, "CREATE TRIGGER reject_native BEFORE INSERT ON operations BEGIN SELECT RAISE(ABORT,'injected Core merge failure'); END;", nil, nil, nil) == SQLITE_OK)
        }
        let writer = WorkspacePersistence(url: url, vault: vault)
        let edit = WorkspacePersistence.Edit(before: before, after: after, identity: identity, excluded: [],
            writer: identity.machine, automatic: false, moving: [], removedFolders: [])
        let receipts = State()
        writer.enqueue(edit, revision: 1) { receipts.append($0.error == nil ? "saved" : "failed") }
        if blockCore {
            #expect(await writer.flush() == false)
            #expect(!receipts.snapshot().isEmpty)
            #expect(receipts.snapshot().allSatisfy { $0 == "failed" })
            #expect(WorkspacesStore.load(from: url) == before, "a failed mirror must not acknowledge or write the cache")
            let recorded = try #require(vault.exportContainer())
            #expect(vault.syncedWorkspaces()?.applying(to: before, identity: identity).currentLayout.tags(of: "s") == ["fresh"])
            #expect(sqlite3_exec(failureDB, "DROP TRIGGER reject_native;", nil, nil, nil) == SQLITE_OK)
            writer.retry()
            #expect(await writer.flush())
            #expect(vault.exportContainer() == recorded, "retry reuses the original native operations")
        } else {
            #expect(await writer.flush())
        }
        #expect(receipts.snapshot().last == "saved")
        #expect(WorkspacesStore.load(from: url)?.currentLayout.tags(of: "s") == ["fresh"])
        let immediate = try CoreLayoutBridge.hostHandle(root: root.path, machine: identity.machine, request: ["op": "query"])
        let zero = try JSONDecoder().decode(Workspaces.self, from: JSONSerialization.data(withJSONObject: immediate))
        #expect(zero.owner(of: "s") == "w", "the +0s Core read must already include ownership")
        #expect(zero["w"]?.layout.placement["s"] == "f")
        #expect(zero["w"]?.layout.tags(of: "s") == ["fresh"])
        if !coreHasLayout {
            #expect(zero["w"]?.layout.folder("f")?.parent == "p")
            #expect(zero["w"]?.layout.folder("p")?.name == "Parent")
        }
        // No cloud delivery occurs. Reopening the Core host and making an
        // unrelated edit must not materialize the old tag over that saved value.
        let changed = try CoreLayoutBridge.hostHandle(root: root.path, machine: identity.machine,
            request: ["op": "create_folder", "workspace": "w", "id": "later", "name": "Later", "parent": NSNull()])
        let view = try JSONDecoder().decode(Workspaces.self, from: JSONSerialization.data(withJSONObject: changed))
        #expect(view.owner(of: "s") == "w")
        #expect(view["w"]?.layout.placement["s"] == "f")
        #expect(view["w"]?.layout.tags(of: "s") == ["fresh"])
        #expect(WorkspacesStore.save(view, to: url))
        #expect(WorkspacesStore.load(from: url)?["w"]?.layout.tags(of: "s") == ["fresh"])
    }
}
