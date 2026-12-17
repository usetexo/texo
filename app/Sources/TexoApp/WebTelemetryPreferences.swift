import TexoCore
import CoreFoundation
import CryptoKit
import Darwin
import Foundation

/// A finite adapter on the original Model/settings transaction and telemetry
/// actor. Its journal records original intent/completion, never event data or a
/// second preference authority. A settings receipt alone cannot prove opt-out.
@MainActor final class WebTelemetryPreferences {
    struct Snapshot {let settings:AppSettings;let generation:UInt64;let writable:Bool;let accountEpoch:UInt64;let account:String?;let collectionAllowed:Bool}
    struct Binding {let nativeEpoch:String,resource:String,client:String,window:String,document:String,source:String,workspace:String}
    struct Scope:Codable,Equatable,Sendable {
        let nativeEpoch:String,resource:String,client:String,window:String,document:String,source:String,workspace:String,accountEpoch:String,accountKey:String
        let settings:SettingsAuthority
    }
    struct Reference:Codable,Equatable,Sendable {let requestID:String,originalEpoch:String}
    struct Metadata:Codable,Equatable,Sendable {
        let requestID:String,originalEpoch:String,originalScope:Scope,enabled:Bool
        var outcome:String,settingsOutcome:String,collectionOutcome:String
        var cleanupRevision:Int=0
        var replaces:[Reference]=[]
        var supersededBy:String?=nil
        enum CodingKeys:String,CodingKey {case requestID,originalEpoch,originalScope,enabled,outcome,settingsOutcome,collectionOutcome,cleanupRevision,replaces,supersededBy}
        init(requestID:String,originalEpoch:String,originalScope:Scope,enabled:Bool,outcome:String,settingsOutcome:String,collectionOutcome:String,cleanupRevision:Int=0,replaces:[Reference]=[],supersededBy:String?=nil) {
            self.requestID=requestID;self.originalEpoch=originalEpoch;self.originalScope=originalScope;self.enabled=enabled;self.outcome=outcome;self.settingsOutcome=settingsOutcome;self.collectionOutcome=collectionOutcome;self.cleanupRevision=cleanupRevision;self.replaces=replaces;self.supersededBy=supersededBy
        }
        init(from decoder:Decoder)throws {
            let c=try decoder.container(keyedBy:CodingKeys.self)
            requestID=try c.decode(String.self,forKey:.requestID);originalEpoch=try c.decode(String.self,forKey:.originalEpoch);originalScope=try c.decode(Scope.self,forKey:.originalScope);enabled=try c.decode(Bool.self,forKey:.enabled)
            outcome=try c.decode(String.self,forKey:.outcome);settingsOutcome=try c.decode(String.self,forKey:.settingsOutcome);collectionOutcome=try c.decode(String.self,forKey:.collectionOutcome)
            cleanupRevision=try c.decodeIfPresent(Int.self,forKey:.cleanupRevision) ?? 0;replaces=try c.decodeIfPresent([Reference].self,forKey:.replaces) ?? [];supersededBy=try c.decodeIfPresent(String.self,forKey:.supersededBy)
        }
        func encode(to encoder:Encoder)throws {
            var c=encoder.container(keyedBy:CodingKeys.self)
            try c.encode(requestID,forKey:.requestID);try c.encode(originalEpoch,forKey:.originalEpoch);try c.encode(originalScope,forKey:.originalScope);try c.encode(enabled,forKey:.enabled)
            try c.encode(outcome,forKey:.outcome);try c.encode(settingsOutcome,forKey:.settingsOutcome);try c.encode(collectionOutcome,forKey:.collectionOutcome);try c.encode(cleanupRevision,forKey:.cleanupRevision);try c.encode(replaces,forKey:.replaces);try c.encode(supersededBy,forKey:.supersededBy)
        }
    }
    struct Stored:Codable,Sendable {let format:Int,rootResource:String;var operation:Metadata;let intent:SettingsIntent}
    private let settingsURL:URL
    private let snapshot:@MainActor ()throws->Snapshot
    private let adopt:@MainActor (SettingsSnapshot,UInt64)throws->Bool
    private let apply:@MainActor (Bool)async->Bool
    private let checkOwner:@MainActor ()throws->Void
    private let receipts:WebTelemetryReceiptIO
    private var running:Set<String>=[]
    init(root:URL,settingsURL:URL,snapshot:@escaping @MainActor ()throws->Snapshot,
         adopt:@escaping @MainActor (SettingsSnapshot,UInt64)throws->Bool,
         apply:@escaping @MainActor (Bool)async->Bool,checkOwner:@escaping @MainActor ()throws->Void) {
        self.settingsURL=settingsURL;self.snapshot=snapshot;self.adopt=adopt;self.apply=apply;self.checkOwner=checkOwner
        receipts=WebTelemetryReceiptIO(root:root)
    }
    private func invalid()->CocoaError{CocoaError(.coderInvalidValue)}
    private func fields(_ value:[String:Any],_ keys:Set<String>)throws{guard Set(value.keys)==keys else{throw invalid()}}
    private func text(_ value:Any?,max:Int)throws->String{guard let s=value as? String,!s.isEmpty,s.utf8.count<=max else{throw invalid()};return s}
    private func uuid(_ value:Any?)throws->String{let s=try text(value,max:36);guard UUID(uuidString:s)?.uuidString.lowercased()==s else{throw invalid()};return s}
    private func parseScope(_ value:Any?)throws->Scope {
        guard let value=value as? [String:Any],let authority=value["settings"] as? [String:Any] else{throw invalid()}
        try fields(value,["nativeEpoch","resource","client","window","document","source","workspace","accountEpoch","accountKey","settings"]);try fields(authority,["resource","generation"])
        let s=try JSONDecoder().decode(Scope.self,from:JSONSerialization.data(withJSONObject:value))
        guard try uuid(s.nativeEpoch)==s.nativeEpoch,try uuid(s.client)==s.client,try uuid(s.document)==s.document,
              try text(s.resource,max:256)==s.resource,try text(s.window,max:128)==s.window,
              try text(s.source,max:2048)==s.source,try text(s.workspace,max:256)==s.workspace,
              let account=UInt64(s.accountEpoch),String(account)==s.accountEpoch,
              s.accountKey.count==64,s.accountKey.utf8.allSatisfy({(48...57).contains($0)||(97...102).contains($0)}),
              s.settings.resource.count==32,s.settings.resource.utf8.allSatisfy({(48...57).contains($0)||(97...102).contains($0)}),s.settings.generation<=9_007_199_254_740_991 else{throw invalid()}
        return s
    }
    private func scope(_ b:Binding,_ s:Snapshot)throws->Scope {
        guard let authority=s.settings.storageVersion else{throw invalid()}
        let key=SHA256.hash(data:try JSONEncoder().encode([s.settings.syncServer,s.account ?? ""])).map{String(format:"%02x",$0)}.joined()
        return .init(nativeEpoch:b.nativeEpoch,resource:b.resource,client:b.client,window:b.window,document:b.document,source:b.source,workspace:b.workspace,accountEpoch:String(s.accountEpoch),accountKey:key,settings:authority)
    }
    private func sameDomain(_ a:Scope,_ b:Scope)->Bool {a.resource==b.resource && a.settings.resource==b.settings.resource}
    private func sameView(_ a:Scope,_ b:Scope)->Bool {
        sameDomain(a,b) && a.nativeEpoch==b.nativeEpoch && a.client==b.client && a.window==b.window && a.document==b.document && a.source==b.source && a.workspace==b.workspace && a.accountEpoch==b.accountEpoch && a.accountKey==b.accountKey
    }
    private func terminal(_ outcome:String)->Bool {["saved","rejected","superseded"].contains(outcome)}
    private func references(_ value:Any?)throws->[Reference] {
        guard let list=value as? [[String:Any]],!list.isEmpty,list.count<=128 else{throw invalid()}
        let result=try list.map {item in try fields(item,["requestID","originalEpoch"]);return Reference(requestID:try uuid(item["requestID"]),originalEpoch:try uuid(item["originalEpoch"]))}
        guard Set(result.map(\.requestID)).count==result.count else{throw invalid()};return result
    }
    private func replacementProof(_ row:Stored)async throws->Bool {
        guard row.operation.outcome=="saved",!row.operation.enabled,row.operation.settingsOutcome=="saved",row.operation.collectionOutcome=="confirmed",!row.operation.replaces.isEmpty else{return false}
        let url=settingsURL,intent=row.intent
        let result=try await Task.detached(priority:.utility){try SettingsTransactions.receipt(intent,url:url)}.value
        try checkOwner();return result=="applied"
    }
    private func globalRows(_ b:Binding)async throws->[Stored] {
        let all=try await receipts.all();try checkOwner();let current=try scope(b,snapshot())
        var rows=all.filter{$0.rootResource==b.resource && sameDomain($0.operation.originalScope,current)}
        for replacement in rows where !replacement.operation.replaces.isEmpty {
            let proven=try await replacementProof(replacement)
            if replacement.operation.outcome=="saved" {guard proven else{throw invalid()}}
            guard proven else{continue}
            for i in rows.indices where !terminal(rows[i].operation.outcome) && replacement.operation.replaces.contains(where:{$0.requestID==rows[i].operation.requestID && $0.originalEpoch==rows[i].operation.originalEpoch}) {
                rows[i].operation.outcome="superseded";rows[i].operation.supersededBy=replacement.operation.requestID
                rows[i]=try await receipts.persist(rows[i])
            }
        }
        for row in rows where row.operation.outcome=="superseded" {
            guard let replacement=rows.first(where:{$0.operation.requestID==row.operation.supersededBy}),replacement.operation.replaces.contains(where:{$0.requestID==row.operation.requestID && $0.originalEpoch==row.operation.originalEpoch}),try await replacementProof(replacement) else{throw invalid()}
        }
        return rows
    }
    private func projection(_ b:Binding,operation:Metadata?=nil)async throws->[String:Any] {
        let rows=try await globalRows(b);try checkOwner();let state=try snapshot(),s=try scope(b,state)
        var operation=operation
        if let item=operation {
            guard sameDomain(item.originalScope,s) else{throw invalid()}
            if let canonical=rows.first(where:{$0.operation.requestID==item.requestID}),terminal(canonical.operation.outcome){operation=canonical.operation}
        }
        let requests=rows.map {row->Metadata in
            var m=row.operation
            if m.outcome=="pending" && !running.contains(m.requestID) {m.outcome="unknown";if m.collectionOutcome=="pending"{m.collectionOutcome="unknown"}}
            return m
        }
        let canRecover=state.writable && running.isEmpty,blocked=requests.contains{!terminal($0.outcome)}
        return ["scope":try JSONSerialization.jsonObject(with:JSONEncoder().encode(s)),
                "projection":["enabled":state.settings.telemetryEnabled==true,"consent":state.settings.telemetryEnabled as Any? ?? NSNull(),"writable":canRecover && !blocked,"canRecover":canRecover,"collectionAllowed":state.collectionAllowed] as [String:Any],
                "operation":try operation.map{try JSONSerialization.jsonObject(with:JSONEncoder().encode($0))} ?? NSNull(),
                "requests":try JSONSerialization.jsonObject(with:JSONEncoder().encode(requests))]
    }
    func handle(_ b:Binding,command:[String:Any],validate:@escaping @MainActor ()throws->Void)async throws->[String:Any] {
        try validate();try checkOwner()
        guard JSONSerialization.isValidJSONObject(command),try JSONSerialization.data(withJSONObject:command).count<=32768 else{throw invalid()}
        switch try text(command["action"],max:16) {
        case "read":try fields(command,["action"]);return try await projection(b)
        case "query":
            try fields(command,["action","requestID","originalEpoch"])
            let id=try uuid(command["requestID"]),epoch=try uuid(command["originalEpoch"])
            guard var stored=try await receipts.read(id) else{return try await projection(b)}
            try validate();try checkOwner();let current=try scope(b,snapshot())
            guard stored.rootResource==b.resource,stored.operation.originalEpoch==epoch,sameDomain(stored.operation.originalScope,current) else{throw invalid()}
            if stored.operation.outcome=="pending" && !running.contains(id) {
                stored.operation.outcome="unknown";stored.operation.collectionOutcome="unknown"
            }
            if stored.operation.settingsOutcome != "saved" && stored.operation.settingsOutcome != "rejected" {
                let url=settingsURL,intent=stored.intent
                let result=try await Task.detached(priority:.utility){try SettingsTransactions.receipt(intent,url:url)}.value
                if let result {
                    stored.operation.settingsOutcome=result=="applied" ? "saved":"rejected"
                    if result != "applied" {stored.operation.outcome="rejected"}
                }
            }
            // Query only original evidence. Even a matching saved preference
            // never reruns configure/collection or manufactures its completion.
            try validate();return try await projection(b,operation:stored.operation)
        case "resume-clear":
            try fields(command,["action","requestID","originalEpoch","scope","cleanupRevision"])
            let id=try uuid(command["requestID"]),epoch=try uuid(command["originalEpoch"]),frozen=try parseScope(command["scope"])
            guard let number=command["cleanupRevision"] as? NSNumber,CFGetTypeID(number) != CFBooleanGetTypeID(),number.doubleValue>=0,number.doubleValue<=9_007_199_254_740_991,number.doubleValue.rounded()==number.doubleValue else{throw invalid()}
            let expected=number.intValue
            guard var stored=try await receipts.read(id),stored.operation.originalEpoch==epoch,sameDomain(stored.operation.originalScope,frozen),stored.rootResource==b.resource else{throw invalid()}
            try validate();try checkOwner();guard frozen == (try scope(b,snapshot())) else{throw invalid()}
            if stored.operation.cleanupRevision>expected || terminal(stored.operation.outcome) {return try await projection(b,operation:stored.operation)}
            guard stored.operation.cleanupRevision==expected,!stored.operation.enabled,stored.operation.settingsOutcome=="saved",stored.operation.collectionOutcome=="failed",running.isEmpty,try snapshot().writable,try snapshot().settings.telemetryEnabled==false else{throw invalid()}
            let url=settingsURL,intent=stored.intent
            guard try await Task.detached(priority:.utility,operation:{try SettingsTransactions.receipt(intent,url:url)}).value=="applied" else{throw invalid()}
            try validate();try checkOwner();guard running.isEmpty,frozen == (try scope(b,snapshot())) else{throw invalid()}
            running.insert(id);defer{running.remove(id)}
            stored.operation.cleanupRevision+=1;stored.operation.outcome="pending";stored.operation.collectionOutcome="pending"
            stored=try await receipts.persist(stored)
            var started=false
            do {
                try validate();try checkOwner();guard frozen == (try scope(b,snapshot())) else{throw invalid()}
                started=true
                let confirmed=await apply(false)
                try checkOwner();stored.operation.collectionOutcome=confirmed ? "confirmed":"failed";stored.operation.outcome=confirmed ? "saved":"unknown"
                stored=try await receipts.persist(stored)
            } catch {
                stored.operation.outcome="unknown";stored.operation.collectionOutcome=started ? "unknown":"failed"
                if let durable=try? await receipts.persist(stored){stored=durable}
            }
            running.remove(id);return try await projection(b,operation:stored.operation)
        case "execute","replace-clear":
            let replacing=command["action"] as? String=="replace-clear"
            try fields(command,replacing ? ["action","requestID","scope","replaces"]:["action","requestID","scope","enabled"])
            let replacements=replacing ? try references(command["replaces"]):[]
            let id=try uuid(command["requestID"]),frozen=try parseScope(command["scope"])
            let enabled:Bool
            if replacing {enabled=false}else{guard let number=command["enabled"] as? NSNumber,CFGetTypeID(number)==CFBooleanGetTypeID() else{throw invalid()};enabled=number.boolValue}
            guard !replacements.contains(where:{$0.requestID==id}) else{throw invalid()}
            if let old=try await receipts.read(id) {
                let current=try scope(b,snapshot())
                guard old.operation.originalScope==frozen,old.operation.enabled==enabled,old.operation.replaces==replacements,
                      sameView(frozen,current) else{throw invalid()}
                return try await projection(b,operation:old.operation)
            }
            let prior=try await globalRows(b),pending=prior.filter{!terminal($0.operation.outcome)}
            let blocked = !pending.isEmpty
            for ref in replacements {if let old=prior.first(where:{$0.operation.requestID==ref.requestID}) {guard old.operation.originalEpoch==ref.originalEpoch,!terminal(old.operation.outcome) else{throw invalid()}}}
            try validate();try checkOwner()
            let currentState=try snapshot(),current=try scope(b,currentState)
            guard sameView(frozen,current) else{throw invalid()}
            let accepted=currentState.writable && running.isEmpty && (!blocked || replacing) && frozen==current
            let intent=try SettingsTransactions.intent(patch:["telemetryEnabled":enabled],base:frozen.settings,id:id)
            let metadata=Metadata(requestID:id,originalEpoch:b.nativeEpoch,originalScope:frozen,enabled:enabled,outcome:accepted ? "pending":"rejected",settingsOutcome:accepted ? "pending":"rejected",collectionOutcome:"pending",replaces:replacements)
            var stored=Stored(format:1,rootResource:b.resource,operation:metadata,intent:intent)
            if !accepted {
                // A valid original view losing a settings/busy race receives
                // an exact durable no-execution result, never a stranded unknown.
                stored=try await receipts.persist(stored)
                return try await projection(b,operation:stored.operation)
            }
            running.insert(id)
            do {stored=try await receipts.persist(stored);try validate();try checkOwner();guard running.contains(id),frozen == (try scope(b,snapshot())) else{throw invalid()}}
            catch {
                running.remove(id)
                // No settings execution has been issued at this point. Record
                // the explicit rejection where the original owner still holds.
                if (try? checkOwner()) != nil {
                    stored.operation.outcome="rejected";stored.operation.settingsOutcome="rejected"
                    _ = try? await receipts.persist(stored)
                }
                throw error
            }
            // Keep the host's existing in-flight lease until both original
            // stages and their receipt finish; UI closure never cancels this.
            defer{running.remove(id)}
            var record=stored
            do {
                try checkOwner();guard frozen == (try scope(b,snapshot())) else{throw invalid()}
                let url=settingsURL,result=try await Task.detached(priority:.utility){try SettingsTransactions.execute(intent,url:url)}.value
                record.operation.settingsOutcome="saved"
                record=try await receipts.persist(record)
                try checkOwner();guard sameView(try scope(b,snapshot()),frozen),try adopt(result,currentState.generation) else{throw invalid()}
                let confirmed=await apply(enabled)
                try checkOwner()
                record.operation.collectionOutcome=confirmed ? (enabled && !currentState.collectionAllowed ? "policy-disabled":"confirmed"):"failed"
                record.operation.outcome=confirmed ? "saved":"unknown"
                record = try await receipts.persist(record)
            } catch {
                let url=settingsURL
                if let outcome=try? await Task.detached(priority:.utility,operation:{try SettingsTransactions.receipt(intent,url:url)}).value {
                    record.operation.settingsOutcome=outcome=="applied" ? "saved":"rejected"
                }
                record.operation.outcome=record.operation.settingsOutcome=="rejected" ? "rejected":"unknown"
                if record.operation.collectionOutcome=="pending" {record.operation.collectionOutcome="unknown"}
                if let durable=try? await receipts.persist(record){record=durable}
            }
            running.remove(id)
            return try await projection(b,operation:record.operation)
        default:throw invalid()
        }
    }
}

