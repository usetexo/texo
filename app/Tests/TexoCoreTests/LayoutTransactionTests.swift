import Foundation
import Testing
@testable import TexoCore

@Suite("Durable layout operation receipts", .serialized)
struct LayoutTransactionTests {
    private func fixture(_ body: (URL,LayoutTransactionJournal) throws -> Void) throws {
        let root=URL(fileURLWithPath:NSTemporaryDirectory()).appendingPathComponent("texo-layout-receipts-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        try body(root,try LayoutTransactionJournal(root:root.path))
    }
    private func intent(_ journal:LayoutTransactionJournal, command:String="{\"op\":\"rename_workspace\",\"workspace\":\"a\",\"name\":\"A\"}") throws -> LayoutTransactionJournal.Intent {
        .init(requestID:UUID().uuidString.lowercased(),identity:try journal.identity(account:"private-account"),base:.init(epoch:"host-a",generation:"1"),commandJSON:command)
    }
    @Test func unknownSurvivesRestartAndExactDuplicateNeverBecomesTerminal() throws {
        try fixture { root,journal in
            let i=try intent(journal),one=try journal.begin(i)
            #expect(one.outcome == "unknown")
            #expect(try journal.begin(i) == one)
            let restarted=try LayoutTransactionJournal(root:root.path)
            #expect(try restarted.read(i) == one)
            #expect(try restarted.identity(account:"other-account") != i.identity)
            var changed=i;changed = .init(requestID:i.requestID,identity:i.identity,base:i.base,commandJSON:"{}")
            #expect(throws:(any Error).self) {try restarted.begin(changed)}
            #expect(try restarted.read(i)?.outcome == "unknown")
        }
    }
    @Test func terminalPersistsWithoutLayoutOrSensitiveCommandBody() throws {
        try fixture { root,journal in
            let i=try intent(journal,command:"{\"op\":\"note\",\"text\":\"private-note-sentinel\"}")
            _=try journal.begin(i);_=try journal.settle(i,outcome:"saved")
            let data=try Data(contentsOf:root.appendingPathComponent("layout-operations/native/receipts.json"))
            #expect(!String(decoding:data,as:UTF8.self).contains("private-note-sentinel"))
            #expect(try LayoutTransactionJournal(root:root.path).read(i)?.outcome == "saved")
        }
    }
    @Test func receiptFailureRetainsUnknownAndCannotAdvanceConflictingOperation() throws {
        try fixture { root,journal in
            let i=try intent(journal);_=try journal.begin(i)
            let directory=root.appendingPathComponent("layout-operations/native")
            try FileManager.default.setAttributes([.posixPermissions:0o500],ofItemAtPath:directory.path)
            defer {try? FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:directory.path)}
            #expect(throws:(any Error).self) {try journal.settle(i,outcome:"saved")}
            #expect(try journal.read(i)?.outcome == "unknown")
            let next=try intent(journal)
            #expect(throws:(any Error).self) {try journal.begin(next)}
        }
    }
    @Test func emptyCorruptAndBadSchemaNeverInitializeOverOriginalFile() throws {
        for bytes in [Data(),Data("{}".utf8),Data("{\"version\":1,\"resource\":\"bad\",\"receipts\":{}}".utf8)] {
            try fixture {root,journal in
                let file=root.appendingPathComponent("layout-operations/native/receipts.json")
                try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
                try bytes.write(to:file)
                #expect(throws:(any Error).self) {try journal.identity(account:"private-account")}
                #expect(try Data(contentsOf:file) == bytes)
            }
        }
    }
    @Test func samePathRootReplacementDoesNotAdoptNewRoot() throws {
        try fixture {root,journal in
            let i=try intent(journal)
            let original=root.appendingPathExtension("old")
            try FileManager.default.moveItem(at:root,to:original)
            defer {try? FileManager.default.removeItem(at:root);try? FileManager.default.moveItem(at:original,to:root)}
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            #expect(throws:(any Error).self) {try journal.begin(i)}
            #expect(!FileManager.default.fileExists(atPath:root.appendingPathComponent("layout-operations").path))
        }
    }
    @Test func aValidReplacementBookCannotRebindTheExistingJournal() throws {
        try fixture { root,journal in
            let original=try journal.identity(account:"private-account")
            let file=root.appendingPathComponent("layout-operations/native/receipts.json")
            var book=try JSONSerialization.jsonObject(with:Data(contentsOf:file)) as! [String:Any]
            book["resource"]=UUID().uuidString.lowercased()
            let replacement=try JSONSerialization.data(withJSONObject:book)
            try replacement.write(to:file,options:.atomic)
            let fresh=try LayoutTransactionJournal(root:root.path)
            #expect(try fresh.identity(account:"private-account") != original)
            #expect(throws:(any Error).self) {try journal.identity(account:"private-account")}
            #expect(try Data(contentsOf:file) == replacement)
        }
    }
    @Test func sealKeepsUnknownRevokesAdmissionAndSurvivesRestart() throws {
        try fixture {root,journal in
            let i=try intent(journal),before=try journal.begin(i)
            let proof=try journal.seal(i,version:.init(epoch:"new-host",generation:"9"))
            #expect(proof.decision == "admission_revoked")
            #expect(try journal.read(i) == before)
            #expect(try journal.begin(i) == before)
            #expect(throws:(any Error).self) {try journal.settle(i,outcome:"saved")}
            let restarted=try LayoutTransactionJournal(root:root.path)
            #expect(try restarted.fence(i) == proof)
            #expect(try restarted.seal(i,version:.init(epoch:"third-host",generation:"10")) == proof)
            let next=try intent(restarted);_=try restarted.begin(next)
            #expect(try restarted.read(i) == before)
        }
    }
    @Test func sealUndeliveredAndFailedProofNeverReleasesConflictingWrite() throws {
        try fixture {root,journal in
            let i=try intent(journal);_=try journal.begin(i)
            let dir=root.appendingPathComponent("layout-operations/native")
            try FileManager.default.setAttributes([.posixPermissions:0o500],ofItemAtPath:dir.path)
            #expect(throws:(any Error).self) {try journal.seal(i,version:.init(epoch:"host",generation:"2"))}
            #expect(try journal.fence(i) == nil)
            let next=try intent(journal)
            #expect(throws:(any Error).self) {try journal.begin(next)}
            try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:dir.path)
            _=try journal.seal(i,version:.init(epoch:"host",generation:"3"))
            let missing=try intent(journal)
            _=try journal.seal(missing,version:.init(epoch:"host",generation:"4"))
            #expect(try journal.begin(missing).outcome == "unknown")
            #expect(try journal.fence(missing) != nil)
        }
    }
    @Test func visibleFenceCannotReleaseBeforeParentSyncRecovery() throws {
        try fixture {root,_ in
            var fail=false,syncs=0
            let journal=try LayoutTransactionJournal(root:root.path,beforeRootSync:{
                syncs+=1;if fail {throw CocoaError(.fileWriteUnknown)}
            })
            let i=try intent(journal);_=try journal.begin(i)
            fail=true
            #expect(throws:(any Error).self) {try journal.seal(i,version:.init(epoch:"host",generation:"2"))}
            let before=syncs
            #expect(throws:(any Error).self) {try journal.fence(i)}
            #expect(syncs==before+1)
            fail=false
            #expect(try journal.fence(i)?.decision=="admission_revoked")
            #expect(try journal.read(i)?.outcome=="unknown")
        }
    }
    @Test func stoppedListenerCannotReleaseAnOwnerOrItsPersistenceQueue() async throws {
        let root=URL(fileURLWithPath:"/tmp").appendingPathComponent("texo-lease-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        var owner:WorkspaceCommandServer.OwnerLease?=try .init(root:root.path)
        var persistence:WorkspacePersistence?=WorkspacePersistence(write:{_ in nil})
        persistence!.retainOwner(owner!)
        var server:WorkspaceCommandServer?=try .init(root:root.path,ownerLease:owner,handler:{$0})
        server!.stop();server=nil;owner=nil
        #expect(throws:(any Error).self) {try WorkspaceCommandServer.OwnerLease(root:root.path)}
        persistence=nil
        var replacement:WorkspaceCommandServer.OwnerLease?
        for _ in 0..<100 {
            replacement=try? WorkspaceCommandServer.OwnerLease(root:root.path)
            if replacement != nil {break}
            try await Task.sleep(for:.milliseconds(10))
        }
        #expect(replacement != nil)
    }

    @Test func ownershipValidatorAlsoGuardsOrderedPreferencesAndCoalescedWrites() async throws {
        let root=URL(fileURLWithPath:"/tmp").appendingPathComponent("texo-persist-guard-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        let file=root.appendingPathComponent("must-not-exist")
        let persistence=WorkspacePersistence(url:root.appendingPathComponent("workspaces.json"),validateRoot:{throw CocoaError(.fileReadNoPermission)})
        persistence.enqueueOperation({try Data().write(to:file)},completed:{_ in})
        persistence.submitLatest(key:"preferences",work:{try? Data().write(to:file)})
        #expect(await persistence.flush() == false)
        #expect(!FileManager.default.fileExists(atPath:file.path))
    }

}
