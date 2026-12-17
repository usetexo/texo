import CryptoKit
import Foundation

/// A finite claim on an actual Native Model connection. This is deliberately
/// not RuntimeDraftRead.Attach and cannot mint a Core host admission.
@MainActor public final class NativeAgentConnection {
    public typealias Scope=AgentDraftHandoff.Scope
    public struct Target:Equatable,Sendable {
        public let nativeID,identity,resolutionToken,modelToken,connectionToken,coreToken,nativeHost:String
        public let created,generation:UInt64
        public init(nativeID:String,created:UInt64,identity:String,resolutionToken:String,modelToken:String,connectionToken:String,generation:UInt64,coreToken:String,nativeHost:String) {
            self.nativeID=nativeID;self.created=created;self.identity=identity;self.resolutionToken=resolutionToken;self.modelToken=modelToken;self.connectionToken=connectionToken;self.generation=generation;self.coreToken=coreToken;self.nativeHost=nativeHost
        }
        public static func ==(a:Self,b:Self)->Bool {
            a.created==b.created && a.generation==b.generation && NativeAgentConnection.fingerprint(a.fields)==NativeAgentConnection.fingerprint(b.fields)
        }
        private var fields:[String] {[nativeID,identity,resolutionToken,modelToken,connectionToken,coreToken,nativeHost]}
        public var controlIdentity:String {digest}
        public var digest:String {NativeAgentConnection.fingerprint(fields+[String(created),String(generation)])}
        fileprivate var valid:Bool {generation>0 && fields.allSatisfy {!$0.isEmpty && !$0.contains("\0")} && created<=9_007_199_254_740_991}
    }
    public struct Value:Encodable,Equatable,Sendable {
        public let storeEpoch,version,text:String
        init(_ v:AgentTextDraftStore.Value) {storeEpoch=v.storeEpoch;version=String(v.version);text=v.text}
    }
    public struct Access:Codable,Equatable,Sendable {
        public let format:Int
        public let kind,accessID,sequence:String
        public let scope:Scope
        public let origin:RuntimeDraftRead.Origin
        public let nativeID:String
        public let created:UInt64
        public let connectionGeneration,targetHash,storeEpoch,baseVersion:String
        public let expires:Double
        public var seal:String
    }
    public struct Ticket:Codable,Equatable,Sendable {
        public let access:Access
        public let requestID,textHash:String
        public let baseline:RuntimeDraftRead.Baseline
    }
    public struct Receipt:Encodable,Equatable,Sendable {
        public let ticket:Ticket
        public let outcome:String
        public let proof:RuntimeDraftRead.Proof?
        public let storeEpoch,storeVersion,digest:String
        private enum CodingKeys:String,CodingKey {case ticket,outcome,proof,storeEpoch,storeVersion,digest}
        public func encode(to encoder:any Encoder)throws {var v=encoder.container(keyedBy:CodingKeys.self);try v.encode(ticket,forKey:.ticket);try v.encode(outcome,forKey:.outcome);try v.encode(proof,forKey:.proof);try v.encode(storeEpoch,forKey:.storeEpoch);try v.encode(storeVersion,forKey:.storeVersion);try v.encode(digest,forKey:.digest)}
    }
    public struct EditReceipt:Encodable,Equatable,Sendable {
        public let access:Access
        public let outcome:String
        public let value:Value
        public let proposedHash:String?
        public let digest:String
        private enum CodingKeys:String,CodingKey {case access,outcome,value,proposedHash,digest}
        public func encode(to encoder:any Encoder)throws {var v=encoder.container(keyedBy:CodingKeys.self);try v.encode(access,forKey:.access);try v.encode(outcome,forKey:.outcome);try v.encode(value,forKey:.value);try v.encode(proposedHash,forKey:.proposedHash);try v.encode(digest,forKey:.digest)}
    }
    public struct Reply:Encodable,Sendable {
        public let state:String
        public let value:Value?
        public let access:Access?
        public let ticket:Ticket?
        public let receipt:Receipt?
        public let lifetime="native-process"
        public init(_ state:String,value:Value?=nil,access:Access?=nil,ticket:Ticket?=nil,receipt:Receipt?=nil) {self.state=state;self.value=value;self.access=access;self.ticket=ticket;self.receipt=receipt}
        private enum CodingKeys:String,CodingKey {case state,value,access,ticket,receipt,lifetime}
        public func encode(to encoder:any Encoder)throws {
            var v=encoder.container(keyedBy:CodingKeys.self);try v.encode(state,forKey:.state);try v.encode(value,forKey:.value);try v.encode(access,forKey:.access);try v.encode(ticket,forKey:.ticket);try v.encode(receipt,forKey:.receipt);try v.encode(lifetime,forKey:.lifetime)
        }
    }
    public struct EditReply:Encodable,Sendable {
        public let state:String
        public let value:Value?
        public let access:Access?
        public let receipt:EditReceipt?
        public let lifetime="native-process"
        public init(_ state:String,value:Value?=nil,access:Access?=nil,receipt:EditReceipt?=nil) {self.state=state;self.value=value;self.access=access;self.receipt=receipt}
        private enum CodingKeys:String,CodingKey {case state,value,access,receipt,lifetime}
        public func encode(to encoder:any Encoder)throws {
            var v=encoder.container(keyedBy:CodingKeys.self);try v.encode(state,forKey:.state);try v.encode(value,forKey:.value);try v.encode(access,forKey:.access);try v.encode(receipt,forKey:.receipt);try v.encode(lifetime,forKey:.lifetime)
        }
    }
    /// Prompt-style busy append only; no expected-turn backend CAS is implied.
    public struct SteerBasis:Codable,Equatable,Sendable {
        public let epoch,sessionSequence,turnSequence:String
        public init(epoch:String,sessionSequence:UInt64,turnSequence:UInt64) {self.epoch=epoch;self.sessionSequence=String(sessionSequence);self.turnSequence=String(turnSequence)}
        public var valid:Bool {RuntimeDraftRead.token(epoch) && [sessionSequence,turnSequence].allSatisfy {s in UInt64(s).map {String($0)==s && $0>0 && $0<=9_007_199_254_740_991} ?? false}}
    }
    /// Internal execution value only. It is never an IPC response or a new
    /// authorization recovered from query. The service consumes it immediately.
    public struct Claim:Sendable {public let ticket:Ticket;public let text:String;public let steer:SteerBasis?}
    private enum Purpose {case text,control}
    private struct Record {
        let access:Access,target:Target,base:AgentTextDraftStore.Value?,purpose:Purpose
        var ticket:Ticket?,text:String?,steer:SteerBasis?,claimed=false,receipt:Receipt?,edit:EditReceipt?,editing=false,clearing=false
    }
    private let store:AgentTextDraftStore
    private let signingKey:SymmetricKey
    private let maxLive,maxTextBytes:Int
    private let controlEpoch=UUID().uuidString.lowercased()
    private let maxControls=4096
    private var sequence:UInt64=0
    private var records:[String:Record]=[:]
    public init(store:AgentTextDraftStore,maxLive:Int=128,maxTextBytes:Int=65536,signingKey:Data?=nil) {
        self.store=store;self.maxLive=maxLive;self.maxTextBytes=maxTextBytes;self.signingKey=signingKey.map {SymmetricKey(data:$0)} ?? SymmetricKey(size:.bits256)
    }
    nonisolated private static func fingerprint(_ fields:[String])->String {RuntimeDraftRead.lengthPrefixedHash(fields)}
    nonisolated private static func bytes<T:Encodable>(_ v:T)->Data {let e=JSONEncoder();e.outputFormatting=[.sortedKeys,.withoutEscapingSlashes];return try! e.encode(v)}
    private func exact<T:Encodable>(_ a:T,_ b:T)->Bool {Self.bytes(a)==Self.bytes(b)}
    private func authority(_ a:Scope,_ b:Scope)->Bool {Self.fingerprint([a.nativeEpoch,a.resource,a.client,a.window,a.source,a.workspace])==Self.fingerprint([b.nativeEpoch,b.resource,b.client,b.window,b.source,b.workspace])}
    private func signature(_ access:Access)->String {var unsigned=access;unsigned.seal="";return HMAC<SHA256>.authenticationCode(for:Self.bytes(unsigned),using:signingKey).map {String(format:"%02x",$0)}.joined()}
    private func valid(_ access:Access)->Bool {
        guard access.format==1,access.kind=="native-agent-connection",access.scope.valid,access.origin.valid,access.origin.kind=="agent_stream",access.created==access.origin.created,
              UUID(uuidString:access.accessID) != nil,UUID(uuidString:access.storeEpoch) != nil,access.expires.isFinite,
              let n=UInt64(access.sequence),n>0,n<=sequence,String(n)==access.sequence,
              let g=UInt64(access.connectionGeneration),g>0,String(g)==access.connectionGeneration,
              let v=UInt64(access.baseVersion),String(v)==access.baseVersion,access.targetHash.utf8.count==64,Data(hex:access.targetHash)?.count==32,access.seal.utf8.count==64 else {return false}
        var unsigned=access;unsigned.seal="";guard let mac=Data(hex:access.seal) else {return false}
        return HMAC<SHA256>.isValidAuthenticationCode(mac,authenticating:Self.bytes(unsigned),using:signingKey)
    }
    private func original(_ scope:Scope,_ access:Access,purpose:Purpose = .text)->String? {
        guard RuntimeDraftRead.equal(scope.nativeEpoch,access.scope.nativeEpoch) else {return "owner-changed"}
        guard scope.valid,authority(scope,access.scope),valid(access) else {return "unavailable"}
        guard let r=records[access.accessID] else {return "retired"}
        return r.purpose==purpose && exact(r.access,access) ? nil:"unavailable"
    }
    public func accessState(scope:Scope,access:Access)->String? {original(scope,access)}
    public func active(_ access:Access)->Bool {valid(access) && records[access.accessID].map {exact($0.access,access) && ($0.purpose == .text || access.expires>Date().timeIntervalSince1970)} == true}
    public func matches(scope:Scope,access:Access,target:Target)->Bool {original(scope,access)==nil && records[access.accessID]?.target==target}
    public func hasPendingText(target:Target)->Bool {records.values.contains {
        $0.purpose == .text && $0.target.identity==target.identity && $0.target.nativeID==target.nativeID && $0.target.created==target.created && $0.target.nativeHost==target.nativeHost && $0.target.coreToken==target.coreToken && $0.target.resolutionToken==target.resolutionToken && ($0.ticket != nil || $0.edit != nil || $0.editing)
    }}
    public func controlMatches(scope:Scope,access:Access,target:Target)->Bool {exact(scope,access.scope) && original(scope,access,purpose:.control)==nil && records[access.accessID]?.target==target && access.expires>Date().timeIntervalSince1970}
    /// Exact client lease retirement only; operation ledgers/read pins remain
    /// independent and keep their original query records. No text record moves.
    public func retireControls(client:String) {for(id,r)in records where r.purpose == .control && RuntimeDraftRead.equal(r.access.scope.client,client) {records.removeValue(forKey:id)}}
    /// No Store read, draft base, draft retirement or observation installation.
    /// Control grants never evict one another while an action may be awaiting.
    public func openControl(scope:Scope,target:Target,origin:RuntimeDraftRead.Origin,now:Date=Date())->Reply {
        guard scope.valid,target.valid,origin.valid,origin.kind=="agent_stream",target.created==origin.created,now.timeIntervalSince1970.isFinite else {return Reply("unavailable")}
        if let old=records.values.first(where:{$0.purpose == .control && exact($0.access.scope,scope) && $0.target==target && $0.access.origin==origin && $0.access.expires>now.timeIntervalSince1970}) {return Reply("available",access:old.access)}
        guard records.values.filter({$0.purpose == .control}).count<maxControls else {return Reply("capacity")}
        guard sequence<UInt64.max else {return Reply("exhausted")};sequence+=1
        var access=Access(format:1,kind:"native-agent-connection",accessID:UUID().uuidString.lowercased(),sequence:String(sequence),scope:scope,origin:origin,nativeID:target.nativeID,created:target.created,connectionGeneration:String(target.generation),targetHash:target.digest,storeEpoch:controlEpoch,baseVersion:"0",expires:now.addingTimeInterval(120).timeIntervalSince1970,seal:"")
        access.seal=signature(access);records[access.accessID]=Record(access:access,target:target,base:nil,purpose:.control)
        return Reply("available",access:access)
    }
    public static func permitsRead(_ origin:RuntimeDraftRead.Origin,snapshot:RuntimeDraftRead.Snapshot)->Bool {
        guard origin.valid,origin.kind=="agent_stream",origin.created<=9_007_199_254_740_991,origin.source==snapshot.source else {return false}
        let found=snapshot.sessions.filter {RuntimeDraftRead.equal($0.session,origin.session)}
        return found.count==1 && found[0].created==origin.created && RuntimeDraftRead.equal(found[0].kind,origin.kind) && !found[0].archived
    }
    /// Called only after explicit acquire, or a read of that original access.
    /// Unused grants can retire; prepared/claimed/receipt records never expire.
    public func open(scope:Scope,target:Target,origin:RuntimeDraftRead.Origin,now:Date=Date())->Reply {
        guard scope.valid,target.valid,origin.valid,origin.kind=="agent_stream",target.created==origin.created,now.timeIntervalSince1970.isFinite else {return Reply("unavailable")}
        let unused=records.values.filter {$0.purpose == .text && $0.ticket==nil && $0.edit==nil && !$0.editing && authority(scope,$0.access.scope) && (!RuntimeDraftRead.equal(scope.document,$0.access.scope.document) || $0.access.origin==origin)}.map { $0.access.accessID }
        for id in unused {records.removeValue(forKey:id)}
        guard !records.values.contains(where: {$0.purpose == .text && exact($0.access.scope,scope) && $0.access.origin==origin}),records.values.filter({$0.purpose == .text}).count<maxLive else {return Reply("capacity")}
        let base=store.value(for:target.identity);guard base.text.utf8.count<=maxTextBytes else {return Reply("too-large")}
        guard sequence<UInt64.max else {return Reply("exhausted")};sequence+=1
        var access=Access(format:1,kind:"native-agent-connection",accessID:UUID().uuidString.lowercased(),sequence:String(sequence),scope:scope,origin:origin,nativeID:target.nativeID,created:target.created,connectionGeneration:String(target.generation),targetHash:target.digest,storeEpoch:base.storeEpoch,baseVersion:String(base.version),expires:now.addingTimeInterval(120).timeIntervalSince1970,seal:"")
        access.seal=signature(access);records[access.accessID]=Record(access:access,target:target,base:base,purpose:.text)
        return Reply("available",value:Value(base),access:access)
    }
    public func preparation(scope:Scope,access:Access,text:String,steer:SteerBasis?=nil,now:Date=Date())->Reply? {
        if let state=original(scope,access) {return Reply(state)}
        guard exact(scope,access.scope),let r=records[access.accessID] else {return Reply("unavailable")}
        guard !records.values.contains(where: {$0.access.accessID != access.accessID && exact($0.access.scope,scope) && ($0.ticket != nil || $0.edit != nil || $0.editing)}) else {return Reply("blocked")}
        if r.edit != nil || r.editing {return Reply("blocked")}
        if let ticket=r.ticket {return RuntimeDraftRead.hash(text)==ticket.textHash && r.steer==steer ? Reply(r.receipt==nil ? "unconfirmed":"result",ticket:ticket,receipt:r.receipt):Reply("rejected")}
        guard steer?.valid ?? true,access.expires>now.timeIntervalSince1970,now.timeIntervalSince1970.isFinite,!text.isEmpty,text.utf8.count<=maxTextBytes else {return Reply("rejected")}
        guard !text.trimmingCharacters(in:.whitespacesAndNewlines).hasPrefix("/") else {return Reply("unsupported")};return nil
    }
    public func prepare(scope:Scope,access:Access,text:String,target:Target,baseline:RuntimeDraftRead.Baseline,steer:SteerBasis?=nil,now:Date=Date())->Reply {
        if let result=preparation(scope:scope,access:access,text:text,steer:steer,now:now) {return result}
        guard var r=records[access.accessID],r.target==target,store.value(for:target.identity)==r.base,
              RuntimeDraftRead.token(baseline.epoch),let n=UInt64(baseline.sequence),String(n)==baseline.sequence else {return Reply("conflict")}
        let ticket=Ticket(access:access,requestID:UUID().uuidString.lowercased(),textHash:RuntimeDraftRead.hash(text),baseline:baseline)
        r.ticket=ticket;r.text=text;r.steer=steer;records[access.accessID]=r;return Reply("prepared",ticket:ticket)
    }
    private func record(scope:Scope,ticket:Ticket)->Record? {guard original(scope,ticket.access)==nil,let r=records[ticket.access.accessID],r.ticket.map({exact($0,ticket)}) == true else {return nil};return r}
    /// Read permission for an already claimed exact ticket only. Missing,
    /// prepared, altered and retired tickets never reconstruct an old claim.
    public func claimed(scope:Scope,ticket:Ticket,target:Target)->Bool {
        guard let r=record(scope:scope,ticket:ticket) else {return false}
        return r.claimed && r.target==target
    }
    public func steerBasis(scope:Scope,ticket:Ticket)->SteerBasis? {record(scope:scope,ticket:ticket)?.steer}
    /// Synchronous claim before any IO. No duplicate/recovered call obtains it.
    public func claim(scope:Scope,ticket:Ticket,target:Target)->Claim? {
        guard exact(scope,ticket.access.scope),var r=record(scope:scope,ticket:ticket),r.target==target,!r.claimed,r.receipt==nil,let text=r.text else {return nil}
        r.claimed=true;records[ticket.access.accessID]=r;return Claim(ticket:ticket,text:text,steer:r.steer)
    }
    private func receipt(_ r:Record,outcome:String,proof:RuntimeDraftRead.Proof?,value:AgentTextDraftStore.Value)->Receipt {
        let fields=[String(decoding:Self.bytes(r.ticket!),as:UTF8.self),outcome,value.storeEpoch,String(value.version)] + (proof.map {[$0.epoch,$0.sequence,$0.requestID,$0.textHash]} ?? ["no-proof"])
        return Receipt(ticket:r.ticket!,outcome:outcome,proof:proof,storeEpoch:value.storeEpoch,storeVersion:String(value.version),digest:Self.fingerprint(fields))
    }
    public func preparationQuery(scope:Scope,access:Access)->Reply {
        if let state=original(scope,access) {return Reply(state)}
        guard var r=records[access.accessID] else {return Reply("unknown")}
        if r.edit != nil || r.editing {return Reply("blocked")}
        guard let ticket=r.ticket else {records.removeValue(forKey:access.accessID);return Reply("retired")}
        if !r.claimed && r.receipt==nil {r.receipt=receipt(r,outcome:"unapplied",proof:nil,value:r.base!);records[access.accessID]=r}
        return Reply(r.receipt==nil ? "unknown":"result",ticket:ticket,receipt:r.receipt)
    }
    public func cached(scope:Scope,ticket:Ticket)->Reply? {
        if let state=original(scope,ticket.access) {return Reply(state)}
        guard let r=record(scope:scope,ticket:ticket),!r.clearing else {return Reply("unknown")}
        if let receipt=r.receipt,receipt.outcome != "consumed" {return Reply("result",ticket:ticket,receipt:receipt)};return nil
    }
    /// A claimed attempt stays unknown even if the Model subsequently becomes
    /// busy/unready. That readiness is never evidence that it was not sent.
    public func execution(scope:Scope,ticket:Ticket)->Reply? {
        if let result=cached(scope:scope,ticket:ticket) {return result}
        guard let r=record(scope:scope,ticket:ticket) else {return Reply("unknown")}
        return r.claimed ? Reply("unknown",ticket:ticket):nil
    }
    private func valid(_ proof:RuntimeDraftRead.Proof,_ ticket:Ticket)->Bool {
        guard let seq=UInt64(proof.sequence),let base=UInt64(ticket.baseline.sequence),seq>base else {return false}
        return RuntimeDraftRead.equal(proof.epoch,ticket.baseline.epoch) && RuntimeDraftRead.equal(proof.requestID,ticket.requestID) && RuntimeDraftRead.equal(proof.textHash,ticket.textHash)
    }
    public func observe(scope:Scope,ticket:Ticket,target:Target,proof:RuntimeDraftRead.Proof?)->Reply {
        if let result=cached(scope:scope,ticket:ticket) {return result}
        guard var r=record(scope:scope,ticket:ticket),r.claimed,r.target==target,let proof,valid(proof,ticket),r.receipt?.proof.map({$0==proof}) ?? true else {return Reply("unknown",ticket:ticket)}
        r.receipt=r.receipt ?? receipt(r,outcome:"consumed",proof:proof,value:r.base!);records[ticket.access.accessID]=r
        return Reply("confirmed",ticket:ticket,receipt:r.receipt)
    }
    public func canClear(scope:Scope,ticket:Ticket)->Bool {exact(scope,ticket.access.scope) && record(scope:scope,ticket:ticket).map {!$0.clearing && $0.receipt?.outcome=="consumed"} == true}
    public func clear(scope:Scope,ticket:Ticket,target:Target,proof:RuntimeDraftRead.Proof?)->Reply {
        if let result=cached(scope:scope,ticket:ticket) {return result}
        guard canClear(scope:scope,ticket:ticket),var r=record(scope:scope,ticket:ticket),r.target==target,let proof,valid(proof,ticket),r.receipt?.proof==proof else {return Reply("unknown",ticket:ticket)}
        records[ticket.access.accessID]!.clearing=true
        let mutation=store.clear(ifUnchanged:r.base!),outcome:String
        switch mutation {case .applied:outcome="cleared";case .unchanged:outcome="unchanged";case .conflict:outcome="conflict";case .exhausted:outcome="exhausted"}
        r.clearing=false;r.receipt=receipt(r,outcome:outcome,proof:proof,value:mutation.value);records[ticket.access.accessID]=r
        return Reply("result",ticket:ticket,receipt:r.receipt)
    }
    public func ack(scope:Scope,ticket:Ticket,digest:String)->Reply {
        if let state=original(scope,ticket.access) {return Reply(state)}
        guard let r=record(scope:scope,ticket:ticket),!r.clearing,let receipt=r.receipt else {return Reply("unknown")}
        guard RuntimeDraftRead.equal(receipt.digest,digest) else {return Reply("rejected")}
        records.removeValue(forKey:ticket.access.accessID);return Reply("retired")
    }
    private func editReceipt(_ r:Record,outcome:String,hash:String?,value:AgentTextDraftStore.Value)->EditReceipt {
        let digest=Self.fingerprint([String(decoding:Self.bytes(r.access),as:UTF8.self),outcome,value.storeEpoch,String(value.version),value.text,hash ?? "no-proposed-value"])
        return EditReceipt(access:r.access,outcome:outcome,value:Value(value),proposedHash:hash,digest:digest)
    }
    /// Pure classification only. Unlike editQuery this never creates an
    /// unapplied fence or changes the Store; nil still needs live admission.
    public func editPreflight(scope:Scope,access:Access,text:String)->EditReply? {
        if let state=original(scope,access) {return EditReply(state)}
        guard exact(scope,access.scope),let r=records[access.accessID],!r.editing,!r.clearing else {return EditReply("unknown")}
        guard r.ticket==nil else {return EditReply("blocked")}
        guard !records.values.contains(where: {$0.access.accessID != access.accessID && exact($0.access.scope,scope) && ($0.ticket != nil || $0.edit != nil || $0.editing)}) else {return EditReply("blocked")}
        if let old=r.edit {return RuntimeDraftRead.equal(old.proposedHash ?? "",RuntimeDraftRead.hash(text)) ? EditReply("result",receipt:old):EditReply("rejected")}
        return nil
    }
    public func edit(scope:Scope,access:Access,text:String,target:Target,now:Date=Date())->EditReply {
        if let result=editPreflight(scope:scope,access:access,text:text) {return result}
        guard var r=records[access.accessID] else {return EditReply("unknown")}
        let hash=RuntimeDraftRead.hash(text)
        guard r.target==target,text.utf8.count<=maxTextBytes,now.timeIntervalSince1970.isFinite,access.expires>now.timeIntervalSince1970 else {return EditReply("rejected")}
        records[access.accessID]!.editing=true
        let mutation=store.set(text,for:target.identity,matching:r.base!),outcome:String
        switch mutation {case .applied,.unchanged:outcome="memory-applied";case .conflict:outcome="conflict";case .exhausted:outcome="exhausted"}
        r.edit=editReceipt(r,outcome:outcome,hash:hash,value:mutation.value);records[access.accessID]=r
        return EditReply("result",receipt:r.edit)
    }
    public func editQuery(scope:Scope,access:Access)->EditReply {
        if let state=original(scope,access) {return EditReply(state)}
        guard var r=records[access.accessID],!r.editing else {return EditReply("unknown")}
        guard r.ticket==nil else {return EditReply("blocked")}
        r.edit=r.edit ?? editReceipt(r,outcome:"unapplied",hash:nil,value:r.base!);records[access.accessID]=r
        return EditReply("result",receipt:r.edit)
    }
    public func editAck(scope:Scope,access:Access,digest:String)->EditReply {
        if let state=original(scope,access) {return EditReply(state)}
        guard let r=records[access.accessID],!r.editing,let receipt=r.edit else {return EditReply("unknown")}
        guard RuntimeDraftRead.equal(receipt.digest,digest) else {return EditReply("rejected")}
        records.removeValue(forKey:access.accessID);return EditReply("retired")
    }
}

private extension Data {
    init?(hex:String) {
        guard hex.utf8.count.isMultiple(of:2) else {return nil};var bytes:[UInt8]=[];let values=Array(hex.utf8)
        for n in stride(from:0,to:values.count,by:2) {guard let byte=UInt8(String(decoding:values[n...n+1],as:UTF8.self),radix:16) else {return nil};bytes.append(byte)};self.init(bytes)
    }
}
