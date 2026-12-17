import Foundation
import Testing
@testable import TexoCore

struct RemoteSessionCacheTests {
    private func session(_ id: String, remote: String, archived: Bool = false, parent: String? = nil) throws -> Session {
        var body: [String: Any] = [
            "id": id, "title": "Remote task \(id)", "renamed": true,
            "kind": "agent_stream", "command": ["codex", "app-server"], "cwd": "/project",
            "env": [["PRIVATE_KEY", "do-not-cache"]], "login": true,
            "state": "busy", "liveness": "hosted", "socket": "/remote/run/s.sock", "pid": 77,
            "created_at": 123, "archived": archived,
        ]
        body["parent"] = parent
        return try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: body))
            .tagged(origin: RemoteOrigin(name: remote, socket: "/tmp/r-\(remote).sock"))
    }

    @Test func legacyFileStillDecodesForMigration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("remote-tabs.json")
        var cache = RemoteSessionCache()
        cache.replace(remote: "a", sessions: [try session("same", remote: "a"), try session("child", remote: "a", parent: "same")])
        try JSONEncoder().encode(cache).write(to: url)
        let restored = RemoteSessionCache.load(at: url).sessions
        #expect(Set(restored.map(\.id)) == ["a/same", "a/child"])
        #expect(restored.first { $0.id == "a/child" }?.parent == "a/same")
        #expect(restored.allSatisfy { $0.attachTarget == nil && $0.state == .idle })
        let (machines, origins) = cache.directoryCache()
        #expect(origins == ["a": "/tmp/r-a.sock"])
        #expect(((machines["a"] as? [String: Any])?["sessions"] as? [Any])?.count == 2)
    }

    @Test func freshRemoteListReplacesDeletedAndArchivedTabsWithoutTouchingOtherMachines() throws {
        var cache = RemoteSessionCache()
        cache.replace(remote: "a", sessions: [try session("old", remote: "a"), try session("keep", remote: "a")])
        cache.replace(remote: "b", sessions: [try session("old", remote: "b")])
        cache.replace(remote: "a", sessions: [try session("keep", remote: "a"), try session("archived", remote: "a", archived: true)])
        #expect(Set(cache.sessions.map(\.id)) == ["a/keep", "b/old"])
        let unchanged = !cache.replace(remote: "a", sessions: [try session("keep", remote: "a")])
        let removed = cache.remove(remote: "a")
        #expect(unchanged && removed)
        #expect(cache.sessions.map(\.id) == ["b/old"])
    }

    @Test func absentOrBrokenCacheDoesNotPreventStartup() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(RemoteSessionCache.load(at: url).sessions.isEmpty)
        try Data("broken".utf8).write(to: url)
        #expect(RemoteSessionCache.load(at: url).sessions.isEmpty)
    }
}
