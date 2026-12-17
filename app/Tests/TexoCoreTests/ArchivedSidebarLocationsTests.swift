import Foundation
import Testing
@testable import TexoCore

struct ArchivedSidebarLocationsTests {
    private func root() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(".texo-probe-archive-\(UUID().uuidString)")
    }
    private func fixture(_ id: String = "archived") -> Workspaces {
        var layout = SidebarLayout()
        layout.folders = [.init(id: "folder", name: "原分组")]
        layout.placement[id] = "folder"
        layout.order[id] = 7
        layout.priority[id] = .normal
        layout.setTags(["保留"], for: id)
        layout.setStatus(.done, for: id)
        layout.setSuspended(true, for: id)
        layout.setNote("恢复后的备注", for: id)
        return Workspaces(list: [.init(id: "project", name: "项目", layout: layout, members: [id])])
    }

    @Test func archiveMovesAllRecoveryMetadataOutOfActiveLayoutAndSurvivesRestart() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ArchiveSessions.SidebarLocations(root: root.path)
        let original = fixture()
        let active = try store.archiving("archived", in: original)
        #expect(active.current.members.isEmpty)
        #expect(active.current.layout.placement.isEmpty && active.current.layout.order.isEmpty)
        #expect(active.current.layout.priority.isEmpty)
        #expect(active.current.layout.tags?["archived"] == nil)
        #expect(active.current.layout.notes?["archived"] == nil)
        #expect(active.current.layout.status?["archived"] == nil)
        #expect(active.current.layout.suspended?.contains("archived") != true)
        #expect(active.current.layout.removalImpact(of: "folder").contents == 0)
        let reopened = ArchiveSessions.SidebarLocations(root: root.path)
        let record = try #require(try reopened.record(for: "archived"))
        #expect(record.restoring(in: active) == original)
        #expect(try store.archiving("archived", in: active) == active)
        #expect(try store.record(for: "archived") == record)
    }

    @Test func deletedFolderAndWorkspaceAreNotResurrected() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ArchiveSessions.SidebarLocations(root: root.path)
        var active = try store.archiving("archived", in: fixture())
        active.updateLayout(of: "project") { $0.removeFolder("folder") }
        let record = try #require(try store.record(for: "archived"))
        let restored = record.restoring(in: active)
        #expect(restored.current.layout.folders.isEmpty)
        #expect(restored.owner(of: "archived") == "project")
        #expect(restored.current.layout.placement["archived"] == nil)
        let replacement = Workspaces(list: [.init(id: "new", name: "新项目")])
        let fallback = record.restoring(in: replacement)
        #expect(fallback.list.count == 1 && fallback.owner(of: "archived") == "new")
        #expect(fallback.current.layout.note(of: "archived")?.text == "恢复后的备注")
    }

    @Test func movedFolderRestoresIntoItsCurrentWorkspaceAndLiveEditsWinRetries() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ArchiveSessions.SidebarLocations(root: root.path)
        var original = fixture()
        _ = original.add(name: "新项目", id: "new")
        var active = try store.archiving("archived", in: original)
        active.move(folder: "folder", to: "new")
        let record = try #require(try store.record(for: "archived"))
        var restored = record.restoring(in: active)
        #expect(restored.owner(of: "archived") == "new")
        #expect(restored["new"]?.layout.placement["archived"] == "folder")
        restored.updateLayout(of: "new") { $0.setNote("新的修改", for: "archived") }
        #expect(record.restoring(in: restored) == restored)
    }

    @Test func archiveWriteFailureDoesNotRemoveLivePositions() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("block".utf8).write(to: root.appendingPathComponent("archives"))
        let store = ArchiveSessions.SidebarLocations(root: root.path)
        let original = fixture()
        #expect(throws: (any Error).self) { try store.archiving("archived", in: original) }
        #expect(original.current.layout.placement["archived"] == "folder")
        #expect(store.ids.isEmpty)
    }

    @Test func externalRowsKeepIndependentPositionsAcrossWorkspaces() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = "external:codex:thread"
        let store = ArchiveSessions.SidebarLocations(root: root.path)
        var original = fixture(id)
        var first = original.current
        first.members = []
        original.current = first
        let other = original.add(name: "另一项目", id: "other")
        original.updateLayout(of: other) {
            $0.arrange(external: id, atRoot: true)
            $0.setNote("另一位置", for: id)
        }
        let active = try store.archiving(id, in: original)
        #expect(active["other"]?.layout.rootExternals?.contains(id) != true)
        let record = try #require(try store.record(for: id))
        #expect(record.locations.count == 2)
        #expect(record.restoring(in: active) == original)
        try store.forget(id)
        #expect(try store.record(for: id) == nil)
    }

    @Test func recoveryMetadataIsNotPartOfSerializedActiveWorkspaces() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ArchiveSessions.SidebarLocations(root: root.path)
        let active = try store.archiving("secret-archive", in: fixture("secret-archive"))
        let data = try JSONEncoder().encode(active)
        #expect(String(decoding: data, as: UTF8.self).contains("secret-archive") == false)
        let identity = WorkspaceSyncIdentity(machine: "local", remoteMachines: [:])
        let projection = WorkspaceSyncProjection(active, identity: identity)
        #expect(projection.containsSession("secret-archive", identity: identity) == false)
    }

    @Test func lastFolderRemovalRequiresExactReplay() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("workspaces.json")
        var layout = SidebarLayout()
        layout.folders = [.init(id: "parent", name: "P"), .init(id: "child", name: "C", parent: "parent")]
        let old = Workspaces(list: [.init(id: "w", name: "Workspace", layout: layout)])
        var next = old
        next.updateLayout(of: "w") { $0.removeFolder("parent") }
        let ids: Set<String> = ["parent", "child"]
        #expect(WorkspacesStore.save(old, to: url))
        for removed in [Set<String>(), ["parent"], ids.union(["unknown"])] {
            #expect(!WorkspacesStore.save(next, to: url, intentionallyRemovedFolders: removed))
        }
        #expect(!WorkspacesStore.save(Workspaces(), to: url, intentionallyRemovedFolders: ids))
        #expect(WorkspacesStore.load(from: url) == old)
        #expect(WorkspacesStore.save(next, to: url, intentionallyRemovedFolders: ids))
        #expect(WorkspacesStore.load(from: url) == next)
    }

    @Test func explicitFolderDeletionCanPersistWhileAccidentalWholeTreeLossIsRejected() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("workspaces.json")
        var original = fixture()
        original.updateLayout(of: "project") { $0.folders.append(.init(id: "child", name: "子分组", parent: "folder")) }
        #expect(WorkspacesStore.save(original, to: url))
        var emptied = original
        emptied.updateLayout(of: "project") { $0.removeFolder("folder") }
        #expect(!WorkspacesStore.save(emptied, to: url))
        #expect(WorkspacesStore.load(from: url) == original)
        #expect(WorkspacesStore.save(emptied, to: url, intentionallyRemovedFolders: ["folder", "child"]))
        #expect(WorkspacesStore.load(from: url) == emptied)
    }
}

