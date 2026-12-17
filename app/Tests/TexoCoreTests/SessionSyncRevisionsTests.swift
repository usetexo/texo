import Foundation
import Testing
@testable import TexoCore

struct SessionSyncRevisionsTests {
    private func session(_ changes: [String: Any] = [:]) throws -> Session {
        var value: [String: Any] = ["id": "one", "kind": "terminal", "command": ["bash"], "cwd": "/repo",
            "title": "shell", "task": "work", "state": "idle", "liveness": "hosted", "socket": "/absent", "pid": 1, "created_at": 1]
        value.merge(changes) { _, new in new }
        return try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: value))
    }
    @Test func runtimeAndTouchedFileUpdatesKeepPublicationInputs() throws {
        var index = SessionSyncRevisions()
        index.replace([try session()])
        let original = (index.tasks, index.tabs, index.sidebars)
        for i in 0..<100 {
            index.update(try session(["pid": i + 2, "touched": ["/repo/file-\(i)"], "host_build": "new"]))
        }
        #expect(index.tasks == original.0 && index.tabs == original.1 && index.sidebars == original.2)
        index.update(try session(["state": "busy", "what": "running"]))
        #expect(index.tasks == original.0 && index.tabs == original.1 && index.sidebars == original.2 + 1)
        index.update(try session(["state": "busy", "what": "other progress"]))
        #expect(index.sidebars == original.2 + 1)
        index.update(try session(["task": "new work", "state": "busy"]))
        #expect(index.tasks == original.0 + 1 && index.sidebars == original.2 + 2)
    }
    @Test func webMetadataArchiveRemovalAndRemoteOwnershipInvalidateOnlyTheirLists() throws {
        var index = SessionSyncRevisions()
        let web = try session(["kind": "web", "url": "https://example.com", "content_title": "Page"])
        index.replace([web])
        #expect(index.tasks == 0 && index.tabs == 1 && index.sidebars == 1)
        index.update(try session(["kind": "web", "url": "https://example.com", "content_title": "Changed"]))
        #expect(index.tabs == 2 && index.sidebars == 1) // task owns the visible sidebar name
        var remote = web
        remote.origin = RemoteOrigin(name: "remote", socket: "/remote")
        index.update(remote)
        #expect(index.tabs == 3 && index.tasks == 0)
        var archived = web; archived.archived = true
        index.update(archived)
        #expect(index.sidebars == 2)
        index.replace([])
        #expect(index.tabs == 3 && index.sidebars == 2)
        index.replace([web])
        #expect(index.tabs == 4 && index.sidebars == 3)
        index.replace([])
        #expect(index.tabs == 5 && index.sidebars == 4)
    }
}
