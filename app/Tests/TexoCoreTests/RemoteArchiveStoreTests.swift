import Foundation
import Testing
@testable import TexoCore

struct RemoteArchiveStoreTests {
    private func session(_ remote: String = "a") throws -> Session {
        let body: [String: Any] = ["id": "same", "title": "Task", "kind": "agent_stream",
            "command": ["texo-agent", "--stdio"], "cwd": "/project", "env": [["SECRET", "private"]],
            "state": "busy", "liveness": "hosted", "socket": "/run/live.sock", "pid": 77,
            "created_at": 123, "parent": "parent"]
        return try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: body))
            .tagged(origin: .init(name: remote, socket: "/tmp/\(remote).sock"))
    }

    @Test func restartRetainsIntentAndSafeMetadataWithoutLiveEnvironment() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("archives.json")
        var store = RemoteArchiveStore()
        let a = try session(), b = try session("b")
        try store.set(true, session: a, pending: true, at: url)
        try store.set(true, session: b, pending: true, at: url)
        let restored = RemoteArchiveStore.load(at: url)
        #expect(Set(restored.sessions.map(\.id)) == ["a/same", "b/same"])
        #expect(restored.sessions.allSatisfy { $0.archived && $0.attachTarget == nil && $0.state == .idle })
        #expect(restored.sessions.first { $0.id == a.id }?.parent == "a/parent")
        #expect(restored.entries.values.allSatisfy { $0.pending })
        #expect(!String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("private"))
        if case let .agentStream(command, cwd, env, _) = try #require(restored.sessions.first).kind {
            #expect(command == ["texo-agent", "--stdio"] && cwd == "/project" && env.isEmpty)
        } else { Issue.record("Agent metadata lost") }
    }

    @Test func lateSourceUpdatesCannotUndoOfflineIntentAndOldAcknowledgmentCannotConsumeRestore() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var store = RemoteArchiveStore()
        let a = try session()
        try store.set(true, session: a, pending: true, at: url)
        let first = try #require(store.entries[a.id]).token
        #expect(store.applying(to: a).archived)
        try store.set(false, session: a, pending: true, at: url)
        let restore = try #require(store.entries[a.id]).token
        try store.acknowledge(a.id, token: first, at: url)
        #expect(store.entries[a.id]?.pending == true && store.entries[a.id]?.token == restore)
        var oldArchive = a; oldArchive.archived = true
        #expect(!store.applying(to: oldArchive).archived)
        try store.acknowledge(a.id, token: restore, at: url)
        #expect(RemoteArchiveStore.load(at: url).entries.isEmpty)
    }

    @Test func confirmedArchiveRemainsDiscoverableButSourceCanRestoreIt() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let a = try session()
        var store = RemoteArchiveStore()
        try store.set(true, session: a, pending: true, at: url)
        try store.acknowledge(a.id, token: #require(store.entries[a.id]).token, at: url)
        let loaded = RemoteArchiveStore.load(at: url)
        #expect(loaded.sessions.first?.archived == true && loaded.entries[a.id]?.pending == false)
        #expect(!loaded.applying(to: a).archived)
    }

    @Test func failedSaveDoesNotChangeIntentAndDeleteIsScopedToQualifiedID() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("archive.json")
        var store = RemoteArchiveStore()
        let a = try session(), b = try session("b")
        try store.set(true, session: a, pending: true, at: url)
        try store.set(true, session: b, pending: true, at: url)
        let previous = store.entries
        let blocked = url.appendingPathComponent("child")
        #expect(throws: (any Error).self) { try store.set(false, session: a, pending: true, at: blocked) }
        #expect(store.entries == previous && RemoteArchiveStore.load(at: url).entries == previous)
        try store.remove([a.id], at: url)
        #expect(RemoteArchiveStore.load(at: url).sessions.map(\.id) == [b.id])
    }

    @Test func indexIncludesRemoteArchivesWithoutChangingLocalLifecycleFacts() throws {
        var a = try session(); a.archived = true
        let b = try session("b")
        var index = ActiveSessionIndex()
        index.replace([a, b])
        #expect(index.sessions.map(\.id) == [b.id] && index.archives[a.id]?.archived == true)
        #expect(index.localArchives.isEmpty && index.localArchivedIDs.isEmpty)
        let revision = index.archiveRevision
        index.update(b, position: 1)
        #expect(index.archiveRevision == revision)
        a.archived = false
        index.update(a, position: 0)
        #expect(index.archives.isEmpty && index.archivedIDs.isEmpty)
    }

    @Test func shellWithAnAgentHandleRemainsAnAgentAfterOfflineRestart() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let json = #"{"id":"shell","title":"Shell","kind":"terminal","command":["zsh"],"cwd":"/project","state":"exited","code":0,"liveness":"restorable","created_at":1,"agent":{"tool":"codex","id":"thread","cwd":"/project"}}"#
        let session = try JSONDecoder().decode(Session.self, from: Data(json.utf8))
            .tagged(origin: .init(name: "a", socket: "/tmp/a.sock"))
        var store = RemoteArchiveStore()
        try store.set(true, session: session, pending: true, at: url)
        let restored = try #require(RemoteArchiveStore.load(at: url).sessions.first)
        #expect(restored.isAgentSession && restored.agent == session.agent)
    }
}
