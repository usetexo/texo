import Foundation
import Testing
@testable import TexoCore

struct WebTabRoutingTests {
    private func session(onHost: Bool? = nil) throws -> Session {
        var body: [String: Any] = ["id": "web123", "kind": "web", "url": "https://example.test",
            "profile": "work", "title": "Example", "state": "idle", "liveness": "restorable"]
        body["on_host"] = onHost
        return try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: body))
    }

    @Test func ordinaryAndLegacyTabsOpenOnEachClientRegardlessOfRecordOwner() throws {
        for flag in [nil, false] as [Bool?] {
            let local = try session(onHost: flag)
            #expect(!local.webOnHost && !local.usesRemoteBrowser)
            for machine in ["mac-a", "mac-b"] {
                let received = local.tagged(origin: RemoteOrigin(name: machine, socket: "/tmp/unused.sock"))
                #expect(!received.usesRemoteBrowser)
                #expect(received.url == local.url && received.webProfile == "work")
            }
        }
    }

    @Test func legacyHostBoundTabsOpenLocallyAfterRemoteBrowserRemoval() throws {
        let owner = try session(onHost: true)
        #expect(owner.webOnHost && !owner.usesRemoteBrowser)
        let received = owner.tagged(origin: RemoteOrigin(name: "chosen-mac", socket: "/tmp/unused.sock"))
        #expect(!received.usesRemoteBrowser)
        var cache = RemoteSessionCache()
        cache.replace(remote: "chosen-mac", sessions: [received])
        let restored = try JSONDecoder().decode(RemoteSessionCache.self, from: JSONEncoder().encode(cache))
        #expect(restored.sessions.first?.usesRemoteBrowser == false)
        #expect(restored.sessions.first?.origin == received.origin)
        cache.replace(remote: "chosen-mac", sessions: [try session().tagged(origin: received.origin!)])
        #expect(cache.sessions.first?.usesRemoteBrowser == false)
    }

    @Test func onlyExplicitCreationSendsTheHostBinding() {
        let ordinary = BrokerRequest.createWebSession(url: "https://example.test", title: nil, parent: nil, profile: "work").json(seq: 1)
        #expect(ordinary["on_host"] == nil)
        let pinned = BrokerRequest.createWebSession(url: "https://example.test", title: nil, parent: nil, profile: nil, onHost: true).json(seq: 2)
        #expect(pinned["on_host"] as? Bool == true)
    }
}
