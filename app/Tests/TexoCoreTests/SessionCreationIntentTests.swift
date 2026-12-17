import Foundation
import Testing
@testable import TexoCore

struct SessionCreationIntentTests {
    @Test func durableSourceIntentNeverChangesTargetOrCrossesAccounts() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("texo-intent-test-\(UUID())")
        defer{try? FileManager.default.removeItem(at:root)}
        let intent=SessionCreationIntent(workspace:"proton",folder:"project")
        let store=SessionCreationIntentStore(root:root.path)
        let job=SessionCreationIntentStore.Pending(intent:intent,account:"a",target:"demo",tags:["工作"])
        try store.prepare(job);try store.prepare(job)
        #expect(try SessionCreationIntentStore(root:root.path).pending(account:"a")==[job])
        #expect(try store.pending(account:"b").isEmpty)
        var changed=job;changed.intent.workspace="other"
        #expect(throws:(any Error).self){try store.prepare(changed)}
        #expect(try store.pending(account:"a")==[job])
        try store.complete(intent.requestID)
        #expect(try store.pending(account:"a").isEmpty)
    }
    @Test func genericCreationMetadataSurvivesEveryKindBeforeTheFirstBroadcast() throws {
        let intent=SessionCreationIntent(workspace:"proton",folder:"project")
        for request in [BrokerRequest.createSession(command:[],cwd:"",title:nil),
                        .createSession(command:["texo-agent"],cwd:"",title:nil,stream:true),
                        .createWebSession(url:"example.com",title:nil,parent:nil,profile:nil),
                        .createFileSession(path:"/project",title:nil),.createPageSession(page:"playlist",title:nil)] {
            let wire=BrokerRequest.createOnce(request,intent).json(seq:1)
            #expect(wire["req"] as? String=="create_session_once")
            let metadata=try #require(wire["creation"] as? [String:Any])
            #expect(metadata["requestId"] as? String==intent.requestID)
            #expect(metadata["requestID"] == nil)
            #expect(metadata["workspace"] as? String=="proton")
            var row=wire;row["id"]="abc123";row["title"]="test";row["state"]="idle";row["liveness"]="restorable"
            let session=try JSONDecoder().decode(Session.self,from:JSONSerialization.data(withJSONObject:row))
            #expect(session.creation?.requestID==intent.requestID)
            #expect(session.creationPlacement == .init(workspace:"proton",folder:"project"))
        }
    }

    @Test func brokerReceiptDecodesCanonicalIdentityWhileExistingLedgerRemainsReadable() throws {
        let id = "c6de4f93-ec77-4816-97d3-1d2c35c2d84e"
        let response = #"{"seq":7,"res":"creation","receipt":{"intent":{"requestId":"c6de4f93-ec77-4816-97d3-1d2c35c2d84e","resource":"host","workspace":"proton","folder":"project"},"session":"abc123","status":"ready"},"session":null}"#
        guard case let .response(seq, .creation(receipt, session)) = try BrokerDecoder.decode(line: response) else {
            Issue.record("Expected the broker's creation receipt"); return
        }
        #expect(seq == 7)
        #expect(session == nil)
        let intent = try #require(receipt?.intent)
        #expect(intent.requestID == id)
        #expect(intent.resource == "host")
        #expect(intent.placement == .init(workspace: "proton", folder: "project"))
        let stored = try JSONEncoder().encode(intent)
        let object = try #require(JSONSerialization.jsonObject(with: stored) as? [String: Any])
        #expect(object["requestID"] as? String == id)
        #expect(object["requestId"] == nil)
        #expect(try JSONDecoder().decode(SessionCreationIntent.self, from: stored) == intent)
    }

    @Test func conflictingOrMissingCreationIdentityIsRejected() throws {
        for value in [#"{"requestId":"one","requestID":"two"}"#, #"{"workspace":"proton"}"#] {
            #expect(throws: (any Error).self) {
                try JSONDecoder().decode(SessionCreationIntent.self, from: Data(value.utf8))
            }
        }
    }
}
