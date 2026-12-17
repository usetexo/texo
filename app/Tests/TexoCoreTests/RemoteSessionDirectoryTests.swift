import Foundation
import Testing
@testable import TexoCore

struct RemoteSessionDirectoryTests {
    private func origin(_ remote: String) -> RemoteOrigin { RemoteOrigin(name: remote, socket: "/tmp/r-\(remote).sock") }

    private func decode(_ body: [String: Any]) throws -> Session {
        try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: body))
    }

    private func session(_ id: String, remote: String, archived: Bool = false, parent: String? = nil,
                         createdAt: UInt64 = 123) throws -> Session {
        var body: [String: Any] = [
            "id": id, "title": "Remote task \(id)", "renamed": true,
            "kind": "agent_stream", "command": ["codex", "app-server"], "cwd": "/project",
            "env": [["PRIVATE_KEY", "do-not-cache"]], "login": true,
            "state": "busy", "what": "cargo test", "liveness": "hosted", "socket": "/remote/run/s.sock", "pid": 77,
            "created_at": createdAt, "archived": archived,
            "agent": ["tool": "codex", "id": "thread-\(id)", "cwd": "/project"],
            "touched": ["/project/a.rs"], "host_build": "abc123",
        ]
        body["parent"] = parent
        return try decode(body).tagged(origin: origin(remote))
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }


    @Test func liveSessionsRoundTripThroughTheRustDirectoryUnchanged() throws {
        let bodies: [[String: Any]] = [
            ["id": "term01", "title": "zsh", "kind": "terminal", "command": ["zsh"], "cwd": "/w",
             "env": [["TEXO_WORKSPACE", "w1"], ["A", "b"]], "login": true, "state": "busy", "what": "make",
             "liveness": "hosted", "socket": "/remote/s.sock", "pid": 9, "created_at": 1, "renamed": true,
             "content_title": "~/w", "task": "修构建", "foreground": "claude", "terminal_reports": true,
             "program_records": [["id": "build/test", "state": "blocked", "inherited_app": "build",
                                  "title": "Tests", "kind": "permission", "msg": "Review?", "progress": 0]],
             "parent": "web002", "agent": ["tool": "claude", "id": "c-1", "cwd": "/w"], "host_build": "abc",
             "touched": ["/w/a.rs", "/w/b.rs"], "handoff": "改了：a\n要看：b\n下一步：c",
             "creation": ["requestId": "4f1c2a7e-0000-4000-8000-000000000001", "workspace": "w1", "folder": "f"]],
            ["id": "web002", "title": "https://example.test", "kind": "web", "url": "https://example.test",
             "profile": "work", "on_host": true, "state": "waiting", "why": "查看结果",
             "liveness": "external", "handle": "tab-7", "created_at": 2],
            ["id": "file03", "title": "notes", "kind": "file", "path": "/w/notes.md", "state": "idle",
             "liveness": "restorable", "created_at": 3],
            ["id": "page04", "title": "设置", "kind": "page", "page": "settings", "state": "exited", "code": 2,
             "liveness": "restorable", "created_at": 4],
            ["id": "agent5", "title": "排期", "kind": "agent_stream", "command": ["texo", "codex-app"], "cwd": "/w",
             "state": "scheduled", "next_at_ms": 1_764_000_000_123 as UInt64, "interval_seconds": 240,
             "liveness": "hosted", "socket": "/remote/a.sock", "pid": 11, "created_at": 5,
             "agent": ["tool": "someday-agent", "id": "x", "cwd": "/w"]],
        ]
        let remote = origin("core")
        let sessions = try bodies.map { try decode($0).tagged(origin: remote) }
        let directory = RemoteSessionDirectory()
        let summary = try directory.reset(remote, sessions: sessions, coreBuild: "abc")
        #expect(summary == .init(active: 5, archived: 0, skipped: 0))
        let back = try directory.sessions("core")
        #expect(back == sessions)
        #expect(back.first?.parent == "core/web002")
        #expect(back.first?.creation?.workspace == "w1")
        if case let .terminal(_, _, env, _) = try #require(back.first).kind {
            #expect(env == [["TEXO_WORKSPACE", "w1"], ["A", "b"]], "活着时环境变量原样留着（认领工作区要读它）")
        } else { Issue.record("terminal kind must round-trip") }
    }


    @Test func archivedSessionsLeaveTheListAndNeverComeBack() throws {
        let remote = origin("a")
        let directory = RemoteSessionDirectory()
        try directory.reset(remote, sessions: [try session("keep", remote: "a", createdAt: 1),
                                               try session("gone", remote: "a", createdAt: 2)])
        let raw = try decode(["id": "gone", "title": "gone", "kind": "page", "page": "x", "state": "idle",
                              "liveness": "restorable", "created_at": 2, "archived": true])
        let applied = try directory.apply("a", event: .sessionChanged(raw))
        #expect(applied?.changed == true && applied?.skipped == false)
        #expect(try directory.sessions("a").map(\.id) == ["a/keep"])
        #expect(try directory.archivedIDs("a") == ["a/gone"])
        #expect(try directory.apply("a", event: .sessionChanged(raw))?.changed == false)
        #expect(try directory.apply("a", event: .layoutChanged(revision: 3)) == nil)

        let added = try session("new", remote: "a", createdAt: 3)
        #expect(try directory.apply("a", event: .sessionAdded(added))?.changed == true)
        #expect(try directory.apply("a", event: .sessionRemoved("keep"))?.changed == true)
        #expect(try directory.sessions("a").map(\.id) == ["a/new"])

        #expect(try directory.offline("a"))
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("remote-sessions.json")
        #expect(directory.save(at: url))
        let restored = RemoteSessionDirectory.load(at: url, legacy: root.appendingPathComponent("remote-tabs.json"))
        #expect(try restored.allSessions().map(\.id) == ["a/new"])
    }

    @Test func offlineSnapshotsAreIdleWithoutHostOrEnvironmentAndKeepTheirOrigin() throws {
        let remote = origin("a")
        let directory = RemoteSessionDirectory()
        try directory.reset(remote, sessions: [try session("one", remote: "a")])
        let live = try #require(try directory.sessions("a").first)
        #expect(live.state == .busy(what: "cargo test") && live.attachTarget != nil)

        #expect(try directory.offline("a"))
        #expect(try !directory.offline("a"), "已经掉线就什么都不做")
        let offline = try #require(try directory.sessions("a").first)
        #expect(offline.id == "a/one" && offline.origin == remote)
        #expect(offline.state == .idle && offline.liveness == .restorable && offline.attachTarget == nil)
        #expect(offline.touched.isEmpty && offline.hostBuild == nil)
        #expect(offline.agent?.id == "thread-one" && offline.displayName == "Remote task one")
        if case let .agentStream(_, cwd, env, login) = offline.kind {
            #expect(cwd == "/project" && env.isEmpty && login)
        } else { Issue.record("Agent tab kind must survive going offline") }
        #expect(try directory.machines() == [.init(machine: "a", offline: true, active: 1, archived: 0, coreBuild: nil)])

        #expect(try directory.forget("a"))
        #expect(try directory.allSessions().isEmpty)
    }

    @Test func eventsLandingAfterGoingOfflineStillPersistIdleSnapshots() throws {
        let directory = RemoteSessionDirectory()
        try directory.reset(origin("a"), sessions: [try session("one", remote: "a", createdAt: 1)])
        #expect(try directory.offline("a"))
        #expect(try directory.apply("a", event: .sessionAdded(try session("two", remote: "a", createdAt: 2)))?.changed == true)
        #expect(try directory.apply("a", event: .sessionRemoved("one"))?.changed == true)
        #expect(try directory.machines().map(\.offline) == [true])
        #expect(try !directory.offline("a"), "已经掉线：不再收第二次")

        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("remote-sessions.json")
        #expect(directory.save(at: url))
        #expect(!(try String(contentsOf: url, encoding: .utf8)).contains("do-not-cache"))
        let restored = try RemoteSessionDirectory.load(at: url, legacy: root.appendingPathComponent("remote-tabs.json")).allSessions()
        #expect(restored.map(\.id) == ["a/two"])
        #expect(restored.allSatisfy { $0.state == .idle && $0.attachTarget == nil && $0.origin == origin("a") })
    }


    @Test func offlineRestartPreservesRemoteIdentitiesHierarchyAndDisplayMetadata() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("remote-sessions.json")
        let directory = RemoteSessionDirectory()
        try directory.reset(origin("a"), sessions: [try session("same", remote: "a", createdAt: 1),
                                                    try session("child", remote: "a", parent: "same", createdAt: 2)])
        try directory.reset(origin("b"), sessions: [try session("same", remote: "b")])
        #expect(directory.save(at: url))
        let cache = try String(contentsOf: url, encoding: .utf8)
        #expect(!cache.contains("do-not-cache"), "离线缓存不落环境变量")
        #expect(!cache.contains("/project/a.rs"), "改动路径表不进缓存")

        let restored = try RemoteSessionDirectory.load(at: url, legacy: root.appendingPathComponent("remote-tabs.json")).allSessions()
        #expect(Set(restored.map(\.id)) == ["a/same", "a/child", "b/same"])
        #expect(restored.first { $0.id == "a/child" }?.parent == "a/same")
        #expect(restored.first { $0.id == "b/same" }?.displayName == "Remote task same")
        #expect(restored.first { $0.id == "b/same" }?.origin == origin("b"), "socket 随缓存回来")
        #expect(restored.allSatisfy { $0.attachTarget == nil && $0.state == .idle })
        if case let .agentStream(_, cwd, env, login) = try #require(restored.first).kind {
            #expect(cwd == "/project" && env.isEmpty && login)
        } else { Issue.record("Agent tab kind must survive offline restart") }
        #expect(RemoteSessionDirectory.cachedMachines(at: url) == ["a", "b"])
    }

    @Test func forgettingARemoteClearsItFromTheOfflineCache() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("remote-sessions.json")
        let directory = RemoteSessionDirectory()
        try directory.reset(origin("a"), sessions: [try session("x", remote: "a")])
        try directory.reset(origin("b"), sessions: [try session("y", remote: "b")])
        #expect(directory.save(at: url))
        #expect(try directory.forget("a"))
        #expect(try !directory.forget("a"))
        #expect(directory.save(at: url))
        #expect(RemoteSessionDirectory.cachedMachines(at: url) == ["b"])
    }

    @Test func legacyRemoteTabsMigrateOnceIntoTheDirectoryCache() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("remote-sessions.json")
        let legacyURL = root.appendingPathComponent("remote-tabs.json")
        var legacy = RemoteSessionCache()
        legacy.replace(remote: "a", sessions: [try session("same", remote: "a", createdAt: 1),
                                               try session("child", remote: "a", parent: "same", createdAt: 2),
                                               try session("old", remote: "a", archived: true, createdAt: 3)],
                       includeArchived: true)
        legacy.replace(remote: "b", sessions: [try session("same", remote: "b")])
        try JSONEncoder().encode(legacy).write(to: legacyURL)

        let migrated = RemoteSessionDirectory.load(at: url, legacy: legacyURL)
        let sessions = try migrated.allSessions()
        #expect(sessions.map(\.id) == ["a/same", "a/child", "b/same"], "归档的不回来")
        #expect(sessions.first { $0.id == "a/child" }?.parent == "a/same")
        #expect(sessions.first { $0.id == "a/same" }?.origin == origin("a"))
        #expect(sessions.allSatisfy { $0.state == .idle && $0.attachTarget == nil })
        #expect(try migrated.machines().allSatisfy(\.offline), "迁进来的一律算掉线")
        #expect(try migrated.archivedIDs("a") == ["a/old"])
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: legacyURL.path))
        #expect(FileManager.default.fileExists(atPath: legacyURL.appendingPathExtension("migrated").path))

        try JSONEncoder().encode(legacy).write(to: legacyURL)
        try migrated.forget("b")
        #expect(migrated.save(at: url))
        let again = RemoteSessionDirectory.load(at: url, legacy: legacyURL)
        #expect(try again.allSessions().map(\.id) == ["a/same", "a/child"])
        #expect(FileManager.default.fileExists(atPath: legacyURL.path))
    }

    @Test func absentBrokenOrUnknownCacheDoesNotPreventStartup() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("remote-sessions.json")
        let legacy = root.appendingPathComponent("remote-tabs.json")
        #expect(try RemoteSessionDirectory.load(at: url, legacy: legacy).allSessions().isEmpty)
        try Data("broken".utf8).write(to: url)
        #expect(try RemoteSessionDirectory.load(at: url, legacy: legacy).allSessions().isEmpty)
        try Data(#"{"version":99,"machines":{"a":{"sessions":[]}}}"#.utf8).write(to: url)
        #expect(try RemoteSessionDirectory.load(at: url, legacy: legacy).machines().isEmpty)
        try FileManager.default.removeItem(at: url)
        try Data("broken".utf8).write(to: legacy)
        #expect(try RemoteSessionDirectory.load(at: url, legacy: legacy).allSessions().isEmpty)
    }

    @Test func saveReportsActualAtomicWriteCompletion() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("remote-sessions.json")
        #expect(RemoteSessionDirectory().save(at: url))
        let cache = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(cache["version"] as? Int == 1)
        #expect((cache["machines"] as? [String: Any])?.isEmpty == true)
    }

    @Test func writeFailureIsAReceiptFailure() throws {
        let root = temporaryRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("file-instead-of-directory")
        try Data("original bytes".utf8).write(to: parent)
        #expect(!RemoteSessionDirectory().save(at: parent.appendingPathComponent("remote-sessions.json")))
        #expect(try String(contentsOf: parent, encoding: .utf8) == "original bytes")
    }
}
