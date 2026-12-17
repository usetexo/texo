import Foundation

/// Finite original Composer local-submit receipts. Socket written is not Core
/// consumption. File bytes stay only in the original Model pending queue.
@MainActor public final class NativeAttachmentSubmission {
    public typealias Scope=NativeAgentConnection.Scope
    public struct Basis:Codable,Equatable,Sendable {
        public let queueEpoch,queueRevision,contentHash,epoch,sessionSequence,turnSequence:String
        public let ids:[String],busy:Bool,expectedTurn:String?
        public init(queue:NativeAgentAttachments.Queue,contentHash:String,epoch:String,sessionSequence:UInt64,turnSequence:UInt64,busy:Bool,expectedTurn:String?) {queueEpoch=queue.epoch;queueRevision=queue.revision;self.contentHash=contentHash;self.epoch=epoch;self.sessionSequence=String(sessionSequence);self.turnSequence=String(turnSequence);ids=queue.items.map(\.id);self.busy=busy;self.expectedTurn=expectedTurn}
        public var valid:Bool {commandValid && !ids.isEmpty}
        /// Same exact queue/work witness; slash commands also admit an empty queue.
        public var commandValid:Bool {UUID(uuidString:queueEpoch) != nil && Self.u64(queueRevision) && Self.hash(contentHash) && RuntimeDraftRead.token(epoch) && Self.u64(sessionSequence) && sessionSequence != "0" && Self.u64(turnSequence) && (!busy || turnSequence != "0") && ids.count<=8 && Set(ids).count==ids.count && ids.allSatisfy {UUID(uuidString:$0)?.uuidString.lowercased()==$0} && (expectedTurn.map {RuntimeDraftRead.token($0)} ?? true) && (busy || expectedTurn==nil)}
        private static func u64(_ s:String)->Bool {UInt64(s).map {String($0)==s} == true}
        fileprivate static func hash(_ s:String)->Bool {s.utf8.count==64 && s.utf8.allSatisfy {(48...57).contains($0)||(97...102).contains($0)}}
        private enum CodingKeys:String,CodingKey {case queueEpoch,queueRevision,contentHash,epoch,sessionSequence,turnSequence,ids,busy,expectedTurn}
        public func encode(to encoder:any Encoder)throws {var c=encoder.container(keyedBy:CodingKeys.self);try c.encode(queueEpoch,forKey:.queueEpoch);try c.encode(queueRevision,forKey:.queueRevision);try c.encode(contentHash,forKey:.contentHash);try c.encode(epoch,forKey:.epoch);try c.encode(sessionSequence,forKey:.sessionSequence);try c.encode(turnSequence,forKey:.turnSequence);try c.encode(ids,forKey:.ids);try c.encode(busy,forKey:.busy);try c.encode(expectedTurn,forKey:.expectedTurn)}
    }
    public struct Request:Codable,Equatable,Sendable {
        public let requestID,storeEpoch,storeVersion,rawHash,textHash:String
        public let basis:Basis
        public init(requestID:String,storeEpoch:String,storeVersion:String,rawHash:String,textHash:String,basis:Basis) {self.requestID=requestID;self.storeEpoch=storeEpoch;self.storeVersion=storeVersion;self.rawHash=rawHash;self.textHash=textHash;self.basis=basis}
        public var valid:Bool {UUID(uuidString:requestID)?.uuidString.lowercased()==requestID && UUID(uuidString:storeEpoch) != nil && UInt64(storeVersion).map {String($0)==storeVersion} == true && Basis.hash(rawHash) && Basis.hash(textHash) && basis.valid}
        public func matches(_ base:AgentTextDraftStore.Value)->Bool {storeEpoch==base.storeEpoch && storeVersion==String(base.version) && rawHash==RuntimeDraftRead.hash(base.text) && textHash==RuntimeDraftRead.hash(base.text.trimmingCharacters(in:.whitespacesAndNewlines))}
    }
    public struct Reply:Encodable,Sendable {
        public let kind="native-agent-attachment-submission-v1",lifetime="native-process"
        public let state:String,basis:Basis?,targetHash:String?,access:NativeAgentConnection.Access?,request:Request?,draftResult:String?,value:NativeAgentConnection.Value?
        public init(_ state:String,basis:Basis?=nil,targetHash:String?=nil,access:NativeAgentConnection.Access?=nil,request:Request?=nil,draftResult:String?=nil,value:NativeAgentConnection.Value?=nil) {self.state=state;self.basis=basis;self.targetHash=targetHash;self.access=access;self.request=request;self.draftResult=draftResult;self.value=value}
        private enum CodingKeys:String,CodingKey {case kind,lifetime,state,basis,targetHash,access,request,draftResult,value}
        public func encode(to encoder:any Encoder)throws {var c=encoder.container(keyedBy:CodingKeys.self);try c.encode(kind,forKey:.kind);try c.encode(lifetime,forKey:.lifetime);try c.encode(state,forKey:.state);try c.encode(basis,forKey:.basis);try c.encode(targetHash,forKey:.targetHash);try c.encode(access,forKey:.access);try c.encode(request,forKey:.request);try c.encode(draftResult,forKey:.draftResult);try c.encode(value,forKey:.value)}
    }
    public struct Claim {public let text:String,base:AgentTextDraftStore.Value}
    private struct Record {let access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target;var base:AgentTextDraftStore.Value?,text:String?,state="prepared",draftResult:String?,value:NativeAgentConnection.Value?}
    private var records:[String:Record]=[:]
    private let capacity:Int
    public init(capacity:Int=4096) {self.capacity=capacity}
    public func known(_ id:String)->Bool {records[id] != nil}
    private func original(_ s:Scope,_ a:NativeAgentConnection.Access,_ r:Request)->Record? {
        let b=a.scope
        guard s.valid,s.nativeEpoch==b.nativeEpoch,s.resource==b.resource,s.client==b.client,s.window==b.window,s.source==b.source,s.workspace==b.workspace,r.valid,let v=records[r.requestID],v.access==a,v.request==r else {return nil};return v
    }
    public func target(scope:Scope,access:NativeAgentConnection.Access,request:Request)->NativeAgentConnection.Target? {original(scope,access,request)?.target}
    public func query(scope:Scope,access:NativeAgentConnection.Access,request:Request)->Reply {
        guard let v=original(scope,access,request) else {return .init("unknown")}
        return .init(v.state,targetHash:v.target.digest,access:access,request:request,draftResult:v.draftResult,value:v.value)
    }
    public func prepare(scope:Scope,access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target,base:AgentTextDraftStore.Value)->Bool {
        guard request.valid,scope==access.scope,!known(request.requestID),records.count<capacity,request.matches(base),base.text.utf8.count<=65536,!base.text.trimmingCharacters(in:.whitespacesAndNewlines).hasPrefix("/") else {return false}
        // Live Target/work pins below are execution authority, not permission
        // to replace an unresolved original intent after reconnect or progress.
        guard !records.values.contains(where:{sameUnresolvedIntent($0,access,request,target)}) else {return false}
        records[request.requestID]=Record(access:access,request:request,target:target,base:base,text:base.text.trimmingCharacters(in:.whitespacesAndNewlines));return true
    }
    private func sameUnresolvedIntent(_ record:Record,_ access:NativeAgentConnection.Access,_ request:Request,_ target:NativeAgentConnection.Target)->Bool {
        let old=record.request,a=old.basis,b=request.basis,t=record.target
        return record.state != "local-submitted" && t.identity==target.identity && t.nativeID==target.nativeID && t.created==target.created && t.coreToken==target.coreToken && record.access.origin==access.origin
            && old.storeEpoch==request.storeEpoch && old.storeVersion==request.storeVersion && old.rawHash==request.rawHash && old.textHash==request.textHash
            && a.queueEpoch==b.queueEpoch && a.ids==b.ids && a.contentHash==b.contentHash
    }
    public func claim(scope:Scope,access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target)->Claim? {
        guard scope==access.scope,var r=original(scope,access,request),r.target==target,r.state=="prepared",let base=r.base,let text=r.text else {return nil}
        r.state="unknown";r.base=nil;r.text=nil;records[request.requestID]=r;return .init(text:text,base:base)
    }
    public func submitted(scope:Scope,access:NativeAgentConnection.Access,request:Request,mutation:AgentTextDraftStore.Mutation) {
        guard var r=original(scope,access,request),r.state=="unknown" else {return}
        r.state="local-submitted";switch mutation {case .applied:r.draftResult="cleared";case .unchanged:r.draftResult="unchanged";case .conflict:r.draftResult="conflict";case .exhausted:r.draftResult="exhausted"};r.value = .init(mutation.value);records[request.requestID]=r
    }
}
