import CryptoKit
import Foundation
import Testing
@testable import TexoCore

@Suite @MainActor struct ProfileReferencePlanTests {
    @MainActor struct F {
        let root:String
        let admission:BrowserProfileJarAdmission
        var journal:BrowserOperationJournal {admission.journal}
        let intent:BrowserOperationIntent
        let json:String
        let signature:String
        let scope:BrowserProfileReferenceScope
        let plan:BrowserProfileReferencePlan
    }
    static func make(_ count:Int=1) throws -> F {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("ref-plan-"+UUID().uuidString).path
        try FileManager.default.createDirectory(atPath:root,withIntermediateDirectories:true)
        let admission=try privateProfileAdmission(root:root),journal=admission.journal
        let intent=BrowserOperationIntent(requestID:UUID().uuidString,authority:.init(account:"private-plan",resource:journal.resource),base:.init(epoch:UUID().uuidString,generation:"private|0:0:0"),operation:"profile_delete",targetDigest:Data(repeating:1,count:32).base64EncodedString(),fingerprint:Data(repeating:2,count:32).base64EncodedString(),origin:"private-reference-plan",cleanupProfile:ProfileReferenceTests.profile)
        let json=String(decoding:try JSONEncoder().encode(intent),as:UTF8.self),key=SymmetricKey(data:try Data(contentsOf:URL(fileURLWithPath:root+"/browser-commands/key")))
        let signature=Data(HMAC<SHA256>.authenticationCode(for:Data(("intent\n"+json).utf8),using:key)).base64EncodedString()
        let owner=BrowserProfileCleanupBinding(ownerEpoch:UUID().uuidString,ownerResource:"private-lease",mode:"headless")
        let scope=try journal.prepareReferenceScope(intent,owner:owner)
        var raw=ProfileReferenceTests.snapshotJSON()
        let row=(raw["sessions"] as! [[String:Any]])[0]
        raw["sessions"]=(0..<count).map {n -> [String:Any] in var value=row;value["id"]="web-\(n)";return value}
        raw["binding_generations"]=Dictionary(uniqueKeysWithValues:(0..<count).map{("web-\($0)",0)})
        raw["metadata_revisions"]=Dictionary(uniqueKeysWithValues:(0..<count).map{("web-\($0)",0)})
        let snapshot=try ProfileReferenceTests.decode(raw)
        let plan=try BrowserProfileReferencePlan(scope:scope,sources:[.init(route:"original-local",snapshot:snapshot)])
        try journal.beginProfileCleanup(intent,json:json,signature:signature,owner:owner,references:plan)
        return F(root:root,admission:admission,intent:intent,json:json,signature:signature,scope:scope,plan:plan)
    }
    static func receipt(_ target:BrowserProfileReferencePlan.Target,_ outcome:String) throws -> BrowserProfileReferenceReceipt {
        try ProfileReferenceTests.receipt(["intent":target.intent.brokerJSON,"outcome":outcome,"revision":outcome=="saved" ? target.intent.revision+1 : NSNull(),"binding_generation":outcome=="saved" ? target.intent.bindingGeneration+1 : NSNull()])
    }
    static func rewrite(_ f:F,_ transform:(inout [String:Any])->Void) throws {
        let url=URL(fileURLWithPath:f.root+"/browser-commands/native-transactions.json")
        var envelope=try JSONSerialization.jsonObject(with:Data(contentsOf:url)) as! [String:Any]
        var book=try JSONSerialization.jsonObject(with:Data(base64Encoded:envelope["body"] as! String)!) as! [String:Any]
        transform(&book)
        let body=try JSONSerialization.data(withJSONObject:book,options:[.sortedKeys]),key=SymmetricKey(data:try Data(contentsOf:URL(fileURLWithPath:f.root+"/browser-commands/key")))
        envelope["body"]=body.base64EncodedString();envelope["signature"]=Data(HMAC<SHA256>.authenticationCode(for:body,using:key)).base64EncodedString()
        try JSONSerialization.data(withJSONObject:envelope,options:[.sortedKeys]).write(to:url,options:.atomic)
    }
    @Test func planAndParentAreDurableBeforeFirstIOAndNativeStageIsSeparate() async throws {
        let f=try Self.make();defer{try? FileManager.default.removeItem(atPath:f.root)}
        var commands=0
        let executor=try BrowserProfileReferenceExecution(journal:f.journal,scope:f.scope,validate:{_,_ in try f.admission.check()},transact:{target,mode in
            guard case .submit=mode else {throw CocoaError(.fileReadUnknown)}
            let reader=try BrowserOperationJournal(root:f.root),stored=try reader.referenceProgress(f.scope)
            #expect(stored.plan==f.plan && stored.submitted[target.intent.requestID]==true)
            #expect(reader.query(f.intent.requestID)["outcome"] as? String == "unknown")
            #expect(!reader.allowsProfileJar(f.scope.profile));commands+=1
            return try Self.receipt(target,"saved")
        })
        #expect(throws:(any Error).self) {try executor.beginNativeCleanup()}
        #expect(try await executor.runOriginal().allSaved)
        #expect(commands==1)
        #expect(throws:(any Error).self) {try f.journal.finish(f.intent.requestID,outcome:"saved")}
        let restored=try BrowserOperationJournal(root:f.root)
        #expect(try restored.referenceProgress(f.scope).allSaved)
        #expect(throws:(any Error).self) {try restored.beginNativeReferenceCleanup(f.scope,owner:f.scope.owner)}
        try executor.beginNativeCleanup()
        #expect(try f.journal.referenceProgress(f.scope).nativeCleanupStarted)
        #expect(throws:(any Error).self) {try executor.beginNativeCleanup()}
        try f.journal.finish(f.intent.requestID,outcome:"saved")
        #expect(!f.journal.allowsProfileJar(f.scope.profile),"metadata stages never release the Native jar")
    }
    @Test func transportUncertaintyQueriesSameIDWithoutRepeatingBody() async throws {
        let f=try Self.make();defer{try? FileManager.default.removeItem(atPath:f.root)}
        var commands:[String]=[],queries:[String]=[]
        let executor=try BrowserProfileReferenceExecution(journal:f.journal,scope:f.scope,validate:{_,_ in try f.admission.check()},transact:{target,mode in
            switch mode {
            case .submit:commands.append(target.intent.requestID);throw CocoaError(.fileReadUnknown)
            case .query:queries.append(target.intent.requestID);return try Self.receipt(target,"saved")
            }
        })
        #expect(try await executor.runOriginal().allSaved)
        #expect(commands==queries && commands==f.plan.targets.map(\.intent.requestID))
        #expect(try await executor.runOriginal().allSaved)
        #expect(commands.count==1 && queries.count==1)
    }
    @Test func restoredPlanQueriesOnlyOriginallySubmittedChildren() async throws {
        let f=try Self.make(2);defer{try? FileManager.default.removeItem(atPath:f.root)}
        let first=f.plan.targets[0]
        try f.journal.markReferenceSubmitted(f.scope,requestID:first.intent.requestID)
        let recovered=try BrowserOperationJournal(root:f.root)
        var queries:[String]=[],commands=0
        let executor=try BrowserProfileReferenceExecution(journal:recovered,scope:f.scope,validate:{_,mode in if case .submit=mode {throw CocoaError(.fileLocking)}},transact:{target,mode in
            if case .submit=mode {commands+=1;throw CocoaError(.fileWriteUnknown)}
            queries.append(target.intent.requestID);return try Self.receipt(target,"saved")
        })
        let progress=try await executor.runOriginal()
        #expect(!progress.allSaved && progress.plan==f.plan)
        #expect(commands==0 && queries==[first.intent.requestID])
        #expect(progress.submitted[f.plan.targets[1].intent.requestID]==nil && progress.receipts[f.plan.targets[1].intent.requestID]==nil)
        #expect(throws:(any Error).self) {try recovered.prepareReferenceScope(f.intent,owner:f.scope.owner)}
        #expect(throws:(any Error).self) {try executor.beginNativeCleanup()}
    }
    @Test func ownerLossAfterAwaitDoesNotAcceptLateReceiptOrBorrowRecovery() async throws {
        let f=try Self.make();defer{try? FileManager.default.removeItem(atPath:f.root)}
        var live=true,commands=0,queries=0
        let executor=try BrowserProfileReferenceExecution(journal:f.journal,scope:f.scope,validate:{_,_ in guard live else {throw CocoaError(.fileLocking)};try f.admission.check()},transact:{target,mode in
            if case .submit=mode {commands+=1;live=false}else{queries+=1}
            return try Self.receipt(target,"saved")
        })
        await #expect(throws:(any Error).self) {try await executor.runOriginal()}
        #expect(commands==1 && queries==0)
        let progress=try f.journal.referenceProgress(f.scope)
        #expect(progress.submitted.count==1 && progress.receipts.isEmpty && !progress.nativeCleanupStarted)
        #expect(throws:(any Error).self) {try executor.beginNativeCleanup()}
    }
    @Test func concurrentQueryNeverSealsFutureChildAndCancellationStopsNewSubmissions() async throws {
        let f=try Self.make(2);defer{try? FileManager.default.removeItem(atPath:f.root)}
        var continuation:CheckedContinuation<BrowserProfileReferenceReceipt,any Error>?
        var commands:[String]=[],queries:[String]=[]
        let executor=try BrowserProfileReferenceExecution(journal:f.journal,scope:f.scope,validate:{_,_ in try f.admission.check()},transact:{target,mode in
            switch mode {
            case .submit:
                commands.append(target.intent.requestID)
                return try await withCheckedThrowingContinuation{continuation=$0}
            case .query:
                queries.append(target.intent.requestID);return try Self.receipt(target,"unknown")
            }
        })
        let running=Task{@MainActor in try await executor.runOriginal()}
        let end=Date().addingTimeInterval(5)
        while continuation==nil {guard Date()<end else {throw CocoaError(.fileReadUnknown)};try await Task.sleep(for:.milliseconds(5))}
        let concurrent=try await executor.queryOriginal()
        #expect(!concurrent.allSaved && queries==[f.plan.targets[0].intent.requestID])
        #expect(concurrent.submitted[f.plan.targets[1].intent.requestID]==nil)
        running.cancel()
        continuation!.resume(returning:try Self.receipt(f.plan.targets[0],"saved"));continuation=nil
        await #expect(throws:(any Error).self) {try await running.value}
        #expect(commands==[f.plan.targets[0].intent.requestID])
        let progress=try f.journal.referenceProgress(f.scope)
        #expect(progress.receipts[f.plan.targets[0].intent.requestID]?.outcome == .saved && progress.submitted.count==1)
        #expect(!progress.nativeCleanupStarted && !progress.allSaved)
    }
    @Test func migrationDoesNotInventOldPlansAndV4MissingPlanBookFailsClosed() throws {
        let f=try Self.make();defer{try? FileManager.default.removeItem(atPath:f.root)}
        try Self.rewrite(f){$0["version"]=3;$0.removeValue(forKey:"profileReferences")}
        let migrated=try BrowserOperationJournal(root:f.root)
        let query=try migrated.referenceQuery(f.intent,json:f.json,signature:f.signature)
        #expect((query["profileReferences"] as? [String:Any])?["state"] as? String == "unavailable")
        #expect(throws:(any Error).self) {try migrated.referenceProgress(f.scope)}
        #expect(!migrated.allowsProfileJar(f.scope.profile))
        try Self.rewrite(f){$0.removeValue(forKey:"profileReferences")}
        #expect(throws:(any Error).self) {try BrowserOperationJournal(root:f.root)}
    }
    @Test func actualEnvelopeBoundaryIsReadableAndOversizeNeverReplacesUnknownBook() throws {
        let f=try Self.make();defer{try? FileManager.default.removeItem(atPath:f.root)}
        let url=URL(fileURLWithPath:f.root+"/browser-commands/native-transactions.json")
        let envelope=try JSONSerialization.jsonObject(with:Data(contentsOf:url)) as! [String:Any]
        var book=try JSONSerialization.jsonObject(with:Data(base64Encoded:envelope["body"] as! String)!) as! [String:Any]
        let key=SymmetricKey(data:try Data(contentsOf:URL(fileURLWithPath:f.root+"/browser-commands/key")))
        book["boundaryPadding"]=""
        let base=try JSONSerialization.data(withJSONObject:book,options:[.sortedKeys]).count
        let padding=24*1024*1024-base-512
        book["boundaryPadding"]=String(repeating:"p",count:padding)
        let fittingBody=try JSONSerialization.data(withJSONObject:book,options:[.sortedKeys])
        let fitting=try BrowserOperationJournal.persistedEnvelope(body:fittingBody,key:key)
        let maximum=BrowserOperationJournal.maximumPersistedEnvelopeBytes
        #expect(fitting.count<=maximum && maximum-fitting.count<1024)
        try fitting.write(to:url,options:.atomic)
        let reopened=try BrowserOperationJournal(root:f.root)
        #expect(try reopened.referenceProgress(f.scope).plan==f.plan)
        #expect(reopened.query(f.intent.requestID)["outcome"] as? String == "unknown")
        book["boundaryPadding"]=String(repeating:"p",count:padding+1024)
        let tooLarge=try JSONSerialization.data(withJSONObject:book,options:[.sortedKeys])
        #expect(tooLarge.count<maximum,"the old body-only check would have accepted this body")
        #expect(throws:(any Error).self) {
            let bytes=try BrowserOperationJournal.persistedEnvelope(body:tooLarge,key:key)
            try bytes.write(to:url,options:.atomic)
        }
        #expect(try Data(contentsOf:url)==fitting,"rejected outer envelope must preserve the existing unknown book")
        let stillValid=try BrowserOperationJournal(root:f.root)
        #expect(try stillValid.referenceProgress(f.scope).plan==f.plan)
        #expect(stillValid.query(f.intent.requestID)["outcome"] as? String == "unknown")
    }
}
