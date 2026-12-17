import CryptoKit
import Darwin
import Foundation

public struct BrowserBase:Codable,Equatable,Sendable {public let epoch:String;public let generation:String}
struct BrowserOperationIntent:Codable,Equatable {
    let requestID:String
    let authority:BrowserAuthority
    let base:BrowserBase
    let operation:String
    let targetDigest:String
    let fingerprint:String
    let origin:String
    let cleanupProfile:String?
}

/// Metadata-only receipts. The separate receipt key never derives or decrypts a
/// Vault entry. Main signs the exact ephemeral command before transport; only its
/// HMAC and frozen source/base are durable. Queries need no retained password.
final class BrowserOperationJournal {
    struct Record:Codable,Equatable {let intentJSON:String;let signature:String;var outcome:String}
    private struct Book:Codable {
        var version=5;let resource:String;var records:[String:Record]=[:]
        // Optional only for decoding v2. Every v3 book persists this field.
        var profileCleanup:[String:BrowserProfileCleanupFence]?=[:]
        // Optional only for v2/v3 migration. v4 never drops original child IDs.
        var profileReferences:[String:BrowserProfileReferenceProgress]?=[:]
        // v5 records finite definition success separately from raw jar release.
        var profileDeferred:[String:BrowserProfileDeferredDeletion]?=[:]
    }
    private struct Envelope:Codable {let body:String;let signature:String}
    private let root:String
    private let device:UInt64
    private let inode:UInt64
    private let url:URL
    private let key:SymmetricKey
    private var book:Book
    private var unavailable=false
    private var freshDeferredPreparations=Set<String>()
    private var freshReferenceAdmissions:[String:UUID]=[:]
    private var freshNativeCleanupAdmissions:[String:UUID]=[:]
    private var liveReferenceRuns=Set<String>()
    let resource:String
    init(root requested:String) throws {
        try BrowserVaultOwnership.checkPaths(root:requested,children:[])
        let root=URL(fileURLWithPath:requested).resolvingSymlinksInPath().path
        self.root=root
        let attrs=try FileManager.default.attributesOfItem(atPath:root)
        device=(attrs[.systemNumber] as? NSNumber)?.uint64Value ?? 0
        inode=(attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        guard device != 0,inode != 0 else {throw CocoaError(.fileReadUnknown)}
        try BrowserVaultOwnership.checkPaths(root:root,children:["browser-commands","browser-commands/key","browser-commands/native-transactions.json","browser-commands/native-transactions.initialized"])
        let directory=URL(fileURLWithPath:root).appendingPathComponent("browser-commands")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let keyURL=directory.appendingPathComponent("key")
        url=directory.appendingPathComponent("native-transactions.json")
        let marker=directory.appendingPathComponent("native-transactions.initialized")
        if !FileManager.default.fileExists(atPath:keyURL.path) {
            guard !FileManager.default.fileExists(atPath:url.path),!FileManager.default.fileExists(atPath:marker.path),!FileManager.default.fileExists(atPath:directory.appendingPathComponent("receipts.json").path) else {throw CocoaError(.fileReadCorruptFile)}
            try Self.exclusive(SymmetricKey(size:.bits256).withUnsafeBytes{Data($0)},to:keyURL)
        }
        let bytes=try Self.readFile(keyURL,maximum:32);guard bytes.count==32 else {throw CocoaError(.fileReadCorruptFile)}
        key=SymmetricKey(data:bytes)
        if FileManager.default.fileExists(atPath:marker.path) {
            let expected=String(decoding:try Self.readFile(marker,maximum:64),as:UTF8.self)
            let envelope=try JSONDecoder().decode(Envelope.self,from:Self.readFile(url,maximum:32*1024*1024))
            guard let body=Data(base64Encoded:envelope.body),Self.valid(envelope.signature,body:body,key:key) else {throw CocoaError(.fileReadCorruptFile)}
            book=try JSONDecoder().decode(Book.self,from:body)
            guard [2,3,4,5].contains(book.version),book.resource==expected,UUID(uuidString:book.resource) != nil else {throw CocoaError(.fileReadCorruptFile)}
        } else {
            // Existing data without its initialization proof is never reset.
            guard !FileManager.default.fileExists(atPath:url.path) else {throw CocoaError(.fileReadCorruptFile)}
            book=Book(resource:UUID().uuidString)
            try Self.exclusive(Data(book.resource.utf8),to:marker)
        }
        resource=Self.mac(Data("root\n\(book.resource)\n\(URL(fileURLWithPath:root).resolvingSymlinksInPath().path)\n\(device)\n\(inode)".utf8),key:key)
        for (id,row) in book.records {
            let intent=try Self.intent(row.intentJSON,signature:row.signature,key:key)
            guard id==intent.requestID,["unknown","saved","rejected"].contains(row.outcome) else {throw CocoaError(.fileReadCorruptFile)}
        }
        let referenceMigration=book.version<4
        let migration=book.version<5
        if migration {
            guard book.profileDeferred == nil || book.profileDeferred?.isEmpty == true else {throw CocoaError(.fileReadCorruptFile)}
            book.profileDeferred=[:]
        }
        guard let deferred=book.profileDeferred else {throw CocoaError(.fileReadCorruptFile)}
        if book.version==2 {
            // Never infer that an old saved deletion finished Desktop cleanup.
            // Migration preserves its original intent/receipt and installs a
            // deliberately non-ACK-able legacy barrier before any view exists.
            var fences:[String:BrowserProfileCleanupFence]=[:]
            for (id,row) in book.records where row.outcome != "rejected" {
                let intent=try Self.intent(row.intentJSON,signature:row.signature,key:key)
                if intent.operation=="profile_delete" {fences[id]=try BrowserProfileCleanupFence(intent:intent,root:root,resource:resource,owner:nil,legacy:true)}
            }
            book.profileCleanup=fences
        }
        if referenceMigration {
            guard book.profileReferences == nil || book.profileReferences?.isEmpty == true else {throw CocoaError(.fileReadCorruptFile)}
            book.profileReferences=[:]
        }
        guard let fences=book.profileCleanup else {throw CocoaError(.fileReadCorruptFile)}
        for (id,fence) in fences {
            guard let row=book.records[id],row.outcome != "rejected" else {throw CocoaError(.fileReadCorruptFile)}
            let intent=try Self.intent(row.intentJSON,signature:row.signature,key:key)
            guard try fence.matches(intent,root:root,resource:resource),id==fence.requestID,
                  fence.phase != .held || row.outcome=="unknown" || (deferred[id]?.definitionSaved==true && row.outcome=="saved"),
                  fence.phase != .nativeSaved || row.outcome=="saved",
                  fence.phase != .acknowledged || (row.outcome=="saved" && fence.acknowledgementJSON != nil) else {throw CocoaError(.fileReadCorruptFile)}
            if fence.phase == .acknowledged {
                guard let json=fence.acknowledgementJSON,let proof=try? JSONDecoder().decode(BrowserProfileCleanupAcknowledgement.self,from:Data(json.utf8)),proof.matches(fence) else {throw CocoaError(.fileReadCorruptFile)}
            }
        }
        for (id,row) in book.records where row.outcome != "rejected" {
            let intent=try Self.intent(row.intentJSON,signature:row.signature,key:key)
            guard !Self.deletionOperations.contains(intent.operation) || fences[id] != nil else {throw CocoaError(.fileReadCorruptFile)}
        }
        guard let references=book.profileReferences else {throw CocoaError(.fileReadCorruptFile)}
        for (id,progress) in references {
            guard let row=book.records[id],let fence=fences[id],progress.valid,progress.plan.scope.matches(fence) else {throw CocoaError(.fileReadCorruptFile)}
            let intent=try Self.intent(row.intentJSON,signature:row.signature,key:key)
            guard progress.plan.scope.base==intent.base,row.outcome != "saved" || (progress.allSaved && progress.nativeCleanupStarted) else {throw CocoaError(.fileReadCorruptFile)}
        }
        for (id,progress) in deferred {
            guard progress.valid,let row=book.records[id],let fence=fences[id],
                  references[id].map({progress.scope==$0.plan.scope}) ?? true,progress.scope.matches(fence),fence.phase == .held,
                  progress.definitionSaved == (row.outcome=="saved"),
                  !progress.definitionSaved || (references[id]?.allSaved==true && references[id]?.nativeCleanupStarted==true) else {throw CocoaError(.fileReadCorruptFile)}
            let intent=try Self.intent(row.intentJSON,signature:row.signature,key:key)
            guard Self.deferredOperations.contains(intent.operation) else {throw CocoaError(.fileReadCorruptFile)}
            if let ack=progress.desktopAcknowledgementJSON {
                guard let proof=try? JSONDecoder().decode(BrowserProfileCleanupAcknowledgement.self,from:Data(ack.utf8)),proof.matches(fence,chromiumOnly:intent.operation==Self.chromiumDefinitionOperation) else {throw CocoaError(.fileReadCorruptFile)}
            }
        }
        for (id,row) in book.records where row.outcome != "rejected" {
            let intent=try Self.intent(row.intentJSON,signature:row.signature,key:key)
            guard !Self.deferredOperations.contains(intent.operation) || deferred[id] != nil else {throw CocoaError(.fileReadCorruptFile)}
        }
        if migration {book.version=5}
        if migration || !FileManager.default.fileExists(atPath:url.path) {try persist()}
    }
    func checkRoot() throws {
        guard !unavailable else {throw CocoaError(.fileReadUnknown)}
        let attrs=try FileManager.default.attributesOfItem(atPath:root)
        guard (attrs[.systemNumber] as? NSNumber)?.uint64Value==device,(attrs[.systemFileNumber] as? NSNumber)?.uint64Value==inode else {throw CocoaError(.fileReadUnknown)}
        try BrowserVaultOwnership.checkPaths(root:root,children:["browser-commands","browser-commands/key","browser-commands/native-transactions.json","web-vault.key","web-credentials.sqlite3"])
        guard try Self.readFile(URL(fileURLWithPath:root+"/browser-commands/key"),maximum:32) == key.withUnsafeBytes({Data($0)}),String(decoding:try Self.readFile(URL(fileURLWithPath:root+"/browser-commands/native-transactions.initialized"),maximum:64),as:UTF8.self)==book.resource else {throw CocoaError(.fileReadCorruptFile)}
        let envelope=try JSONDecoder().decode(Envelope.self,from:Self.readFile(url,maximum:32*1024*1024))
        guard let body=Data(base64Encoded:envelope.body),Self.valid(envelope.signature,body:body,key:key) else {throw CocoaError(.fileReadCorruptFile)}
        let disk=try JSONDecoder().decode(Book.self,from:body)
        guard disk.resource==book.resource,disk.version==book.version,disk.records==book.records,disk.profileCleanup==book.profileCleanup,disk.profileReferences==book.profileReferences,disk.profileDeferred==book.profileDeferred else {throw CocoaError(.fileReadCorruptFile)}
    }
    func account(_ scope:String,marker:String)->String {Self.mac(Data(("account\n"+resource+"\n"+scope+"\n"+marker).utf8),key:key)}
    func intent(_ value:[String:Any]) throws -> (BrowserOperationIntent,String,String) {
        guard let json=value["intentJSON"] as? String,let signature=value["signature"] as? String else {throw CocoaError(.fileReadCorruptFile)}
        return (try Self.intent(json,signature:signature,key:key),json,signature)
    }
    private static func intent(_ json:String,signature:String,key:SymmetricKey) throws -> BrowserOperationIntent {
        guard json.utf8.count<16384,valid(signature,body:Data(("intent\n"+json).utf8),key:key) else {throw CocoaError(.fileReadCorruptFile)}
        guard let raw=try JSONSerialization.jsonObject(with:Data(json.utf8)) as? [String:Any],Set(raw.keys)==Set(["requestID","authority","base","operation","targetDigest","fingerprint","origin"]+(raw["cleanupProfile"] == nil ? []:["cleanupProfile"])) else {throw CocoaError(.fileReadCorruptFile)}
        let i=try JSONDecoder().decode(BrowserOperationIntent.self,from:Data(json.utf8))
        guard UUID(uuidString:i.requestID) != nil,!i.authority.account.isEmpty,!i.authority.resource.isEmpty,UUID(uuidString:i.base.epoch) != nil,
              i.base.generation.count<128,i.fingerprint.count==44,i.targetDigest.count==44,i.origin.count<=1024 else {throw CocoaError(.fileReadCorruptFile)}
        return i
    }
    func verify(command:String,fingerprint:String)->Bool {command.utf8.count<=200000 && Self.valid(fingerprint,body:Data(("command\n"+command).utf8),key:key)}
    func existing(_ intent:BrowserOperationIntent,json:String,signature:String) throws -> [String:Any]? {
        guard let row=book.records[intent.requestID] else {return nil}
        guard row.intentJSON==json,row.signature==signature else {return ["outcome":"rejected","matched":false,"message":"原请求内容不一致。"]}
        return reply(row)
    }
    func hasUnknown(_ authority:BrowserAuthority)->Bool {
        book.records.values.contains {row in guard row.outcome=="unknown",let i=try? JSONDecoder().decode(BrowserOperationIntent.self,from:Data(row.intentJSON.utf8)) else {return false};return i.authority==authority}
    }
    func hasUnknownSensitiveProfileWork()->Bool {
        // Credential/metadata intents deliberately persist no plaintext target.
        // An old account's unknown work cannot be attributed to a different raw
        // Native UUID merely because the current account has changed.
        book.records.values.contains {row in
            guard row.outcome=="unknown",let intent=try? JSONDecoder().decode(BrowserOperationIntent.self,from:Data(row.intentJSON.utf8)) else {return false}
            return !Self.deletionOperations.contains(intent.operation)
        }
    }
    func begin(_ i:BrowserOperationIntent,json:String,signature:String,outcome:String="unknown") throws {
        guard !Self.deletionOperations.contains(i.operation) || outcome=="rejected" else {throw CocoaError(.fileWriteUnknown)}
        try insert(i,json:json,signature:signature,outcome:outcome,fence:nil)
    }
    func beginProfileCleanup(_ i:BrowserOperationIntent,json:String,signature:String,owner:BrowserProfileCleanupBinding?,references:BrowserProfileReferencePlan?=nil) throws {
        try checkRoot()
        let fence=try BrowserProfileCleanupFence(intent:i,root:root,resource:resource,owner:owner,generation:references?.scope.generation)
        guard !Self.deferredOperations.contains(i.operation) || (references != nil && owner?.valid==true) else {throw CocoaError(.fileReadCorruptFile)}
        if let references {guard references.valid,references.scope.matches(fence),references.scope.base==i.base else {throw CocoaError(.fileReadCorruptFile)}}
        guard !book.profileCleanup!.values.contains(where:{$0.profile==fence.profile && $0.phase != .acknowledged}) else {throw CocoaError(.fileLocking)}
        try insert(i,json:json,signature:signature,outcome:"unknown",fence:fence,references:references)
        if references != nil {freshReferenceAdmissions[i.requestID]=UUID();freshNativeCleanupAdmissions[i.requestID]=UUID()}
    }
    private func insert(_ i:BrowserOperationIntent,json:String,signature:String,outcome:String,fence:BrowserProfileCleanupFence?,references:BrowserProfileReferencePlan?=nil) throws {
        try checkRoot()
        guard book.records[i.requestID]==nil else {throw CocoaError(.fileWriteUnknown)}
        guard try Self.intent(json,signature:signature,key:key)==i,["unknown","saved","rejected"].contains(outcome) else {throw CocoaError(.fileReadCorruptFile)}
        book.records[i.requestID]=Record(intentJSON:json,signature:signature,outcome:outcome)
        book.profileCleanup?[i.requestID]=fence
        if let references {book.profileReferences?[i.requestID]=BrowserProfileReferenceProgress(plan:references)}
        if Self.deferredOperations.contains(i.operation),outcome != "rejected" {
            guard let fence else {book.records.removeValue(forKey:i.requestID);throw CocoaError(.fileReadCorruptFile)}
            book.profileDeferred?[i.requestID]=BrowserProfileDeferredDeletion(scope:try BrowserProfileReferenceScope(fence:fence,intent:i))
        }
        do {try persist()}catch{book.records.removeValue(forKey:i.requestID);book.profileCleanup?.removeValue(forKey:i.requestID);book.profileReferences?.removeValue(forKey:i.requestID);book.profileDeferred?.removeValue(forKey:i.requestID);throw error}
    }
    func finish(_ id:String,outcome:String) throws {
        try checkRoot()
        guard let original=book.records[id],["saved","rejected"].contains(outcome) else {throw CocoaError(.fileWriteUnknown)}
        let oldFence=book.profileCleanup?[id]
        let oldDeferred=book.profileDeferred?[id]
        if oldDeferred != nil {guard book.profileReferences?[id] != nil else {throw CocoaError(.fileWriteUnknown)}}
        if let progress=book.profileReferences?[id] {guard outcome=="saved",progress.allSaved,progress.nativeCleanupStarted else {throw CocoaError(.fileWriteUnknown)}}
        if var progress=oldDeferred {
            guard outcome=="saved",oldFence?.phase == .held else {throw CocoaError(.fileWriteUnknown)}
            progress.definitionSaved=true;book.profileDeferred?[id]=progress
        } else if var fence=oldFence {
            guard outcome=="saved",fence.phase == .held || fence.phase == .nativeSaved else {throw CocoaError(.fileWriteUnknown)}
            fence.phase = .nativeSaved;book.profileCleanup?[id]=fence
        }
        book.records[id]?.outcome=outcome
        do {try persist()}catch{book.records[id]=original;book.profileCleanup?[id]=oldFence;book.profileDeferred?[id]=oldDeferred;throw error}
    }
    func allowsProfileJar(_ token:String?) -> Bool {
        guard (try? checkRoot()) != nil else {return false}
        guard let token,!token.isEmpty else {return true}
        guard let id=UUID(uuidString:token),id != UUID(uuid:(0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)) else {return false}
        return !book.profileCleanup!.values.contains {$0.profile==id.uuidString.lowercased() && $0.phase != .acknowledged}
    }
    func prepareReferenceScope(_ i:BrowserOperationIntent,owner:BrowserProfileCleanupBinding) throws -> BrowserProfileReferenceScope {
        try checkRoot()
        guard book.records[i.requestID]==nil else {throw CocoaError(.fileLocking)}
        let fence=try BrowserProfileCleanupFence(intent:i,root:root,resource:resource,owner:owner)
        guard !book.profileCleanup!.values.contains(where:{$0.profile==fence.profile && $0.phase != .acknowledged}) else {throw CocoaError(.fileLocking)}
        return try BrowserProfileReferenceScope(fence:fence,intent:i)
    }
    func beginDeferredPreparation(_ i:BrowserOperationIntent,json:String,signature:String,scope:BrowserProfileReferenceScope) throws {
        guard Self.deferredOperations.contains(i.operation) else {throw CocoaError(.fileReadCorruptFile)}
        let fence=try BrowserProfileCleanupFence(intent:i,root:root,resource:resource,owner:scope.owner,generation:scope.generation)
        guard scope.matches(fence),scope.base==i.base,!book.profileCleanup!.values.contains(where:{$0.profile==fence.profile && $0.phase != .acknowledged}) else {throw CocoaError(.fileLocking)}
        try insert(i,json:json,signature:signature,outcome:"unknown",fence:fence)
        freshDeferredPreparations.insert(i.requestID)
    }
    func installDeferredReferences(_ plan:BrowserProfileReferencePlan) throws {
        try checkRoot()
        let scope=plan.scope
        guard plan.valid,freshDeferredPreparations.contains(scope.requestID),book.profileDeferred?[scope.requestID]?.scope==scope,
              book.profileReferences?[scope.requestID]==nil,book.records[scope.requestID]?.outcome=="unknown" else {throw CocoaError(.fileLocking)}
        book.profileReferences?[scope.requestID]=BrowserProfileReferenceProgress(plan:plan)
        do {try persist()}catch{book.profileReferences?.removeValue(forKey:scope.requestID);throw error}
        freshDeferredPreparations.remove(scope.requestID)
        freshReferenceAdmissions[scope.requestID]=UUID();freshNativeCleanupAdmissions[scope.requestID]=UUID()
    }
    func referenceProgress(_ scope:BrowserProfileReferenceScope) throws -> BrowserProfileReferenceProgress {
        try checkRoot()
        guard let progress=book.profileReferences?[scope.requestID],progress.plan.scope==scope,progress.valid,
              let row=book.records[scope.requestID],let fence=book.profileCleanup?[scope.requestID],scope.matches(fence) else {throw CocoaError(.fileReadCorruptFile)}
        let intent=try Self.intent(row.intentJSON,signature:row.signature,key:key)
        guard scope.base==intent.base,["unknown","saved"].contains(row.outcome) else {throw CocoaError(.fileReadCorruptFile)}
        return progress
    }
    func claimReferenceAdmission(_ scope:BrowserProfileReferenceScope) throws -> Bool {
        let progress=try referenceProgress(scope)
        guard !progress.nativeCleanupStarted,book.records[scope.requestID]?.outcome=="unknown" else {return false}
        guard freshReferenceAdmissions.removeValue(forKey:scope.requestID) != nil else {return false}
        liveReferenceRuns.insert(scope.requestID);return true
    }
    func endReferenceRun(_ scope:BrowserProfileReferenceScope) {liveReferenceRuns.remove(scope.requestID)}
    func markReferenceSubmitted(_ scope:BrowserProfileReferenceScope,requestID:String) throws {
        let old=try referenceProgress(scope)
        guard !old.nativeCleanupStarted,book.records[scope.requestID]?.outcome=="unknown",
              old.plan.targets.contains(where:{$0.intent.requestID==requestID}),old.submitted[requestID]==nil,old.receipts[requestID]==nil else {throw CocoaError(.fileLocking)}
        var next=old;next.submitted[requestID]=true;book.profileReferences?[scope.requestID]=next
        do {try persist()}catch{book.profileReferences?[scope.requestID]=old;throw error}
    }
    func recordReferenceReceipt(_ scope:BrowserProfileReferenceScope,receipt:BrowserProfileReferenceReceipt) throws {
        let old=try referenceProgress(scope)
        guard let target=old.plan.targets.first(where:{$0.intent.requestID==receipt.intent.requestID}),target.intent==receipt.intent else {throw CocoaError(.fileReadCorruptFile)}
        if let existing=old.receipts[receipt.intent.requestID] {
            if existing==receipt {return}
            guard existing.outcome == .unknown else {throw CocoaError(.fileReadCorruptFile)}
        }
        guard !old.nativeCleanupStarted,book.records[scope.requestID]?.outcome=="unknown",
              receipt.outcome == .rejected || old.submitted[receipt.intent.requestID]==true else {throw CocoaError(.fileLocking)}
        var next=old;next.receipts[receipt.intent.requestID]=receipt
        guard next.valid else {throw CocoaError(.fileReadCorruptFile)}
        book.profileReferences?[scope.requestID]=next
        do {try persist()}catch{book.profileReferences?[scope.requestID]=old;throw error}
    }
    func beginNativeReferenceCleanup(_ scope:BrowserProfileReferenceScope,owner:BrowserProfileCleanupBinding) throws {
        let old=try referenceProgress(scope)
        guard owner==scope.owner,old.allSaved,!old.nativeCleanupStarted,!liveReferenceRuns.contains(scope.requestID),book.records[scope.requestID]?.outcome=="unknown",
              freshNativeCleanupAdmissions[scope.requestID] != nil else {throw CocoaError(.fileLocking)}
        var next=old;next.nativeCleanupStarted=true;book.profileReferences?[scope.requestID]=next
        do {try persist()}catch{book.profileReferences?[scope.requestID]=old;throw error}
        freshNativeCleanupAdmissions.removeValue(forKey:scope.requestID)
    }
    func referenceQuery(_ i:BrowserOperationIntent,json:String,signature:String) throws -> [String:Any] {
        try checkRoot()
        guard let row=book.records[i.requestID],row.intentJSON==json,row.signature==signature else {throw CocoaError(.fileReadCorruptFile)}
        guard let stored=book.profileReferences?[i.requestID] else {return ["outcome":"read","profileReferences":["version":1,"state":"unavailable"]]}
        let progress=try referenceProgress(stored.plan.scope)
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
        let body=String(decoding:try encoder.encode(progress),as:UTF8.self)
        return ["outcome":"read","profileReferences":["version":1,"progressJSON":body,"progressSignature":Self.mac(Data(("profile-cleanup-refs-v1\n"+body).utf8),key:key)]]
    }
    func cleanupQuery(_ i:BrowserOperationIntent,json:String,signature:String) throws -> [String:Any] {
        try checkRoot()
        guard let row=book.records[i.requestID],row.intentJSON==json,row.signature==signature,
              let fence=book.profileCleanup?[i.requestID],try fence.matches(i,root:root,resource:resource) else {throw CocoaError(.fileReadCorruptFile)}
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
        let body=String(decoding:try encoder.encode(fence),as:UTF8.self)
        return ["outcome":"read","profileCleanup":["version":1,"state":fence.phase.rawValue,"fenceJSON":body,"fenceSignature":Self.mac(Data(("profile-cleanup-fence-v1\n"+body).utf8),key:key)]]
    }
    func acknowledgeProfileCleanup(_ i:BrowserOperationIntent,json:String,signature:String,ackJSON:String,ackSignature:String,canCommit:Bool=true) throws -> [String:Any] {
        try checkRoot()
        guard !Self.deferredOperations.contains(i.operation),let row=book.records[i.requestID],row.intentJSON==json,row.signature==signature,row.outcome=="saved",
              var fence=book.profileCleanup?[i.requestID],fence.phase == .nativeSaved || fence.phase == .acknowledged,
              ackJSON.utf8.count<32768,Self.valid(ackSignature,body:Data(("profile-cleanup-ack-v1\n"+ackJSON).utf8),key:key),
              let raw=try JSONSerialization.jsonObject(with:Data(ackJSON.utf8)) as? [String:Any],Set(raw.keys)==["version","requestID","generation","authority","profile","root","rootResource","engines"],
              let engines=raw["engines"] as? [[String:Any]],engines.allSatisfy({Set($0.keys)==["engine","store","sourceKey","cleared"]}),
              let authority=raw["authority"] as? [String:Any],Set(authority.keys)==["account","resource"] else {throw CocoaError(.fileReadCorruptFile)}
        let ack=try JSONDecoder().decode(BrowserProfileCleanupAcknowledgement.self,from:Data(ackJSON.utf8))
        guard try fence.matches(i,root:root,resource:resource),ack.matches(fence) else {throw CocoaError(.fileReadCorruptFile)}
        if fence.phase == .acknowledged {
            guard fence.acknowledgementJSON==ackJSON else {throw CocoaError(.fileReadCorruptFile)}
            return try cleanupQuery(i,json:json,signature:signature)
        }
        guard canCommit else {throw CocoaError(.fileLocking)}
        let old=fence;fence.phase = .acknowledged;fence.acknowledgementJSON=ackJSON
        book.profileCleanup?[i.requestID]=fence
        do {try persist()}catch{book.profileCleanup?[i.requestID]=old;throw error}
        return try cleanupQuery(i,json:json,signature:signature)
    }
    static let deferredOperation="profile_definition_delete_deferred"
    static let chromiumDefinitionOperation="profile_definition_delete_chromium"
    static let deferredOperations:Set<String>=[deferredOperation,chromiumDefinitionOperation]
    private static let deletionOperations:Set<String>=deferredOperations.union(["profile_delete"])
    func deferredQuery(_ i:BrowserOperationIntent,json:String,signature:String) throws -> [String:Any] {
        try checkRoot()
        guard Self.deferredOperations.contains(i.operation),let row=book.records[i.requestID],row.intentJSON==json,row.signature==signature,
              let progress=book.profileDeferred?[i.requestID],progress.valid,let fence=book.profileCleanup?[i.requestID],
              book.profileReferences?[i.requestID].map({progress.scope==$0.plan.scope}) ?? true,progress.scope.matches(fence),fence.phase == .held else {throw CocoaError(.fileReadCorruptFile)}
        let fields:[String:Any] = ["version":1,"operation":i.operation,"requestID":i.requestID,"generation":fence.generation,
            "authority":["account":fence.authority.account,"resource":fence.authority.resource],"profile":fence.profile,"root":fence.root,"rootResource":fence.rootResource,
            "sourceKey":fence.sourceKey,"chromiumPartition":fence.chromiumPartition,"webKitIdentifier":fence.webKitIdentifier,
            "definitionSaved":progress.definitionSaved,"referencesSaved":book.profileReferences?[i.requestID]?.allSaved==true,"desktopAcknowledged":progress.desktopAcknowledgementJSON != nil,
            "complete":progress.definitionSaved && progress.desktopAcknowledgementJSON != nil,"nativeJarHeld":true,"nativeCleanup":"deferred"]
        let body=try BrowserProfileCleanupFence.canonical(fields)
        return ["outcome":"read","profileDefinitionDeletion":["version":1,"certificateJSON":body,"certificateSignature":Self.mac(Data(("profile-definition-deferred-v1\n"+body).utf8),key:key)]]
    }
    func acknowledgeDeferredDefinition(_ i:BrowserOperationIntent,json:String,signature:String,ackJSON:String,ackSignature:String,canCommit:Bool) throws -> [String:Any] {
        _=try deferredQuery(i,json:json,signature:signature)
        let chromiumOnly=i.operation==Self.chromiumDefinitionOperation
        let domain=chromiumOnly ? "profile-definition-chromium-ack-v1\n":"profile-definition-deferred-ack-v1\n"
        guard var progress=book.profileDeferred?[i.requestID],progress.definitionSaved,book.records[i.requestID]?.outcome=="saved",
              let fence=book.profileCleanup?[i.requestID],ackJSON.utf8.count<32768,
              Self.valid(ackSignature,body:Data((domain+ackJSON).utf8),key:key),
              let raw=try JSONSerialization.jsonObject(with:Data(ackJSON.utf8)) as? [String:Any],Set(raw.keys)==["version","requestID","generation","authority","profile","root","rootResource","engines"],
              let engines=raw["engines"] as? [[String:Any]],engines.allSatisfy({Set($0.keys)==["engine","store","sourceKey","cleared"]}),
              let authority=raw["authority"] as? [String:Any],Set(authority.keys)==["account","resource"] else {throw CocoaError(.fileReadCorruptFile)}
        let ack=try JSONDecoder().decode(BrowserProfileCleanupAcknowledgement.self,from:Data(ackJSON.utf8))
        guard ack.matches(fence,chromiumOnly:chromiumOnly) else {throw CocoaError(.fileReadCorruptFile)}
        if let previous=progress.desktopAcknowledgementJSON {guard previous==ackJSON else {throw CocoaError(.fileReadCorruptFile)};return try deferredQuery(i,json:json,signature:signature)}
        guard canCommit else {throw CocoaError(.fileLocking)}
        let old=progress;progress.desktopAcknowledgementJSON=ackJSON;book.profileDeferred?[i.requestID]=progress
        do {try persist()}catch{book.profileDeferred?[i.requestID]=old;throw error}
        return try deferredQuery(i,json:json,signature:signature)
    }
    func query(_ id:String)->[String:Any] {book.records[id].map(reply) ?? ["outcome":"unknown","matched":false]}
    func unmatched(_ intent:BrowserOperationIntent,json:String,signature:String)->[String:Any] {reply(Record(intentJSON:json,signature:signature,outcome:"unknown"))}
    private func reply(_ row:Record)->[String:Any] {
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        let receiptJSON=String(data:try! encoder.encode(row),encoding:.utf8)!
        return ["outcome":row.outcome,"matched":true,"intentJSON":row.intentJSON,"signature":row.signature,"receiptJSON":receiptJSON,"receiptSignature":Self.mac(Data(("receipt\n"+receiptJSON).utf8),key:key)]
    }
    private func persist() throws {
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        let data=try encoder.encode(book)
        do {try Self.atomic(Self.persistedEnvelope(body:data,key:key),to:url)}catch{unavailable=true;throw error}
    }
    static let maximumPersistedEnvelopeBytes=32*1024*1024
    static func persistedEnvelope(body:Data,key:SymmetricKey) throws -> Data {
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        let envelope=Envelope(body:body.base64EncodedString(),signature:Self.mac(body,key:key))
        let bytes=try encoder.encode(envelope)
        // readFile bounds the actual outer file. Base64 and JSON overhead must
        // fit that same limit before any atomic replacement is attempted.
        guard bytes.count<=maximumPersistedEnvelopeBytes else {throw CocoaError(.fileWriteOutOfSpace)}
        return bytes
    }
    /// Open the exact file once: reject symlinks, nonregular/unbounded data and
    /// hard links. Reading via Data(contentsOf:) after a path check has a TOCTOU.
    private static func readFile(_ url:URL,maximum:Int) throws -> Data {
        let fd=open(url.path,O_RDONLY|O_NOFOLLOW|O_CLOEXEC);guard fd>=0 else {throw CocoaError(.fileReadCorruptFile)}
        defer{close(fd)};var before=stat()
        guard fstat(fd,&before)==0,(before.st_mode & S_IFMT)==S_IFREG,before.st_uid==geteuid(),before.st_nlink==1,
              before.st_size>=0,before.st_size<=maximum else {throw CocoaError(.fileReadCorruptFile)}
        var result=Data(),buffer=[UInt8](repeating:0,count:min(maximum+1,65536))
        while true {
            let n=Darwin.read(fd,&buffer,buffer.count)
            if n<0 && errno==EINTR {continue}
            guard n>=0 else {throw CocoaError(.fileReadCorruptFile)}
            if n==0 {break};result.append(contentsOf:buffer.prefix(n))
            guard result.count<=maximum else {throw CocoaError(.fileReadCorruptFile)}
        }
        var after=stat()
        guard fstat(fd,&after)==0,before.st_dev==after.st_dev,before.st_ino==after.st_ino,before.st_size==after.st_size,result.count==after.st_size else {throw CocoaError(.fileReadCorruptFile)}
        return result
    }
    private static func mac(_ body:Data,key:SymmetricKey)->String {Data(HMAC<SHA256>.authenticationCode(for:body,using:key)).base64EncodedString()}
    private static func valid(_ signature:String,body:Data,key:SymmetricKey)->Bool {guard let data=Data(base64Encoded:signature) else {return false};return HMAC<SHA256>.isValidAuthenticationCode(data,authenticating:body,using:key)}
    private static func exclusive(_ data:Data,to url:URL) throws {
        let fd=open(url.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0o600);guard fd>=0 else {throw CocoaError(.fileWriteUnknown)}
        defer{close(fd)};try write(data,fd:fd);try syncDirectory(url.deletingLastPathComponent())
    }
    private static func atomic(_ data:Data,to url:URL) throws {
        let tmp=url.deletingLastPathComponent().appendingPathComponent(".transaction-"+UUID().uuidString)
        let fd=open(tmp.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0o600);guard fd>=0 else {throw CocoaError(.fileWriteUnknown)}
        defer{close(fd);unlink(tmp.path)};try write(data,fd:fd)
        guard rename(tmp.path,url.path)==0 else {throw CocoaError(.fileWriteUnknown)};try syncDirectory(url.deletingLastPathComponent())
    }
    private static func write(_ data:Data,fd:Int32) throws {
        try data.withUnsafeBytes {raw in var at=0;while at<raw.count {let n=Darwin.write(fd,raw.baseAddress!.advanced(by:at),raw.count-at);guard n>0 else {throw CocoaError(.fileWriteUnknown)};at+=n}}
        guard fsync(fd)==0 else {throw CocoaError(.fileWriteUnknown)}
    }
    private static func syncDirectory(_ url:URL) throws {let fd=open(url.path,O_RDONLY|O_NOFOLLOW);guard fd>=0 else {throw CocoaError(.fileWriteUnknown)};defer{close(fd)};guard fsync(fd)==0 else {throw CocoaError(.fileWriteUnknown)}}
}
