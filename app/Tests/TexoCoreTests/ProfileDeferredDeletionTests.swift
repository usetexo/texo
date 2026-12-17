import CryptoKit
import Foundation
import Testing
@testable import TexoCore

@Suite @MainActor struct ProfileDeferredDeletionTests {
    final class WriterGate:@unchecked Sendable {
        private let lock=NSLock();private var failed=false
        func fail(){lock.lock();failed=true;lock.unlock()}
        func check() throws {lock.lock();defer{lock.unlock()};if failed {throw CocoaError(.fileWriteUnknown)}}
    }
    @MainActor final class F {
        let root:URL;let key=FixedVaultKey();let gate=WriterGate()
        let profile=WebProfile(id:UUID(uuidString:ProfileReferenceTests.profile)!,name:"Private definition")
        let vault:WebCredentialVault;let admission:BrowserProfileJarAdmission
        let owner=BrowserProfileCleanupBinding(ownerEpoch:UUID().uuidString,ownerResource:"private-live-owner",mode:"headless")
        var service:BrowserAccountService!;var snapshots=0;var submissions=0;var queries=0;var retirements=0
        var failSnapshot=false;var failPreflight=false;var failRetirement=false;var loseOwnerAfterCommit=false
        var archived=false;var archivedSupported=false;var archiveAfterPreflight=false;var changeAccountAfterPreflight=false
        var changeSourceAfterPreflight=false
        let marker:URL
        var markerBytes:Data?
        init() throws {
            root=URL(fileURLWithPath:NSTemporaryDirectory()).appendingPathComponent("deferred-delete-"+UUID().uuidString)
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            marker=root.appendingPathComponent("browser-commands/native-transactions.initialized")
            let g=gate
            vault=WebCredentialVault(url:root.appendingPathComponent("web-credentials.json"),keySource:key,validatePersistence:{try g.check()})
            admission=try privateProfileAdmission(root:root.path)
            vault.putProfile(profile)
            vault.save(.init(user:"private-user",password:"private-secret"),for:.init(profile:profile.token,scheme:"https",host:"private.test",port:443,realm:"original"))
            service=try makeService()
        }
        func makeService(reopen:Bool=false) throws -> BrowserAccountService {
            let currentAdmission=try reopen ? privateProfileAdmission(root:root.path):admission
            let currentBinding=reopen ? BrowserProfileCleanupBinding(ownerEpoch:UUID().uuidString,ownerResource:"private-replacement-owner",mode:"headless"):owner
            return try BrowserAccountService(vault:vault,root:root.path,authenticate:{_ in false},cleanup:{_,_ in throw CocoaError(.featureUnsupported)},copy:{_ in},cleanupBinding:{currentBinding},profileAdmission:currentAdmission,prepareCleanup:{_ in true},acknowledgeCleanup:{_ in true},deferredProvider:{_,current in
                BrowserProfileDeferredParticipant(snapshot:{
                    self.snapshots+=1
                    #expect(current());#expect(currentAdmission.allowsJar(self.profile.token)==(self.snapshots==1),"only capability preflight precedes Native admission; plan snapshot is fenced")
                    if self.failPreflight || self.failSnapshot && self.snapshots>1 {throw CocoaError(.fileReadUnknown)}
                    var raw=ProfileReferenceTests.snapshotJSON()
                    if self.archived || self.archiveAfterPreflight && self.snapshots>1 {var rows=raw["sessions"] as! [[String:Any]];rows[0]["archived"]=true;raw["sessions"]=rows}
                    if self.archivedSupported {raw["profile_reference_clear_archived"]=true}
                    if self.changeSourceAfterPreflight && self.snapshots>1 {raw["resource"]="different-original-core"}
                    if self.changeAccountAfterPreflight && self.snapshots==1 {self.vault.putProfile(WebProfile(id:self.profile.id,name:"Changed during original preflight"))}
                    return [.init(route:"original",snapshot:try ProfileReferenceTests.decode(raw))]
                },transact:{_,intent,submit in
                    if submit {self.submissions+=1}else{self.queries+=1}
                    return try ProfileReferenceTests.receipt(["intent":intent.brokerJSON,"outcome":"saved","revision":intent.revision+1,"binding_generation":intent.bindingGeneration+1])
                },retire:{
                    self.retirements+=1
                    if self.failRetirement {self.gate.fail()}
                    if self.loseOwnerAfterCommit {
                        self.markerBytes=try Data(contentsOf:self.marker)
                        self.vault.onChange={ [weak self] in
                            guard let self,self.vault.readSnapshot.profileObservation(self.profile.token).state == .deleted else {return}
                            try? Data("different-owner".utf8).write(to:self.marker)
                        }
                    }
                })
            })
        }
        func clean(){vault.onChange=nil;try? FileManager.default.removeItem(at:root)}
        func json(_ value:Any) throws -> String {String(decoding:try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys,.withoutEscapingSlashes]),as:UTF8.self)}
        func mac(_ text:String) throws -> String {
            let key=SymmetricKey(data:try Data(contentsOf:root.appendingPathComponent("browser-commands/key")))
            return Data(HMAC<SHA256>.authenticationCode(for:Data(text.utf8),using:key)).base64EncodedString()
        }
        func frozen(operation op:String=BrowserOperationJournal.chromiumDefinitionOperation) throws -> [String:Any] {
            let target=["profile":profile.token]
            let command=try json(["operation":op,"target":target])
            let intent=try json(["requestID":UUID().uuidString,"authority":try JSONSerialization.jsonObject(with:JSONEncoder().encode(service.authority)),"base":try JSONSerialization.jsonObject(with:JSONEncoder().encode(service.base)),"operation":op,"targetDigest":try mac("target\n"+json(target)),"fingerprint":try mac("command\n"+command),"origin":"private-deferred-test","cleanupProfile":profile.token])
            return ["action":"execute","intentJSON":intent,"signature":try mac("intent\n"+intent),"commandJSON":command]
        }
        // Persist a historical protocol fixture through the original journal;
        // the current service must only query it, never execute or ACK it.
        func historicalDual(complete:Bool) throws -> [String:Any] {
            let command=try frozen(operation:BrowserOperationJournal.deferredOperation),journal=admission.journal
            let (intent,json,signature)=try journal.intent(command),scope=try journal.prepareReferenceScope(intent,owner:owner)
            var raw=ProfileReferenceTests.snapshotJSON();raw["sessions"]=[];raw["binding_generations"]=[String:Int]();raw["metadata_revisions"]=[String:Int]()
            let plan=try BrowserProfileReferencePlan(scope:scope,sources:[.init(route:"historical-local",snapshot:try ProfileReferenceTests.decode(raw))])
            try journal.beginProfileCleanup(intent,json:json,signature:signature,owner:owner,references:plan)
            try journal.beginNativeReferenceCleanup(scope,owner:owner);try journal.finish(intent.requestID,outcome:"saved")
            if complete {
                let query=try journal.deferredQuery(intent,json:json,signature:signature),proof=query["profileDefinitionDeletion"] as! [String:Any]
                let value=try JSONSerialization.jsonObject(with:Data((proof["certificateJSON"] as! String).utf8)) as! [String:Any]
                var ack:[String:Any]=["version":1]
                for field in ["requestID","generation","authority","profile","root","rootResource"] {ack[field]=value[field]}
                ack["engines"]=[("chromium","chromiumPartition"),("webkit","webKitIdentifier")].map {engine,store in ["engine":engine,"store":value[store]!,"sourceKey":value["sourceKey"]!,"cleared":true] as [String:Any]}
                let body=try self.json(ack)
                _=try journal.acknowledgeDeferredDefinition(intent,json:json,signature:signature,ackJSON:body,ackSignature:mac("profile-definition-deferred-ack-v1\n"+body),canCommit:true)
            }
            service=try makeService(reopen:true);return command
        }
        func call(_ command:[String:Any],service:BrowserAccountService?=nil) async throws -> [String:Any] {
            try JSONSerialization.jsonObject(with:await (service ?? self.service).handle(JSONSerialization.data(withJSONObject:command))) as! [String:Any]
        }
        func original(_ frozen:[String:Any],action:String)->[String:Any] {["action":action,"intentJSON":frozen["intentJSON"]!,"signature":frozen["signature"]!]}
        func certificate(_ frozen:[String:Any]) async throws -> [String:Any] {
            let query=try await call(original(frozen,action:"profile_definition_query"))
            let proof=try #require(query["profileDefinitionDeletion"] as? [String:Any]),body=try #require(proof["certificateJSON"] as? String)
            #expect(proof["certificateSignature"] as? String == (try mac("profile-definition-deferred-v1\n"+body)))
            return try JSONSerialization.jsonObject(with:Data(body.utf8)) as! [String:Any]
        }
    }
    @Test func actualVaultSuccessIsDistinctFromDesktopCompletionAndNeverOpensNativeJar() async throws {
        let f=try F();defer{f.clean()}
        let hello=try await f.call(["action":"hello"])
        #expect(hello["canDeleteDefinitionDeferred"] as? Bool == false)
        #expect(hello["canDeleteDefinitionChromium"] as? Bool == true)
        #expect((hello["profileCleanup"] as? [String:Any])?["canMainDeleteProfile"] as? Bool == false)
        let command=try f.frozen(),saved=try await f.call(command)
        #expect(saved["outcome"] as? String == "saved");#expect(f.submissions==1 && f.retirements==1)
        #expect(f.vault.syncedProfiles().isEmpty && f.vault.savedKeys().isEmpty)
        let before=try await f.certificate(command)
        #expect(before["definitionSaved"] as? Bool == true && before["complete"] as? Bool == false)
        var ack:[String:Any]=["version":2]
        for field in ["requestID","generation","authority","profile","root","rootResource"] {ack[field]=before[field]}
        ack["engines"]=[["engine":"chromium","store":before["chromiumPartition"]!,"sourceKey":before["sourceKey"]!,"cleared":true] as [String:Any]]
        let staleReader=try BrowserOperationJournal(root:f.root.path)
        let ackJSON=try f.json(ack)
        var input=f.original(command,action:"profile_definition_ack");input["ackJSON"]=ackJSON;input["ackSignature"]=try f.mac("profile-definition-chromium-ack-v1\n"+ackJSON)
        #expect(try await f.call(input)["outcome"] as? String == "read")
        #expect(throws:(any Error).self) {try staleReader.checkRoot()}
        let complete=try await f.certificate(command)
        #expect(complete["complete"] as? Bool == true && complete["nativeJarHeld"] as? Bool == true)
        let restored=try BrowserOperationJournal(root:f.root.path)
        #expect(!restored.allowsProfileJar(f.profile.token));#expect(!f.admission.allowsJar(f.profile.token))
        input["action"]="profile_cleanup_ack";input["ackSignature"]=try f.mac("profile-cleanup-ack-v1\n"+ackJSON)
        #expect(try await f.call(input)["outcome"] as? String == "rejected")
        _=try await f.call(command,service:f.makeService(reopen:true))
        #expect(f.submissions==1 && f.retirements==1,"a replacement owner queries the original result")
    }
    @Test func chromiumOnlyOperationRequiresItsOwnExactOneEngineAcknowledgementAndKeepsNativeDebt() async throws {
        let f=try F();defer{f.clean()}
        let hello=try await f.call(["action":"hello"])
        #expect((hello["features"] as? [String])?.contains("profile-definition-delete-chromium-v1")==true)
        #expect(hello["canDeleteDefinitionChromium"] as? Bool == true)
        let command=try f.frozen(operation:BrowserOperationJournal.chromiumDefinitionOperation)
        #expect(try await f.call(command)["outcome"] as? String == "saved")
        let before=try await f.certificate(command)
        #expect(before["operation"] as? String == BrowserOperationJournal.chromiumDefinitionOperation)
        #expect(before["complete"] as? Bool == false && before["nativeJarHeld"] as? Bool == true)
        var ack:[String:Any]=["version":2]
        for field in ["requestID","generation","authority","profile","root","rootResource"] {ack[field]=before[field]}
        let chromium:[String:Any]=["engine":"chromium","store":before["chromiumPartition"]!,"sourceKey":before["sourceKey"]!,"cleared":true]
        let webkit:[String:Any]=["engine":"webkit","store":before["webKitIdentifier"]!,"sourceKey":before["sourceKey"]!,"cleared":true]
        ack["engines"]=[chromium]
        for invalid in ["dual","webkit","old-version","wrong-scope","old-domain"] {
            var value=ack
            if invalid=="dual" {value["engines"]=[chromium,webkit]}
            if invalid=="webkit" {value["engines"]=[webkit]}
            if invalid=="old-version" {value["version"]=1}
            if invalid=="wrong-scope" {value["generation"]=UUID().uuidString}
            let body=try f.json(value),domain=invalid=="old-domain" ? "profile-definition-deferred-ack-v1\n":"profile-definition-chromium-ack-v1\n"
            var input=f.original(command,action:"profile_definition_ack");input["ackJSON"]=body;input["ackSignature"]=try f.mac(domain+body)
            #expect(try await f.call(input)["outcome"] as? String == "rejected")
            #expect(try await f.certificate(command)["complete"] as? Bool == false)
        }
        let body=try f.json(ack)
        var input=f.original(command,action:"profile_definition_ack");input["ackJSON"]=body;input["ackSignature"]=try f.mac("profile-definition-chromium-ack-v1\n"+body)
        #expect(try await f.call(input)["outcome"] as? String == "read")
        #expect(try await f.certificate(command)["complete"] as? Bool == true)
        #expect(!f.admission.allowsJar(f.profile.token))
        let restored=try f.makeService(reopen:true)
        #expect(try await f.call(f.original(command,action:"query"),service:restored)["outcome"] as? String == "saved")
        #expect(f.submissions==1 && f.retirements==1)
        input["action"]="profile_cleanup_ack";input["ackSignature"]=try f.mac("profile-cleanup-ack-v1\n"+body)
        #expect(try await f.call(input,service:restored)["outcome"] as? String == "rejected")
    }
    @Test func legacyDualOperationCannotBeCompletedByAChromiumOnlyAcknowledgement() async throws {
        let f=try F();defer{f.clean()};let command=try f.historicalDual(complete:false)
        let before=try await f.certificate(command)
        var ack:[String:Any]=["version":2]
        for field in ["requestID","generation","authority","profile","root","rootResource"] {ack[field]=before[field]}
        ack["engines"]=[["engine":"chromium","store":before["chromiumPartition"]!,"sourceKey":before["sourceKey"]!,"cleared":true] as [String:Any]]
        let body=try f.json(ack)
        for domain in ["profile-definition-chromium-ack-v1\n","profile-definition-deferred-ack-v1\n"] {
            var input=f.original(command,action:"profile_definition_ack");input["ackJSON"]=body;input["ackSignature"]=try f.mac(domain+body)
            #expect(try await f.call(input)["outcome"] as? String == "rejected")
        }
        #expect(try await f.certificate(command)["complete"] as? Bool == false)
        #expect(!f.admission.allowsJar(f.profile.token))
    }
    @Test func legacyDualIsQueryOnlyWithItsOriginalCompleteOrIncompleteCertificate() async throws {
        for complete in [false,true] {
            let f=try F();defer{f.clean()};let command=try f.historicalDual(complete:complete)
            let path=f.root.appendingPathComponent("browser-commands/native-transactions.json"),before=try Data(contentsOf:path)
            #expect(try await f.call(f.original(command,action:"query"))["outcome"] as? String == "saved")
            let certificate=try await f.certificate(command)
            #expect(certificate["operation"] as? String == BrowserOperationJournal.deferredOperation)
            #expect(certificate["complete"] as? Bool == complete && certificate["nativeJarHeld"] as? Bool == true)
            #expect(try await f.call(command)["outcome"] as? String == "rejected")
            var ack:[String:Any]=["version":1]
            for field in ["requestID","generation","authority","profile","root","rootResource"] {ack[field]=certificate[field]}
            ack["engines"]=[("chromium","chromiumPartition"),("webkit","webKitIdentifier")].map {engine,store in ["engine":engine,"store":certificate[store]!,"sourceKey":certificate["sourceKey"]!,"cleared":true] as [String:Any]}
            let body=try f.json(ack);var input=f.original(command,action:"profile_definition_ack")
            input["ackJSON"]=body;input["ackSignature"]=try f.mac("profile-definition-deferred-ack-v1\n"+body)
            #expect(try await f.call(input)["outcome"] as? String == "rejected")
            #expect(try Data(contentsOf:path)==before)
            #expect(f.snapshots==0 && f.submissions==0 && f.retirements==0)
            #expect(!f.admission.allowsJar(f.profile.token))
        }
    }
    @Test func freshLegacyDualCannotAdvertiseOrEnterCurrentProvider() async throws {
        let f=try F();defer{f.clean()};let command=try f.frozen(operation:BrowserOperationJournal.deferredOperation)
        let hello=try await f.call(["action":"hello"]),metadata=try await f.call(["action":"list"])
        #expect((hello["features"] as? [String])?.contains("profile-definition-delete-deferred-v1")==false)
        #expect(hello["canDeleteDefinitionDeferred"] as? Bool == false && metadata["canDeleteDefinitionDeferred"] as? Bool == false)
        let path=f.root.appendingPathComponent("browser-commands/native-transactions.json"),before=try Data(contentsOf:path)
        #expect(try await f.call(command)["outcome"] as? String == "rejected")
        #expect(try Data(contentsOf:path)==before)
        #expect(f.snapshots==0 && f.submissions==0 && f.retirements==0)
        #expect(f.admission.allowsJar(f.profile.token));#expect(!f.vault.syncedProfiles().isEmpty && !f.vault.savedKeys().isEmpty)
    }
    @Test func snapshotFailureRestoresUnknownFenceWithoutInventingChildPlanOrRepeating() async throws {
        let f=try F();defer{f.clean()};f.failSnapshot=true
        let command=try f.frozen()
        #expect(try await f.call(command)["outcome"] as? String == "unknown")
        #expect(f.submissions==0 && f.retirements==0 && f.snapshots==2)
        #expect(!f.admission.allowsJar(f.profile.token))
        _=try await f.call(command,service:f.makeService(reopen:true))
        #expect(f.snapshots==2 && f.submissions==0)
        #expect(try await f.certificate(command)["definitionSaved"] as? Bool == false)
    }
    @Test func knownOldCoreArchivedReferenceIsRejectedBeforePersistentHoldAndNotRetried() async throws {
        let f=try F();defer{f.clean()};f.archived=true
        let command=try f.frozen(),result=try await f.call(command)
        #expect(result["outcome"] as? String == "rejected" && result["matched"] as? Bool == true)
        #expect(f.snapshots==1 && f.submissions==0 && f.retirements==0)
        #expect(f.admission.allowsJar(f.profile.token));#expect(!f.vault.syncedProfiles().isEmpty)
        _=try await f.call(command,service:f.makeService(reopen:true));#expect(f.snapshots==1 && f.submissions==0)
    }
    @Test func newCoreArchivedCapabilityReachesOriginalTypedNilTransition() async throws {
        let f=try F();defer{f.clean()};f.archived=true;f.archivedSupported=true
        let command=try f.frozen();#expect(try await f.call(command)["outcome"] as? String == "saved")
        #expect(f.snapshots==2 && f.submissions==1 && f.retirements==1)
        #expect(!f.admission.allowsJar(f.profile.token));#expect(try await f.certificate(command)["complete"] as? Bool == false)
    }
    @Test func newArchivedReferenceAfterPreflightKeepsOriginalHoldUnknownOnOldCore() async throws {
        let f=try F();defer{f.clean()};f.archiveAfterPreflight=true
        let command=try f.frozen();#expect(try await f.call(command)["outcome"] as? String == "unknown")
        #expect(f.snapshots==2 && f.submissions==0 && f.retirements==0)
        #expect(!f.admission.allowsJar(f.profile.token));#expect(!f.vault.syncedProfiles().isEmpty)
        _=try await f.call(command,service:f.makeService(reopen:true));#expect(f.snapshots==2 && f.submissions==0)
    }
    @Test func contextChangeOrReadFailureDuringPreflightRejectsBeforeNativeAdmission() async throws {
        for mode in ["context","read"] {
            let f=try F();defer{f.clean()};f.changeAccountAfterPreflight=mode=="context";f.failPreflight=mode=="read"
            let command=try f.frozen();#expect(try await f.call(command)["outcome"] as? String == "rejected")
            #expect(f.snapshots==1 && f.submissions==0 && f.retirements==0 && f.admission.allowsJar(f.profile.token))
        }
    }
    @Test func sourceResourceChangeAfterPreflightCannotMigrateReferencesFromAnotherSource() async throws {
        let f=try F();defer{f.clean()};f.changeSourceAfterPreflight=true
        let command=try f.frozen();#expect(try await f.call(command)["outcome"] as? String == "unknown")
        #expect(f.snapshots==2 && f.submissions==0 && f.retirements==0)
        #expect(!f.admission.allowsJar(f.profile.token));#expect(!f.vault.syncedProfiles().isEmpty)
        _=try await f.call(command,service:f.makeService(reopen:true));#expect(f.snapshots==2 && f.submissions==0)
    }
    @Test func unavailableCapabilitySealsOriginalRejectionBeforeAnyAdmission() async throws {
        let f=try F();defer{f.clean()}
        f.service=try BrowserAccountService(vault:f.vault,root:f.root.path,authenticate:{_ in false},cleanup:{_,_ in},copy:{_ in},profileAdmission:f.admission)
        let command=try f.frozen(),denied=try await f.call(command)
        #expect(denied["outcome"] as? String == "rejected" && denied["matched"] as? Bool == true)
        #expect(f.admission.allowsJar(f.profile.token))
        #expect(try await f.call(command,service:f.makeService(reopen:true))["outcome"] as? String == "rejected")
        #expect(f.snapshots==0 && f.submissions==0 && f.retirements==0)
    }
    @Test func unavailableOriginalVaultWriteStaysUnknownAndNeverUsesMissingAsSuccess() async throws {
        let f=try F();defer{f.clean()};f.failRetirement=true
        let command=try f.frozen()
        #expect(try await f.call(command)["outcome"] as? String == "unknown")
        #expect(!f.vault.syncedProfiles().isEmpty && !f.vault.savedKeys().isEmpty)
        #expect(!f.admission.allowsJar(f.profile.token))
        _=try await f.call(command,service:f.makeService(reopen:true))
        #expect(f.submissions==1 && f.retirements==1)
    }
    @Test func committedVaultButLostOriginalOwnerBeforeReceiptRemainsUnknownAfterReopen() async throws {
        let f=try F();defer{f.clean()};f.loseOwnerAfterCommit=true
        let command=try f.frozen()
        #expect(try await f.call(command)["outcome"] as? String == "unknown")
        #expect(f.vault.syncedProfiles().isEmpty,"the real Vault deletion already committed")
        f.vault.onChange=nil
        try #require(f.markerBytes).write(to:f.marker)
        let restored=try BrowserOperationJournal(root:f.root.path)
        let intent=try JSONDecoder().decode(BrowserOperationIntent.self,from:Data((command["intentJSON"] as! String).utf8))
        #expect(restored.query(intent.requestID)["outcome"] as? String == "unknown")
        #expect(!restored.allowsProfileJar(f.profile.token))
        _=try await f.call(command,service:f.makeService(reopen:true))
        #expect(f.submissions==1 && f.retirements==1,"missing definition must not re-run or infer saved")
    }
}
