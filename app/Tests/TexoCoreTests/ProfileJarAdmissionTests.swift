import CryptoKit
import Darwin
import Foundation
import Testing
@testable import TexoCore

private final class ProfileFixtureOutput: @unchecked Sendable {
    private let lock=NSLock();private var data=Data()
    func append(_ bytes:Data){lock.lock();data.append(bytes);lock.unlock()}
    func value()->Data {lock.lock();defer{lock.unlock()};return data}
}

@Suite("Durable profile jar admission", .serialized)
@MainActor struct ProfileJarAdmissionTests {
    // Readiness callbacks and the test driver share the main actor. Reference
    // state preserves live changes without capturing mutable local variables.
    private final class Readiness {
        var alive=true,prepare=false,ack=false
    }
    struct Prepared {
        let intent:BrowserOperationIntent;let json:String;let signature:String
    }
    func root() throws -> URL {
        let p=FileManager.default.temporaryDirectory.appendingPathComponent("profile-jar-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:p,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700]);return p
    }
    func sign(_ text:String,root:URL) throws -> String {
        let key=SymmetricKey(data:try Data(contentsOf:root.appendingPathComponent("browser-commands/key")))
        return Data(HMAC<SHA256>.authenticationCode(for:Data(text.utf8),using:key)).base64EncodedString()
    }
    func prepared(_ journal:BrowserOperationJournal,root:URL,profile:String=UUID().uuidString,account:String="original-account") throws -> Prepared {
        let intent=BrowserOperationIntent(requestID:UUID().uuidString,authority:.init(account:account,resource:journal.resource),base:.init(epoch:UUID().uuidString,generation:"0|1:2:3"),operation:"profile_delete",targetDigest:Data(repeating:1,count:32).base64EncodedString(),fingerprint:Data(repeating:2,count:32).base64EncodedString(),origin:"private-original",cleanupProfile:profile)
        let json=String(decoding:try JSONEncoder().encode(intent),as:UTF8.self)
        return .init(intent:intent,json:json,signature:try sign("intent\n"+json,root:root))
    }
    func fence(_ journal:BrowserOperationJournal,_ p:Prepared) throws -> BrowserProfileCleanupFence {
        let value=try journal.cleanupQuery(p.intent,json:p.json,signature:p.signature)
        let row=try #require(value["profileCleanup"] as? [String:Any]),body=try #require(row["fenceJSON"] as? String)
        return try JSONDecoder().decode(BrowserProfileCleanupFence.self,from:Data(body.utf8))
    }
    func ack(_ fence:BrowserProfileCleanupFence,root:URL,change:([String:Any])->[String:Any] = {$0}) throws -> (String,String) {
        let value:[String:Any]=["version":1,"requestID":fence.requestID,"generation":fence.generation,"authority":["account":fence.authority.account,"resource":fence.authority.resource],"profile":fence.profile,"root":fence.root,"rootResource":fence.rootResource,"engines":[["engine":"webkit","store":fence.webKitIdentifier,"sourceKey":fence.sourceKey,"cleared":true],["engine":"chromium","store":fence.chromiumPartition,"sourceKey":fence.sourceKey,"cleared":true]]]
        let body=try BrowserProfileCleanupFence.canonical(change(value));return (body,try sign("profile-cleanup-ack-v1\n"+body,root:root))
    }
    @Test("held and saved survive a new owner; only the exact durable ACK opens that original jar")
    func recoveryAndAcknowledgement() throws {
        let path=try root();defer{try? FileManager.default.removeItem(at:path)}
        let ownerA=try privateProfileAdmission(root:path.path),j=ownerA.journal,p=try prepared(j,root:path)
        try j.beginProfileCleanup(p.intent,json:p.json,signature:p.signature,owner:.init(ownerEpoch:UUID().uuidString,ownerResource:"original-native",mode:"gui"))
        let original=try fence(j,p)
        #expect(!ownerA.allowsJar(p.intent.cleanupProfile));#expect(ownerA.allowsJar(nil));#expect(ownerA.allowsJar(UUID().uuidString))
        let ownerB=try privateProfileAdmission(root:path.path)
        #expect(try fence(ownerB.journal,p)==original);#expect(!ownerB.allowsJar(p.intent.cleanupProfile!.lowercased()))
        let early=try ack(original,root:path)
        #expect(throws:(any Error).self) {try ownerB.journal.acknowledgeProfileCleanup(p.intent,json:p.json,signature:p.signature,ackJSON:early.0,ackSignature:early.1)}
        // The old accepted clear may still be running. B cannot turn a fresh
        // observation or current account into admission to that same raw jar.
        #expect(!ownerB.allowsJar(original.profile))
        try j.finish(p.intent.requestID,outcome:"saved")
        let savedOwner=try privateProfileAdmission(root:path.path),saved=try fence(savedOwner.journal,p)
        #expect(saved.generation==original.generation);#expect(saved.phase == .nativeSaved)
        let proof=try ack(saved,root:path)
        _=try savedOwner.journal.acknowledgeProfileCleanup(p.intent,json:p.json,signature:p.signature,ackJSON:proof.0,ackSignature:proof.1)
        let reopened=try privateProfileAdmission(root:path.path)
        #expect(reopened.allowsJar(saved.profile));#expect(try fence(reopened.journal,p).phase == .acknowledged)
        _=try reopened.journal.acknowledgeProfileCleanup(p.intent,json:p.json,signature:p.signature,ackJSON:proof.0,ackSignature:proof.1)
        let next=try prepared(reopened.journal,root:path,profile:saved.profile,account:"new-account")
        try reopened.journal.beginProfileCleanup(next.intent,json:next.json,signature:next.signature,owner:nil)
        _=try reopened.journal.acknowledgeProfileCleanup(p.intent,json:p.json,signature:p.signature,ackJSON:proof.0,ackSignature:proof.1)
        #expect(!reopened.allowsJar(saved.profile));#expect(try fence(reopened.journal,next).generation != saved.generation)
    }
    @Test("forged/partial/wrong-root/account/store/generation proofs leave the saved barrier intact")
    func adversarialProofs() throws {
        let path=try root();defer{try? FileManager.default.removeItem(at:path)}
        let owner=try privateProfileAdmission(root:path.path),j=owner.journal,p=try prepared(j,root:path)
        try j.beginProfileCleanup(p.intent,json:p.json,signature:p.signature,owner:nil);try j.finish(p.intent.requestID,outcome:"saved")
        let f=try fence(j,p)
        for key in ["requestID","generation","profile","root","rootResource"] {
            let proof=try ack(f,root:path){var v=$0;v[key]=UUID().uuidString;return v}
            #expect(throws:(any Error).self) {try j.acknowledgeProfileCleanup(p.intent,json:p.json,signature:p.signature,ackJSON:proof.0,ackSignature:proof.1)}
            #expect(!owner.allowsJar(f.profile))
        }
        for replacement in [["account":"other","resource":f.authority.resource],[],["webkit"],true] as [Any] {
            let proof=try ack(f,root:path){var v=$0;v[replacement is [String:String] ? "authority":"engines"]=replacement;return v}
            #expect(throws:(any Error).self) {try j.acknowledgeProfileCleanup(p.intent,json:p.json,signature:p.signature,ackJSON:proof.0,ackSignature:proof.1)}
        }
        for field in ["store","sourceKey","cleared","unexpected"] {
            let proof=try ack(f,root:path){var v=$0,engines=v["engines"] as! [[String:Any]];engines[0][field]=field=="cleared" ? false : "wrong";v["engines"]=engines;return v}
            #expect(throws:(any Error).self) {try j.acknowledgeProfileCleanup(p.intent,json:p.json,signature:p.signature,ackJSON:proof.0,ackSignature:proof.1)}
        }
        let proof=try ack(f,root:path)
        #expect(throws:(any Error).self) {try j.acknowledgeProfileCleanup(p.intent,json:p.json,signature:p.signature,ackJSON:proof.0,ackSignature:String(repeating:"A",count:44))}
        #expect(!owner.allowsJar(f.profile));#expect(j.query(p.intent.requestID)["outcome"] as? String == "saved")
    }
    @Test("v2 deletion receipts migrate into persistent legacy holds, never inferred acknowledgements")
    func legacyMigration() throws {
        for outcome in ["unknown","saved"] {
            let path=try root();defer{try? FileManager.default.removeItem(at:path)}
            let j=try BrowserOperationJournal(root:path.path),p=try prepared(j,root:path)
            let url=path.appendingPathComponent("browser-commands/native-transactions.json")
            let envelope=try JSONSerialization.jsonObject(with:Data(contentsOf:url)) as! [String:Any]
            var book=try JSONSerialization.jsonObject(with:Data(base64Encoded:envelope["body"] as! String)!) as! [String:Any]
            book["version"]=2;book.removeValue(forKey:"profileCleanup");book["records"]=[p.intent.requestID:["intentJSON":p.json,"signature":p.signature,"outcome":outcome]]
            let body=try JSONSerialization.data(withJSONObject:book,options:[.sortedKeys]),signature=try sign(String(decoding:body,as:UTF8.self),root:path)
            try JSONSerialization.data(withJSONObject:["body":body.base64EncodedString(),"signature":signature],options:[.sortedKeys]).write(to:url)
            let migrated=try privateProfileAdmission(root:path.path),f=try fence(migrated.journal,p)
            #expect(f.phase == .legacyUnconfirmed);#expect(!migrated.allowsJar(f.profile))
            #expect(migrated.journal.query(p.intent.requestID)["outcome"] as? String == outcome)
            let again=try privateProfileAdmission(root:path.path);#expect(try fence(again.journal,p)==f)
            let proof=try ack(f,root:path)
            #expect(throws:(any Error).self) {try again.journal.acknowledgeProfileCleanup(p.intent,json:p.json,signature:p.signature,ackJSON:proof.0,ackSignature:proof.1)}
        }
    }
    @Test("retired owner and replaced key remain fail-closed even after the old bytes return")
    func stickySourceRetirement() throws {
        let path=try root();defer{try? FileManager.default.removeItem(at:path)}
        let owner=try BrowserProfileJarAdmission(root:path.path);let readiness=Readiness()
        try owner.bindOwnerValidation {if !readiness.alive {throw CocoaError(.fileLocking)}}
        #expect(owner.allowsJar(nil));readiness.alive=false;#expect(!owner.allowsJar(nil));readiness.alive=true;#expect(!owner.allowsJar(nil))
        let next=try privateProfileAdmission(root:path.path),key=path.appendingPathComponent("browser-commands/key"),bytes=try Data(contentsOf:key)
        try Data(repeating:7,count:32).write(to:key);#expect(!next.allowsJar(nil));try bytes.write(to:key);#expect(!next.allowsJar(nil))
        let fresh=try privateProfileAdmission(root:path.path);#expect(fresh.allowsJar(nil))
        let link=path.appendingPathComponent("key-copy");try bytes.write(to:link);try FileManager.default.removeItem(at:key);try FileManager.default.createSymbolicLink(at:key,withDestinationURL:link)
        #expect(throws:(any Error).self) {try privateProfileAdmission(root:path.path)}
        #expect(!fresh.allowsJar(nil))
    }
    @Test("restoration and definition reads confer no jar permission before an explicit owner lease binds")
    func unboundOwnerCannotAdmit() throws {
        let path=try root();defer{try? FileManager.default.removeItem(at:path)}
        let admission=try BrowserProfileJarAdmission(root:path.path),profile=WebProfile(name:"definition may synchronize")
        #expect(!admission.allowsJar(nil));#expect(!admission.allowsJar(profile.token));#expect(!admission.hasOwnerBinding)
        let vault=WebCredentialVault(url:path.appendingPathComponent("vault.json"),keySource:FixedVaultKey())
        vault.putProfile(profile);#expect(vault.flushNow());#expect(vault.readSnapshot.profileObservation(profile.token).state == .active)
        let lease=try WorkspaceCommandLease(root:path.path,name:"business-host")
        try admission.bindOwnerValidation {try lease.check()}
        #expect(admission.hasOwnerBinding);#expect(admission.allowsJar(profile.token))
        let link=path.deletingLastPathComponent().appendingPathComponent("profile-jar-link-"+UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:link)}
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:path)
        #expect(throws:(any Error).self) {try BrowserProfileJarAdmission(root:link.path)}
    }
    @Test("Texo store identities retain the Main canonical inputs, including Unicode and escaped paths")
    func originalMainIdentityVectors() throws {
        struct Book:Decodable {
            struct Vector:Decodable {
                struct WebKit:Decodable {let identifier:String;let sourceKey:String}
                let root:String;let authority:BrowserAuthority;let profile:String;let authorityJSON:String;let webkit:WebKit;let chromium:String
            }
            let vectors:[Vector]
        }
        let file = TestSources.root.appendingPathComponent("app/Tests/Fixtures/profile-store-identity-vectors.json")
        let book=try JSONDecoder().decode(Book.self,from:Data(contentsOf:file));#expect(book.vectors.count==2)
        for vector in book.vectors {
            let i=BrowserOperationIntent(requestID:UUID().uuidString,authority:vector.authority,base:.init(epoch:UUID().uuidString,generation:"0|1:2:3"),operation:"profile_delete",targetDigest:"private-vector",fingerprint:"private-vector",origin:"actual-Main-vector",cleanupProfile:vector.profile)
            let f=try BrowserProfileCleanupFence(intent:i,root:vector.root,resource:vector.authority.resource,owner:nil)
            #expect(f.sourceKey==vector.webkit.sourceKey);#expect(f.webKitIdentifier==vector.webkit.identifier);#expect(f.chromiumPartition==vector.chromium)
        }
    }
    @Test("service preflight rejects before cleanup and original ACK cannot erase a synchronized resurrection")
    func serviceReadinessAndDefinitionABA() async throws {
        let path=try root();defer{try? FileManager.default.removeItem(at:path)}
        let vault=WebCredentialVault(url:path.appendingPathComponent("vault.json"),keySource:FixedVaultKey())
        let profile=WebProfile(name:"original");vault.putProfile(profile);#expect(vault.flushNow())
        let admission=try privateProfileAdmission(root:path.path)
        let readiness=Readiness()
        var cleanupCalls=0
        let service=try BrowserAccountService(vault:vault,root:path.path,authenticate:{_ in false},cleanup:{_,current in guard current() else {throw CocoaError(.fileReadUnknown)};cleanupCalls+=1},copy:{_ in},canDeleteProfile:true,
            cleanupBinding:{.init(ownerEpoch:"9BC5A76C-432C-4EC2-8DD6-536AF2737F17",ownerResource:"private-bound-model",mode:"headless")},profileAdmission:admission,prepareCleanup:{_ in readiness.prepare},acknowledgeCleanup:{_ in readiness.ack})
        func call(_ value:[String:Any]) async throws -> [String:Any] {try JSONSerialization.jsonObject(with:await service.handle(JSONSerialization.data(withJSONObject:value))) as! [String:Any]}
        func request() throws -> (Prepared,String) {
            let command=try BrowserProfileCleanupFence.canonical(["operation":"profile_delete","target":["profile":profile.token]])
            let i=BrowserOperationIntent(requestID:UUID().uuidString,authority:service.authority,base:service.base,operation:"profile_delete",targetDigest:Data(repeating:1,count:32).base64EncodedString(),fingerprint:try sign("command\n"+command,root:path),origin:"private-service-readiness",cleanupProfile:profile.token)
            let body=String(decoding:try JSONEncoder().encode(i),as:UTF8.self)
            return (.init(intent:i,json:body,signature:try sign("intent\n"+body,root:path)),command)
        }
        let denied=try request(),deniedCommand:[String:Any]=["action":"execute","intentJSON":denied.0.json,"signature":denied.0.signature,"commandJSON":denied.1]
        #expect(try await call(deniedCommand)["outcome"] as? String == "rejected");#expect(cleanupCalls==0);#expect(admission.allowsJar(profile.token))
        readiness.prepare=true
        #expect(try await call(deniedCommand)["outcome"] as? String == "rejected");#expect(cleanupCalls==0)
        let accepted=try request(),p=accepted.0
        #expect(try await call(["action":"execute","intentJSON":p.json,"signature":p.signature,"commandJSON":accepted.1])["outcome"] as? String == "saved")
        #expect(cleanupCalls==1);#expect(!admission.allowsJar(profile.token))
        let f=try fence(admission.journal,p),proof=try ack(f,root:path)
        let command:[String:Any]=["action":"profile_cleanup_ack","intentJSON":p.json,"signature":p.signature,"ackJSON":proof.0,"ackSignature":proof.1]
        #expect(try await call(command)["outcome"] as? String == "rejected");#expect(!admission.allowsJar(profile.token))
        let unbound=try BrowserAccountService(vault:vault,root:path.path,authenticate:{_ in false},cleanup:{_,_ in},copy:{_ in},acknowledgeCleanup:{_ in true})
        let premature=try JSONSerialization.jsonObject(with:await unbound.handle(JSONSerialization.data(withJSONObject:command))) as! [String:Any]
        #expect(premature["outcome"] as? String == "rejected");#expect(!admission.allowsJar(profile.token))
        vault.putProfile(WebProfile(id:profile.id,name:"synchronized new definition"));#expect(vault.flushNow())
        #expect(vault.readSnapshot.profileObservation(profile.token).state == .active);#expect(!admission.allowsJar(profile.token))
        readiness.ack=true
        #expect(try await call(command)["outcome"] as? String == "read")
        readiness.ack=false
        #expect(try await call(command)["outcome"] as? String == "read")
        #expect(admission.allowsJar(profile.token));#expect(vault.syncedProfiles().first(where:{$0.id==profile.id})?.name == "synchronized new definition")
        #expect(cleanupCalls==1)
    }
    @Test("an old account's unknown sensitive intent cannot be guessed away for a shared Native jar")
    func oldAccountUnknownWork() async throws {
        let path=try root();defer{try? FileManager.default.removeItem(at:path)}
        let vault=WebCredentialVault(url:path.appendingPathComponent("vault.json"),keySource:FixedVaultKey()),profile=WebProfile(name:"private-current")
        vault.putProfile(profile);#expect(vault.flushNow())
        let admission=try privateProfileAdmission(root:path.path),j=admission.journal
        let old=BrowserOperationIntent(requestID:UUID().uuidString,authority:.init(account:"old-account",resource:j.resource),base:.init(epoch:UUID().uuidString,generation:"0|1:2:3"),operation:"auth_save",targetDigest:Data(repeating:1,count:32).base64EncodedString(),fingerprint:Data(repeating:2,count:32).base64EncodedString(),origin:"private-old-sensitive",cleanupProfile:nil)
        let oldJSON=String(decoding:try JSONEncoder().encode(old),as:UTF8.self),oldSignature=try sign("intent\n"+oldJSON,root:path)
        try j.begin(old,json:oldJSON,signature:oldSignature)
        var calls=0
        let service=try BrowserAccountService(vault:vault,root:path.path,authenticate:{_ in false},cleanup:{_,_ in calls+=1},copy:{_ in},canDeleteProfile:true,profileAdmission:admission,accountScope:{"new-account"})
        let command=try BrowserProfileCleanupFence.canonical(["operation":"profile_delete","target":["profile":profile.token]])
        let current=BrowserOperationIntent(requestID:UUID().uuidString,authority:service.authority,base:service.base,operation:"profile_delete",targetDigest:Data(repeating:1,count:32).base64EncodedString(),fingerprint:try sign("command\n"+command,root:path),origin:"private-current-delete",cleanupProfile:profile.token)
        let body=String(decoding:try JSONEncoder().encode(current),as:UTF8.self)
        let response=try JSONSerialization.jsonObject(with:await service.handle(JSONSerialization.data(withJSONObject:["action":"execute","intentJSON":body,"signature":try sign("intent\n"+body,root:path),"commandJSON":command]))) as! [String:Any]
        #expect(response["outcome"] as? String == "rejected");#expect(calls==0)
        #expect(j.query(old.requestID)["outcome"] as? String == "unknown");#expect(admission.allowsJar(profile.token))
        #expect(vault.readSnapshot.profileObservation(profile.token).state == .active)
    }
    @Test("actual A process exit cannot open the saved-but-unACKed jar in either B process")
    func processRecovery() async throws {
        let fixture=try #require(ProcessInfo.processInfo.environment["TEXO_PROFILE_FENCE_FIXTURE"])
        let path=try root();defer{try? FileManager.default.removeItem(at:path)}
        let initial=try BrowserOperationJournal(root:path.path),p=try prepared(initial,root:path)
        let preparedPath=path.appendingPathComponent("original.json")
        try JSONSerialization.data(withJSONObject:["intentJSON":p.json,"signature":p.signature]).write(to:preparedPath)
        func bounded(_ predicate:()->Bool) async throws {
            let end=Date().addingTimeInterval(8)
            while !predicate() {guard Date()<end else {throw CocoaError(.fileReadUnknown)};try await Task.sleep(for:.milliseconds(10))}
        }
        let a=Process(),input=Pipe(),output=Pipe(),capture=ProfileFixtureOutput()
        let errors=URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["TEXO_PROFILE_FENCE_EVIDENCE"])).deletingLastPathComponent().appendingPathComponent("process-fence-stderr.log")
        _=FileManager.default.createFile(atPath:errors.path,contents:Data());let errorLog=try FileHandle(forWritingTo:errors)
        defer{try? errorLog.close()}
        a.executableURL=URL(fileURLWithPath:fixture);a.arguments=["saved-pending",path.path,preparedPath.path];a.standardInput=input;a.standardOutput=output;a.standardError=errorLog
        output.fileHandleForReading.readabilityHandler={handle in capture.append(handle.availableData)}
        defer{output.fileHandleForReading.readabilityHandler=nil;try? input.fileHandleForWriting.close();if a.isRunning {a.terminate()}}
        try a.run();try output.fileHandleForWriting.close();try input.fileHandleForReading.close()
        try await bounded {String(decoding:capture.value(),as:UTF8.self).contains("saved-pending") || !a.isRunning}
        guard a.isRunning else {throw CocoaError(.executableRuntimeMismatch)}
        #expect(a.isRunning)
        var childPIDs:[Int32]=[a.processIdentifier],boundOwners:[Bool]=[]
        func inspectInB() async throws -> BrowserProfileCleanupFence {
            let b=Process(),pipe=Pipe(),bytes=ProfileFixtureOutput();b.executableURL=URL(fileURLWithPath:fixture);b.arguments=["inspect",path.path,preparedPath.path];b.standardOutput=pipe;b.standardError=errorLog
            pipe.fileHandleForReading.readabilityHandler={handle in bytes.append(handle.availableData)}
            defer{pipe.fileHandleForReading.readabilityHandler=nil;if b.isRunning {b.terminate()}}
            try b.run();childPIDs.append(b.processIdentifier);try pipe.fileHandleForWriting.close();try await bounded {!b.isRunning}
            #expect(b.terminationStatus==0)
            // Drain while B runs. Waiting for exit before reading can deadlock
            // the child's signed JSON at the OS pipe buffer limit.
            try await bounded {(try? JSONSerialization.jsonObject(with:bytes.value())) != nil}
            let result=try JSONSerialization.jsonObject(with:bytes.value()) as! [String:Any]
            #expect(result["allowsJar"] as? Bool == false)
            boundOwners.append(try #require(result["ownerBound"] as? Bool))
            let row=try #require(result["profileCleanup"] as? [String:Any]),body=try #require(row["fenceJSON"] as? String)
            return try JSONDecoder().decode(BrowserProfileCleanupFence.self,from:Data(body.utf8))
        }
        let during=try await inspectInB();#expect(during.phase == .nativeSaved)
        try input.fileHandleForWriting.close();try await bounded {!a.isRunning};#expect(a.terminationStatus==0)
        let after=try await inspectInB();#expect(after==during)
        #expect(boundOwners==[false,true])
        #expect(!(try privateProfileAdmission(root:path.path)).allowsJar(p.intent.cleanupProfile))
        if let evidence=ProcessInfo.processInfo.environment["TEXO_PROFILE_FENCE_EVIDENCE"] {
            let value:[String:Any]=["scope":"actual private Core processes, no Model or engine clear", "pids":childPIDs,"allExited":true,"ownerAExit":a.terminationStatus,"B_ownerBound":boundOwners,"fenceGeneration":during.generation,"duringPhase":during.phase.rawValue,"afterPhase":after.phase.rawValue,"sameFence":during==after,"root":path.path,"engineClearInvoked":false]
            try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys]).write(to:URL(fileURLWithPath:evidence))
        }
    }
}
