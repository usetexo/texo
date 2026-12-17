import TexoCore
import CoreFoundation
import CryptoKit
import Darwin
import Foundation

/// Finite presentation/command adapter on the Model's ORIGINAL coordinator.
/// The on-disk records contain request identity and optional original settings
/// intent only. Passwords, recovery input/output and their fingerprints are not
/// encoded. They never become a second account, Vault, SyncEngine or settings store.
@MainActor final class WebSyncSettings {
    struct Snapshot {
        let settings: AppSettings
        let generation: UInt64
        let writable: Bool
        let accountEpoch: UInt64
    }
    struct Binding {
        let epoch: String, resource: String, client: String, window: String
        let document: String, source: String, workspace: String
    }
    struct Scope: Codable, Equatable {
        let nativeEpoch: String, resource: String, client: String, window: String
        let document: String, source: String, workspace: String
        let serverHash: String, accountEpoch: String
        let settings: SettingsAuthority
        static func ==(a: Self,b: Self)->Bool {
            a.nativeEpoch==b.nativeEpoch && a.resource==b.resource && a.client==b.client
                && a.window==b.window && a.document==b.document && a.source==b.source
                && a.workspace==b.workspace && a.serverHash==b.serverHash
                && a.accountEpoch==b.accountEpoch && a.settings==b.settings
        }
    }
    struct Metadata: Codable, Equatable, Sendable {
        let requestID: String, originalEpoch: String, window: String
        let serverHash: String, accountEpoch: String, kind: String
        var outcome: String
    }
    struct Stored: Codable, Sendable {
        let format: Int, rootResource: String
        var operation: Metadata
        var settingsIntent: SettingsIntent?
    }
    enum Operation: Sendable {
        case server(String), signIn(String,String), signUp(String,String)
        case signOut, syncNow, makeCard(String), recover(String,RecoveryKey,String)
        case network, confirmCard(String)
        var kind: String {
            switch self {
            case .server:return "server"
            case .signIn:return "sign-in";case .signUp:return "sign-up"
            case .signOut:return "sign-out";case .syncNow:return "sync-now"
            case .makeCard:return "make-card";case .recover:return "recover"
            case .network:return "network-enable";case .confirmCard:return "confirm-card"
            }
        }
        var secrets: [String] {
            switch self {
            case .signIn(_,let p),.signUp(_,let p),.makeCard(let p):return [p]
            case .recover(_,let c,let p):return [c.formatted,p]
            default:return []
            }
        }
    }
    private final class Running {
        var stored: Stored
        let fingerprint: String
        var active = true
        var secrets: [String]
        init(_ stored:Stored,fingerprint:String,secrets:[String]) {
            self.stored=stored;self.fingerprint=fingerprint;self.secrets=secrets
        }
    }
    private let coordinator: SyncCoordinator
    private let root: URL
    private let settingsURL: URL
    private let snapshot: @MainActor () throws -> Snapshot
    private let adopt: @MainActor (SettingsSnapshot,UInt64) throws -> Bool
    private let checkOwner: @MainActor () throws -> Void
    private let validateBinding: @MainActor (Binding) throws -> Void
    private let processKey = SymmetricKey(size: .bits256)
    private let receipts: WebSyncReceiptIO
    private var running: [String:Running] = [:]
    private var observations: [String:String] = [:]
    private var safeMessages: [String:String] = [:]