struct ActiveSessionIndexTests {
    private func session(_ id: String, archived: Bool = false, title: String? = nil) -> Session {
        var session = Session(id: id, kind: .terminal(command: ["zsh"], cwd: "/project", env: [], login: false),
            title: title ?? id, renamed: false, contentTitle: nil, task: nil, foreground: nil, state: .idle,
            liveness: .restorable, createdAt: 0, parent: nil, agent: nil)
        session.archived = archived
        return session
    }

    @Test func normalUpdatesInspectOneRecordRegardlessOfArchiveSize() {
        for count in [0, 20, 20_000] {
            var index = ActiveSessionIndex()
            index.replace([session("active")] + (0..<count).map { session("archive-\($0)", archived: true) })
            let before = index.inspectedRecords
            for step in 0..<100 {
                let active = session("active", title: "更新 \(step)")
                index.update(active, position: 0)
            }
            #expect(index.inspectedRecords - before == 100)
            #expect(index.sessions.count == 1 && index.archivedIDs.count == count)
        }
    }

    @Test func archiveRestoreAndRemovalKeepIndexesConsistent() {
        var index = ActiveSessionIndex()
        index.replace([session("one"), session("two"), session("three")])
        index.update(session("two", archived: true), position: 1)
        #expect(index.sessions.map(\.id) == ["one", "three"])
        #expect(index.localArchives["two"]?.archived == true)
        index.update(session("three"), position: 2)
        index.update(session("two"), position: 1)
        #expect(Set(index.sessions.map(\.id)) == ["one", "two", "three"])
        #expect(index.localArchives.isEmpty && index.archivedIDs.isEmpty)
        index.replace([session("two")])
        #expect(index.positions == ["two": 0] && index.sessions.map(\.id) == ["two"])
    }
}
