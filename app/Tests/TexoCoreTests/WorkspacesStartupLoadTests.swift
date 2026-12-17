import Foundation
import Testing
@testable import TexoCore

struct WorkspacesStartupLoadTests {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ws-startup-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appendingPathComponent("workspaces.json")
    }

    @Test func newAndPersistedEmptyLayoutsAreSuccessfulLoads() throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let first = try #require(WorkspacesStore.loadForStartup(from: url, legacy: SidebarLayout()))
        #expect(!first.hasLayoutContent)
        #expect(WorkspacesStore.loadForStartup(from: url, legacy: SidebarLayout()) == first)
    }

    @Test func unreadableDatabaseIsUnavailableAndNeverMigratedOver() throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let db = SQLiteCollections.databaseURL(for: url)
        let bytes = Data("unreadable-database-sentinel".utf8)
        try bytes.write(to: db)
        #expect(WorkspacesStore.loadForStartup(from: url, legacy: SidebarLayout()) == nil)
        #expect(try Data(contentsOf: db) == bytes)
    }

    @Test func missingMigratedDatabaseIsUnavailableRatherThanFreshEmptyLayout() throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let db = SQLiteCollections.databaseURL(for: url)
        try Data().write(to: db.appendingPathExtension("migrated"))
        #expect(WorkspacesStore.loadForStartup(from: url, legacy: SidebarLayout()) == nil)
        #expect(!FileManager.default.fileExists(atPath: db.path))
    }

    @Test func orphanFolderRecordsCannotBeMistakenForAnEmptyDatabase() throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(WorkspacesStore.save(Workspaces(), to: url))
        let db = try SQLiteCollections(url: SQLiteCollections.databaseURL(for: url), kind: "workspaces")
        let folder = try JSONSerialization.data(withJSONObject: ["workspace": "not-in-this-projection",
                                                               "folder": ["id": "f", "name": "Preserve", "order": 0, "collapsed": false]])
        try db.transaction { try db.put("folder", "f", folder) }
        #expect(WorkspacesStore.load(from: url)?.hasLayoutContent == false, "fixture exercises a projection that drops an unmatched folder")
        #expect(WorkspacesStore.storedLayoutHasContent(from: url) == true)
        #expect(WorkspacesStore.loadForStartup(from: url, legacy: SidebarLayout()) == nil)
        #expect(try db.rows("folder").count == 1)
    }

    @Test func emptyDiskWitnessReadsCommittedSnapshotWhileWriterIsPending() throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(WorkspacesStore.save(Workspaces(), to: url))
        let writer = try SQLiteCollections(url: SQLiteCollections.databaseURL(for: url), kind: "workspaces")
        try writer.transaction {
            try writer.put("folder", "pending", Data("{}".utf8))
            #expect(WorkspacesStore.storedLayoutHasContent(from: url) == false,
                    "read-only witness must not acquire the writer lock or expose uncommitted rows")
        }
        #expect(WorkspacesStore.storedLayoutHasContent(from: url) == true)
    }

    @Test func membersAloneAreDurableLayoutContent() throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(WorkspacesStore.save(Workspaces(list: [Workspace(name: "Owned", members: ["s"])]), to: url))
        #expect(WorkspacesStore.storedLayoutHasContent(from: url) == true)
    }
}