    init(coordinator:SyncCoordinator,root:URL,settingsURL:URL,
         snapshot:@escaping @MainActor () throws -> Snapshot,
         adopt:@escaping @MainActor (SettingsSnapshot,UInt64) throws -> Bool,
         checkOwner:@escaping @MainActor () throws -> Void,
         validateBinding:@escaping @MainActor (Binding) throws -> Void) {
        self.coordinator=coordinator;self.root=root;self.settingsURL=settingsURL
        self.snapshot=snapshot;self.adopt=adopt;self.checkOwner=checkOwner
        self.validateBinding=validateBinding
        self.receipts=WebSyncReceiptIO(root:root)
    }
    private func invalid()->CocoaError {CocoaError(.coderInvalidValue)}
    private func text(_ value:Any?,max:Int=4096,empty:Bool=false)throws->String {
        guard let value=value as? String,value.utf8.count<=max,empty || !value.isEmpty else {throw invalid()};return value
    }
    private func uuid(_ value:Any?)throws->String {
        let value=try text(value,max:36);guard UUID(uuidString:value)?.uuidString.lowercased()==value else {throw invalid()};return value
    }
    private func fields(_ value:[String:Any],_ keys:Set<String>)throws {
        guard Set(value.keys)==keys else {throw invalid()}
    }
    private func bool(_ value:Any?)throws->Bool {
        guard let value=value as? NSNumber,CFGetTypeID(value)==CFBooleanGetTypeID() else {throw invalid()};return value.boolValue
    }
    private func object<T:Encodable>(_ value:T)throws->Any {
        try JSONSerialization.jsonObject(with:JSONEncoder().encode(value))
    }
    private func mac(_ value:Data)->String {
        HMAC<SHA256>.authenticationCode(for:value,using:processKey).map{String(format:"%02x",$0)}.joined()
    }
    private func scope(_ b:Binding,_ state:Snapshot)throws->Scope {
        guard let version=state.settings.storageVersion else {throw invalid()}
        return .init(nativeEpoch:b.epoch,resource:b.resource,client:b.client,window:b.window,
                     document:b.document,source:b.source,workspace:b.workspace,
                     serverHash:mac(Data(state.settings.syncServer.utf8)),
                     accountEpoch:String(state.accountEpoch),settings:version)
    }
    private func parseScope(_ value:Any?)throws->Scope {
        guard let value=value as? [String:Any],JSONSerialization.isValidJSONObject(value) else {throw invalid()}
        try fields(value,["nativeEpoch","resource","client","window","document","source","workspace","serverHash","accountEpoch","settings"])
        return try JSONDecoder().decode(Scope.self,from:JSONSerialization.data(withJSONObject:value))
    }
    private func operation(_ value:Any?)throws->Operation {
        guard let value=value as? [String:Any] else {throw invalid()}
        switch try text(value["kind"],max:32) {
        case "server":try fields(value,["kind","value"]);return .server(try text(value["value"],max:8192,empty:true).trimmingCharacters(in:.whitespacesAndNewlines))
        case "sign-in","sign-up":
            try fields(value,["kind","email","password"])
            let email=try text(value["email"]).trimmingCharacters(in:.whitespacesAndNewlines),password=try text(value["password"],max:131072)
            guard !email.isEmpty else {throw invalid()}
            return value["kind"] as? String=="sign-in" ? .signIn(email,password):.signUp(email,password)
        case "make-card":try fields(value,["kind","password"]);return .makeCard(try text(value["password"],max:131072))
        case "recover":
            try fields(value,["kind","email","card","password"])
            let email=try text(value["email"]).trimmingCharacters(in:.whitespacesAndNewlines)
            guard !email.isEmpty,let card=RecoveryKey(formatted:try text(value["card"],max:131072)) else {throw invalid()}
            return .recover(email,card,try text(value["password"],max:131072))
        case "sign-out":try fields(value,["kind"]);return .signOut
        case "sync-now":try fields(value,["kind"]);return .syncNow
        case "network-enable":try fields(value,["kind"]);return .network
        case "confirm-card":
            try fields(value,["kind","cardID","acknowledged"]);guard try bool(value["acknowledged"]) else {throw invalid()};return .confirmCard(try uuid(value["cardID"]))
        default:throw invalid()
        }
    }
    private func readStored(_ id:String)async throws->Stored? {
        try checkOwner();let value=try await receipts.read(id);try checkOwner();return value
    }
    @discardableResult private func persist(_ value:Stored)async throws->Stored {
        try checkOwner();let result=try await receipts.persist(value);try checkOwner();return result
    }
    private func safe(_ message:String)->String {
        let hash=mac(Data(message.utf8));if let safe=safeMessages[hash] {return safe}
        var value=message
        for item in running.values {for secret in item.secrets where !secret.isEmpty {value=value.replacingOccurrences(of:secret,with:"[Hidden]")}}
        return String(value.prefix(16384))
    }
    private func rememberErrors(_ secrets:[String]) {
        let messages:[String] = {
            var out=[coordinator.relayError,coordinator.networkError].compactMap{$0}
            if case .failed(let message)=coordinator.state {out.append(message)}
            return out
        }()
        for message in messages {
            var value=message;for secret in secrets where !secret.isEmpty {value=value.replacingOccurrences(of:secret,with:"[Hidden]")}
            safeMessages[mac(Data(message.utf8))]=String(value.prefix(16384))
        }
    }
    private func projection(_ b:Binding,operation:Metadata?=nil)throws->[String:Any] {
        try checkOwner();try validateBinding(b);let state=try snapshot(),scope=try scope(b,state),sync=coordinator
        let syncState:[String:Any]
        switch sync.state {
        case .off:syncState=["kind":"off","lastSynced":NSNull(),"message":NSNull()]
        case .syncing:syncState=["kind":"syncing","lastSynced":NSNull(),"message":NSNull()]
        case .idle(let last):syncState=["kind":"idle","lastSynced":last.map{$0.timeIntervalSince1970} as Any? ?? NSNull(),"message":NSNull()]
        case .failed(let message):syncState=["kind":"failed","lastSynced":NSNull(),"message":safe(message)]
        }
        let card=sync.settingsPendingCard.map{["id":$0.id,"formatted":$0.formatted]}
        let p:[String:Any]=[
            "format":1,"server":state.settings.syncServer,"serverConfigured":state.settings.syncServerURL != nil,
            "serverAdopted":state.writable && sync.settingsServerURL==state.settings.syncServerURL,
            "sidebar":true,"account":sync.account as Any? ?? NSNull(),"state":syncState,
            "hasRecovery":sync.hasRecovery as Any? ?? NSNull(),
            "network":["phase":sync.networkStatus.phase,"message":safe(sync.networkStatus.message),"addresses":sync.networkStatus.addresses,
                       "error":sync.networkError.map{safe($0)} as Any? ?? NSNull(),"busy":sync.networkBusy,"authorizationAvailable":true] as [String:Any],
            "relayError":sync.relayError.map{safe($0)} as Any? ?? NSNull(),"pendingCard":card as Any? ?? NSNull(),
            "busy":running.values.contains{$0.active}
        ]
        return ["scope":try object(scope),"projection":p,"operation":try operation.map{try object($0)} ?? NSNull()]
    }
    private func observe(_ b:Binding) {
        let key=b.client+"\n"+b.window
        let view=b.client+"\n"+b.window+"\n"+b.document
        if let old=observations[key],old != view {coordinator.endSettingsObservation(old)}
        observations[key]=view;coordinator.beginSettingsObservation(view)
    }
    func retire(client:String) {
        for key in observations.keys.filter({$0.hasPrefix(client+"\n")}) {
            if let view=observations.removeValue(forKey:key) {coordinator.endSettingsObservation(view)}
        }
        // Accepted work is not canceled or retried by UI/client retirement.
    }
    func handle(_ b:Binding,command:[String:Any],validate:@escaping @MainActor ()throws->Void)async throws->[String:Any] {
        try validate();try checkOwner()
        guard JSONSerialization.isValidJSONObject(command),try JSONSerialization.data(withJSONObject:command).count<=600000 else {throw invalid()}
        switch try text(command["action"],max:16) {
        case "read":try fields(command,["action"]);observe(b);return try projection(b)
        case "close":
            try fields(command,["action","scope"]);let original=try parseScope(command["scope"])
            guard original.nativeEpoch==b.epoch,original.resource==b.resource,original.client==b.client,original.window==b.window,original.document==b.document else {throw invalid()}
            let key=b.client+"\n"+b.window,view=b.client+"\n"+b.window+"\n"+b.document
            if observations[key]==view {observations.removeValue(forKey:key);coordinator.endSettingsObservation(view)}
            return try projection(b)
        case "query":
            try fields(command,["action","requestID","originalEpoch"])
            let id=try uuid(command["requestID"]),epoch=try uuid(command["originalEpoch"])
            guard var stored=try await readStored(id),stored.rootResource==b.resource,stored.operation.originalEpoch==epoch,stored.operation.window==b.window else {return try projection(b)}
            if let live=running[id] {stored=live.stored}
            else if stored.operation.outcome=="pending" {stored.operation.outcome="unknown"}
            // Query an original settings receipt only. Never call execute to
            // turn an absent result/current value into a terminal observation.
            if let intent=stored.settingsIntent,stored.operation.outcome=="unknown" || stored.operation.outcome=="pending" {
                let url=settingsURL
                let outcome=try await Task.detached(priority:.utility){try SettingsTransactions.receipt(intent,url:url)}.value
                if let outcome {stored.operation.outcome=outcome=="applied" ? "saved":"rejected";stored=try await persist(stored);if let live=running[id] {live.stored=stored}}
            }
            try validate();return try projection(b,operation:stored.operation)
        case "execute":
            try fields(command,["action","requestID","scope","operation"])
            let id=try uuid(command["requestID"]),frozen=try parseScope(command["scope"]),state=try snapshot(),current=try scope(b,state)
            guard frozen==current else {throw invalid()}
            let op=try operation(command["operation"])
            switch op {
            case .server,.confirmCard:break
            default:guard state.writable,coordinator.settingsServerURL==state.settings.syncServerURL,state.settings.syncServerURL != nil else{throw invalid()}
            }
            if coordinator.pendingCard != nil {if case .confirmCard = op {}else{throw invalid()}}
            let fingerprint=mac(try JSONSerialization.data(withJSONObject:command["operation"]!,options:[.sortedKeys]))
            if let prior=running[id] {guard prior.fingerprint==fingerprint else {throw invalid()};return try projection(b,operation:prior.stored.operation)}
            if let prior=try await readStored(id) {guard prior.rootResource==b.resource,prior.operation.originalEpoch==frozen.nativeEpoch,prior.operation.window==b.window,prior.operation.kind==op.kind else {throw invalid()};return try projection(b,operation:prior.operation)}
            // The disk lookup yielded the actor. A concurrent copy of the same
            // UUID must not admit another confirmation/auth task on resumption.
            if let prior=running[id] {guard prior.fingerprint==fingerprint else {throw invalid()};return try projection(b,operation:prior.stored.operation)}
            // Authentication has no remote original-UUID result endpoint. A
            // previous process's pending/unknown callback is not disproved by
            // an equal current account, server or a reset local epoch.
            if case .confirmCard = op {} else {
                guard !(try await receipts.hasUnconfirmed()) else {throw invalid()}
                try validate();guard try scope(b,snapshot())==frozen else {throw invalid()}
            }
            guard running.count<4096 else {throw invalid()}
            if case .confirmCard = op {} else {guard !running.values.contains(where:{$0.active}) else {throw invalid()}}
            let metadata=Metadata(requestID:id,originalEpoch:b.epoch,window:b.window,serverHash:frozen.serverHash,accountEpoch:frozen.accountEpoch,kind:op.kind,outcome:"pending")
            var stored=Stored(format:1,rootResource:b.resource,operation:metadata,settingsIntent:nil)
            if case .server(let value)=op {guard state.writable else {throw invalid()};stored.settingsIntent=try SettingsTransactions.intent(patch:["syncServer":value],base:current.settings,id:id)}
            let live=Running(stored,fingerprint:fingerprint,secrets:op.secrets);running[id]=live
            do {
                live.stored=try await persist(stored);try validate();guard try scope(b,snapshot())==frozen else {throw invalid()}
                if coordinator.pendingCard != nil {if case .confirmCard = op {}else{throw invalid()}}
            }
            catch {live.stored.operation.outcome="rejected";live.active=false;live.secrets=[];if let saved=try? await persist(live.stored){live.stored=saved};throw error}
            coordinator.beginSettingsWork()
            Task { @MainActor [self] in
                defer {rememberErrors(live.secrets);live.secrets=[];live.active=false;running.removeValue(forKey:id);coordinator.endSettingsWork()}
                do {
                    try checkOwner()
                    if let intent=live.stored.settingsIntent {
                        let url=settingsURL
                        let result=try await Task.detached(priority:.utility){try SettingsTransactions.execute(intent,url:url)}.value
                        try checkOwner();_ = try adopt(result,state.generation)
                        live.stored.operation.outcome="saved"
                    } else if case .confirmCard(let cardID)=op {
                        live.stored.operation.outcome=coordinator.confirmSettingsCard(cardID) ? "returned":"rejected"
                    } else {
                        let result=await coordinator.performSettingsOperation(op,validating:{[self] in
                            try validate();try checkOwner()
                            let view=b.client+"\n"+b.window+"\n"+b.document
                            guard observations[b.client+"\n"+b.window]==view,try scope(b,snapshot())==frozen else{throw invalid()}
                        })
                        live.stored.operation.outcome=result
                    }
                    live.stored=try await persist(live.stored)
                }catch {
                    // A callback/transport/owner failure after admission is not
                    // a proof that registration, a write or permission never ran.
                    live.stored.operation.outcome="unknown";if let saved=try? await persist(live.stored){live.stored=saved}
                }
            }
            return try projection(b,operation:live.stored.operation)
        default:throw invalid()
        }
    }
}