/// Metadata IO is serial, owner checked and fsynced. A later unknown callback
/// cannot overwrite an exact original terminal receipt.
private actor WebTelemetryReceiptIO {
    private let root:URL,directory:URL
    private var rootIdentity:String?,directoryIdentity:String?
    init(root:URL){self.root=root;directory=root.appendingPathComponent("telemetry-preference-receipts",isDirectory:true)}
    private func check()throws {
        try BrowserVaultOwnership.checkPaths(root:root.path,children:["telemetry-preference-receipts"])
        func identity(_ url:URL)throws->String {
            let a=try FileManager.default.attributesOfItem(atPath:url.path)
            guard a[.type] as? FileAttributeType == .typeDirectory,let d=a[.systemNumber] as? NSNumber,let i=a[.systemFileNumber] as? NSNumber else{throw CocoaError(.fileReadUnknown)}
            return "\(d):\(i)"
        }
        let r=try identity(root);if let rootIdentity{guard r==rootIdentity else{throw CocoaError(.fileReadUnknown)}}else{rootIdentity=r}
        let existed=FileManager.default.fileExists(atPath:directory.path)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let d=try identity(directory);if let directoryIdentity{guard d==directoryIdentity else{throw CocoaError(.fileReadUnknown)}}else{directoryIdentity=d}
        if !existed {try sync(root)}
    }
    private func sync(_ url:URL)throws{let fd=open(url.path,O_RDONLY);guard fd>=0 else{throw CocoaError(.fileWriteUnknown)};defer{close(fd)};guard fsync(fd)==0 else{throw CocoaError(.fileWriteUnknown)}}
    func read(_ id:String)throws->WebTelemetryPreferences.Stored? {
        try check();guard UUID(uuidString:id)?.uuidString.lowercased()==id else{throw CocoaError(.coderInvalidValue)}
        let url=directory.appendingPathComponent(id+".json")
        try BrowserVaultOwnership.checkPaths(root:root.path,children:["telemetry-preference-receipts", "telemetry-preference-receipts/"+id+".json"])
        guard FileManager.default.fileExists(atPath:url.path) else{return nil}
        let a=try FileManager.default.attributesOfItem(atPath:url.path)
        guard a[.type] as? FileAttributeType == .typeRegular,let size=a[.size] as? NSNumber,size.intValue<=32768 else{throw CocoaError(.fileReadUnknown)}
        let row=try JSONDecoder().decode(WebTelemetryPreferences.Stored.self,from:Data(contentsOf:url))
        let m=row.operation,s=m.originalScope
        let expected=try SettingsTransactions.intent(patch:["telemetryEnabled":m.enabled],base:s.settings,id:id)
        guard row.format==1,m.requestID==id,row.intent.requestID==id,row.rootResource==s.resource,m.originalEpoch==s.nativeEpoch,
              row.intent.resource==expected.resource,row.intent.generation==expected.generation,row.intent.commandHash==expected.commandHash,row.intent.commandJSON==expected.commandJSON,
              ["pending","unknown","saved","rejected","superseded"].contains(m.outcome),["pending","unknown","saved","rejected"].contains(m.settingsOutcome),["pending","unknown","confirmed","failed","policy-disabled"].contains(m.collectionOutcome),
              m.outcome != "saved" || m.settingsOutcome=="saved" && (m.collectionOutcome=="confirmed" || m.enabled && m.collectionOutcome=="policy-disabled"),
              m.outcome != "rejected" || m.settingsOutcome=="rejected",m.cleanupRevision>=0,m.cleanupRevision<=9_007_199_254_740_991,m.replaces.count<=128,Set(m.replaces.map(\.requestID)).count==m.replaces.count,
              m.replaces.allSatisfy({UUID(uuidString:$0.requestID)?.uuidString.lowercased()==$0.requestID && UUID(uuidString:$0.originalEpoch)?.uuidString.lowercased()==$0.originalEpoch && $0.requestID != id}),m.replaces.isEmpty || !m.enabled,
              (m.outcome=="superseded")==((m.supersededBy != nil)),m.supersededBy.map({UUID(uuidString:$0)?.uuidString.lowercased()==$0}) ?? true else{throw CocoaError(.coderInvalidValue)}
        let f=try FileHandle(forWritingTo:url);try f.synchronize();try f.close();try sync(directory)
        return row
    }
    func all()throws->[WebTelemetryPreferences.Stored] {
        try check();let names=try FileManager.default.contentsOfDirectory(atPath:directory.path).filter{!$0.hasSuffix(".tmp")}
        guard names.count<=4096 else{throw CocoaError(.fileReadUnknown)}
        return try names.map {name in
            guard name.hasSuffix(".json"),let row=try read(String(name.dropLast(5))) else{throw CocoaError(.coderInvalidValue)}
            return row
        }
    }
    func persist(_ row:WebTelemetryPreferences.Stored)throws->WebTelemetryPreferences.Stored {
        try check();var row=row
        if let old=try read(row.operation.requestID) {
            var a=old.operation,b=row.operation
            a.outcome="pending";b.outcome="pending";a.settingsOutcome="pending";b.settingsOutcome="pending";a.collectionOutcome="pending";b.collectionOutcome="pending"
            a.cleanupRevision=0;b.cleanupRevision=0;a.supersededBy=nil;b.supersededBy=nil
            guard old.rootResource==row.rootResource,a==b,old.intent.commandHash==row.intent.commandHash,old.intent.commandJSON==row.intent.commandJSON,old.intent.resource==row.intent.resource,old.intent.generation==row.intent.generation else{throw CocoaError(.coderInvalidValue)}
            if ["saved","rejected","superseded"].contains(old.operation.outcome) {return old}
            if row.operation.cleanupRevision<old.operation.cleanupRevision{return old}
            if row.operation.cleanupRevision>old.operation.cleanupRevision {
                guard row.operation.cleanupRevision==old.operation.cleanupRevision+1,!old.operation.enabled,old.operation.settingsOutcome=="saved",old.operation.collectionOutcome=="failed",row.operation.collectionOutcome=="pending" else{throw CocoaError(.coderInvalidValue)}
            }
            if old.operation.settingsOutcome=="saved"{row.operation.settingsOutcome="saved"}
        }
        let data=try JSONEncoder().encode(row),url=directory.appendingPathComponent(row.operation.requestID+".json"),temp=directory.appendingPathComponent(UUID().uuidString+".tmp")
        guard data.count<=32768 else{throw CocoaError(.coderInvalidValue)};defer{try? FileManager.default.removeItem(at:temp)}
        let fd=open(temp.path,O_CREAT|O_EXCL|O_WRONLY,0o600);guard fd>=0 else{throw CocoaError(.fileWriteUnknown)}
        let f=FileHandle(fileDescriptor:fd,closeOnDealloc:true);try f.write(contentsOf:data);try f.synchronize();try f.close()
        try check();guard rename(temp.path,url.path)==0 else{throw CocoaError(.fileWriteUnknown)};try sync(directory);return row
    }
}
