import Foundation
import CoreFoundation

/// Claims a single invocation of the original Model.cancel. A Void invocation
/// has no write/consumption receipt; observations describe independent business
/// state and may result from another authorized Native window.
@MainActor public final class NativeAgentStop {
    public typealias Scope = NativeAgentConnection.Scope
    public struct Offer:Codable,Equatable,Sendable {
        public let epoch,turnSequence,ongoingSequence:String
        public let busy,ongoing:Bool
        public init(epoch:String,turnSequence:UInt64,ongoingSequence:UInt64,busy:Bool,ongoing:Bool) {
            self.epoch=epoch;self.turnSequence=String(turnSequence);self.ongoingSequence=String(ongoingSequence);self.busy=busy;self.ongoing=ongoing
        }
        public var valid:Bool {RuntimeDraftRead.token(epoch) && Self.decimal(turnSequence) && Self.decimal(ongoingSequence) && (busy || ongoing) && (busy ? turnSequence != "0":true) && (ongoing ? ongoingSequence != "0":true)}
        private static func decimal(_ s:String)->Bool {UInt64(s).map {String($0)==s && $0<=9_007_199_254_740_991} ?? false}
    }
    public struct Request:Codable,Equatable,Sendable {
        public let requestID:String
        public let basis:Offer
        public init(requestID:String,basis:Offer) {self.requestID=requestID;self.basis=basis}
        public var valid:Bool {UUID(uuidString:requestID)?.uuidString.lowercased()==requestID && basis.valid}
    }
    public struct Observation:Codable,Equatable,Sendable {
        public let epoch,sequence,turnSequence,ongoingSequence:String
        public let busy,ongoing,synchronousQuestion:Bool
        public let source:String
        public init(epoch:String,sequence:UInt64,turnSequence:UInt64,ongoingSequence:UInt64,busy:Bool,ongoing:Bool,synchronousQuestion:Bool) {
            self.epoch=epoch;self.sequence=String(sequence);self.turnSequence=String(turnSequence);self.ongoingSequence=String(ongoingSequence);self.busy=busy;self.ongoing=ongoing;self.synchronousQuestion=synchronousQuestion;source="original-core-state-v1"
        }
    }
    public struct Reply:Encodable,Sendable {
        public let state:String,offer:Offer?,access:NativeAgentConnection.Access?,request:Request?,dispatch:String?,observation:Observation?,targetHash:String?
        public let kind="native-agent-stop-control-v1",lifetime="native-process"
        public init(_ state:String,offer:Offer?=nil,access:NativeAgentConnection.Access?=nil,request:Request?=nil,dispatch:String?=nil,observation:Observation?=nil,targetHash:String?=nil) {self.state=state;self.offer=offer;self.access=access;self.request=request;self.dispatch=dispatch;self.observation=observation;self.targetHash=targetHash}
        private enum CodingKeys:String,CodingKey {case state,offer,access,request,dispatch,observation,targetHash,kind,lifetime}
        public func encode(to encoder:any Encoder)throws {var v=encoder.container(keyedBy:CodingKeys.self);try v.encode(state,forKey:.state);try v.encode(offer,forKey:.offer);try v.encode(access,forKey:.access);try v.encode(request,forKey:.request);try v.encode(dispatch,forKey:.dispatch);try v.encode(observation,forKey:.observation);try v.encode(targetHash,forKey:.targetHash);try v.encode(kind,forKey:.kind);try v.encode(lifetime,forKey:.lifetime)}
    }
    private struct Record {let access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target;var dispatch="unknown"}
    private var records:[String:Record]=[:]
    private let capacity:Int
    public init(capacity:Int=4096) {self.capacity=capacity}
    private func original(_ scope:Scope,_ access:NativeAgentConnection.Access,_ request:Request)->Record? {
        let a=scope,b=access.scope
        guard scope.valid,a.nativeEpoch==b.nativeEpoch,a.resource==b.resource,a.client==b.client,a.window==b.window,a.source==b.source,a.workspace==b.workspace,request.valid,let r=records[request.requestID],r.access==access,r.request==request else {return nil};return r
    }
    public func known(_ id:String)->Bool {records[id] != nil}
    public func cached(scope:Scope,access:NativeAgentConnection.Access,request:Request)->Reply? {
        guard let r=original(scope,access,request) else {return nil}
        return .init(r.dispatch,access:access,request:request,dispatch:r.dispatch,targetHash:r.target.controlIdentity)
    }
    public func target(scope:Scope,access:NativeAgentConnection.Access,request:Request)->NativeAgentConnection.Target? {original(scope,access,request)?.target}
    public func claim(scope:Scope,access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target,now:Date=Date())->Bool {
        guard request.valid,scope==access.scope,scope.valid,access.expires>now.timeIntervalSince1970,records[request.requestID]==nil,records.count<capacity,
              !records.values.contains(where:{$0.target==target && $0.request.basis==request.basis}) else {return false}
        records[request.requestID] = .init(access:access,request:request,target:target);return true
    }
    public func attempted(scope:Scope,access:NativeAgentConnection.Access,request:Request,invoked:Bool) {
        guard var r=original(scope,access,request) else {return};r.dispatch=invoked ? "attempted":"unknown";records[request.requestID]=r
    }
    /// One current, bounded original history projection. No terminal is ever
    /// attributed to this transport UUID and no observation grants replay.
    public struct Page:Sendable {
        public let observation:Observation
        public let sessionSequence:UInt64
        public func permits(_ basis:Offer)->Bool {
            let o=observation
            return basis.valid && o.epoch==basis.epoch && o.turnSequence==basis.turnSequence && o.ongoingSequence==basis.ongoingSequence && o.busy==basis.busy && o.ongoing==basis.ongoing && !o.synchronousQuestion
        }
        private enum Invalid:Error {case input}
        private static func uint(_ value:Any?)throws->UInt64 {guard let n=value as? NSNumber,CFGetTypeID(n) != CFBooleanGetTypeID(),!["f","d"].contains(String(cString:n.objCType)),let v=UInt64(n.stringValue),v<=9_007_199_254_740_991 else {throw Invalid.input};return v}
        public static func decode(_ data:Data,expected:RuntimeDraftRead.Origin)throws->Self? {
            guard data.count<=8*1024*1024,let raw=try JSONSerialization.jsonObject(with:data) as? [String:Any],Set(raw.keys).isSubset(of:["res","origin","page","seq"]),raw["res"] as? String=="runtime_read",let originRaw=raw["origin"] as? [String:Any] else {throw Invalid.input}
            let origin=try JSONDecoder().decode(RuntimeDraftRead.Origin.self,from:JSONSerialization.data(withJSONObject:originRaw));guard expected.valid,origin==expected else {throw Invalid.input}
            if raw["page"] is NSNull {return nil}
            guard let page=raw["page"] as? [String:Any],Set(page.keys)==Set(["type","version","epoch","sequence","before","events","state"]),["panel_snapshot","panel_history"].contains(page["type"] as? String ?? ""),try uint(page["version"])==1,let epoch=page["epoch"] as? String,RuntimeDraftRead.token(epoch),let events=page["events"] as? [[String:Any]],events.count<=100000,let state=page["state"] as? [[String:Any]],state.count<=100000 else {throw Invalid.input}
            let sequence=try uint(page["sequence"]);if !(page["before"] is NSNull) {guard try uint(page["before"])<=sequence else {throw Invalid.input}}
            var last:UInt64?,rows:[UInt64:[String:Any]]=[:]
            for event in events {let n=try uint(event["seq"]);guard n<=sequence,last.map({n>$0}) ?? true else {throw Invalid.input};last=n;rows[n]=event}
            for event in state {let n=try uint(event["seq"]);guard n<=sequence else {throw Invalid.input};rows[n]=event}
            var busy=false,turn:UInt64=0,session:UInt64=0,activity=AgentPanelActivity()
            for n in rows.keys.sorted() {
                let row=rows[n]!,type=row["type"] as? String ?? ""
                activity.apply(row)
                if type=="session_started" {session=n}
                // Same original Model turn claims: selection/configuration and
                // workspace-trust/replay protocol errors do not end its work.
                if type=="protocol_error",(row["message"] as? String ?? "").contains("replay") || row["operation"] as? String=="workspace_trust" {continue}
                if ["session_started","turn_started","turn_completed","turn_cancelled","turn_failed","protocol_error","background_started","background_cleared"].contains(type) {busy=type=="turn_started";turn=n}
            }
            let synchronous=state.contains {($0["type"] as? String)=="user_input_required" && ($0["delivery"] as? String) != "async"}
            return .init(observation:.init(epoch:epoch,sequence:sequence,turnSequence:turn,ongoingSequence:activity.hasOngoingActivity ? activity.ongoingSequence ?? 0:0,busy:busy,ongoing:activity.hasOngoingActivity,synchronousQuestion:synchronous),sessionSequence:session)
        }
    }
}