/// Serial metadata IO. A query winning with an original terminal receipt cannot
/// be overwritten by a later callback's conservative unknown observation.
private actor WebSyncReceiptIO {
    private let root:URL
    private let directory:URL
    private var rootIdentity:String?
    private var directoryIdentity:String?
    init(root:URL){let canonical=root.resolvingSymlinksInPath();self.root=canonical;self.directory=canonical.appendingPathComponent("sync-settings-receipts",isDirectory:true)}
    private func check()throws {
        try BrowserVaultOwnership.checkPaths(root:root.path,children:["sync-settings-receipts"])
        let a=try FileManager.default.attributesOfItem(atPath:root.path)
        guard a[.type] as? FileAttributeType == .typeDirectory,let device=a[.systemNumber] as? NSNumber,let inode=a[.systemFileNumber] as? NSNumber else {throw CocoaError(.fileReadUnknown)}
        let identity="\(device):\(inode)";if let rootIdentity {guard rootIdentity==identity else {throw CocoaError(.fileReadUnknown)}}else{rootIdentity=identity}
        let existed=FileManager.default.fileExists(atPath:directory.path)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let d=try FileManager.default.attributesOfItem(atPath:directory.path);guard d[.type] as? FileAttributeType == .typeDirectory else {throw CocoaError(.fileReadUnknown)}
        guard let dd=d[.systemNumber] as? NSNumber,let di=d[.systemFileNumber] as? NSNumber else {throw CocoaError(.fileReadUnknown)}
        let descendantIdentity="\(dd):\(di)";if let directoryIdentity {guard directoryIdentity==descendantIdentity else{throw CocoaError(.fileReadUnknown)}}else{directoryIdentity=descendantIdentity}
        if !existed {let fd=open(root.path,O_RDONLY);guard fd>=0 else{throw CocoaError(.fileWriteUnknown)};defer{close(fd)};guard fsync(fd)==0 else{throw CocoaError(.fileWriteUnknown)}}
    }
    func read(_ id:String)throws->WebSyncSettings.Stored? {
        try check();guard UUID(uuidString:id)?.uuidString.lowercased()==id else {throw CocoaError(.coderInvalidValue)}
        let url=directory.appendingPathComponent(id+".json")
        try BrowserVaultOwnership.checkPaths(root:root.path,children:["sync-settings-receipts", "sync-settings-receipts/"+id+".json"])
        guard FileManager.default.fileExists(atPath:url.path) else{return nil}
        let a=try FileManager.default.attributesOfItem(atPath:url.path)
        guard a[.type] as? FileAttributeType == .typeRegular,let size=a[.size] as? NSNumber,size.intValue<=32768 else {throw CocoaError(.fileReadUnknown)}
        let value=try JSONDecoder().decode(WebSyncSettings.Stored.self,from:Data(contentsOf:url))
        guard value.format==1,value.operation.requestID==id,["pending","unknown","returned","saved","rejected"].contains(value.operation.outcome) else {throw CocoaError(.coderInvalidValue)}
        if ["returned","saved","rejected"].contains(value.operation.outcome) {
            let file=try FileHandle(forWritingTo:url);try file.synchronize();try file.close()
            let fd=open(directory.path,O_RDONLY);guard fd>=0 else{throw CocoaError(.fileWriteUnknown)};defer{close(fd)}
            guard fsync(fd)==0 else{throw CocoaError(.fileWriteUnknown)}
        }
        return value
    }
    func hasUnconfirmed()throws->Bool {
        try check()
        let names=try FileManager.default.contentsOfDirectory(atPath:directory.path).filter{!$0.hasSuffix(".tmp")}
        guard names.count<=4096 else{throw CocoaError(.fileReadUnknown)}
        for name in names {
            guard name.hasSuffix(".json") else{throw CocoaError(.coderInvalidValue)}
            let id=String(name.dropLast(5))
            guard let row=try read(id) else{throw CocoaError(.fileReadUnknown)}
            if row.operation.outcome=="pending" || row.operation.outcome=="unknown" {return true}
        }
        return false
    }
    func persist(_ value:WebSyncSettings.Stored)throws->WebSyncSettings.Stored {
        try check()
        if let old=try read(value.operation.requestID) {
            var a=old.operation,b=value.operation;a.outcome="pending";b.outcome="pending"
            guard old.rootResource==value.rootResource,a==b else{throw CocoaError(.coderInvalidValue)}
            if let a=old.settingsIntent,let b=value.settingsIntent {
                guard a.requestID==b.requestID,a.resource==b.resource,a.generation==b.generation,a.commandJSON==b.commandJSON,a.commandHash==b.commandHash else{throw CocoaError(.coderInvalidValue)}
            }else{guard (old.settingsIntent==nil)==(value.settingsIntent==nil) else{throw CocoaError(.coderInvalidValue)}}
            if ["returned","saved","rejected"].contains(old.operation.outcome){return old}
        }
        let data=try JSONEncoder().encode(value),url=directory.appendingPathComponent(value.operation.requestID+".json"),temp=directory.appendingPathComponent(UUID().uuidString+".tmp")
        guard data.count<=32768 else{throw CocoaError(.coderInvalidValue)}
        defer{try? FileManager.default.removeItem(at:temp)}
        let fd=open(temp.path,O_CREAT|O_EXCL|O_WRONLY,0o600);guard fd>=0 else{throw CocoaError(.fileWriteUnknown)}
        let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true);try file.write(contentsOf:data);try file.synchronize();try file.close()
        try check();guard rename(temp.path,url.path)==0 else{throw CocoaError(.fileWriteUnknown)}
        let dir=open(directory.path,O_RDONLY);guard dir>=0 else{throw CocoaError(.fileWriteUnknown)};defer{close(dir)}
        guard fsync(dir)==0 else{throw CocoaError(.fileWriteUnknown)};return value
    }
}
