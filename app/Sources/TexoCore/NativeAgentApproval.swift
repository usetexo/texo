import Foundation
import CoreFoundation

/// Finite metadata and transport records for the original Model's approval.
/// This type never decides trust, opens a connection, or treats a local write
/// as Core consumption. Unknown UUID claims live for the Native process.
@MainActor public final class NativeAgentApproval {
    public typealias Scope = NativeAgentConnection.Scope
    public struct Offer: Codable, Equatable, Sendable {
        public let approvalID, sequence, epoch, name: String
        public let decisions: [String]
        public let requiresTerminal: Bool
        public init(approvalID:String,sequence:UInt64,epoch:String,name:String,decisions:[String],requiresTerminal:Bool) {
            self.approvalID=approvalID;self.sequence=String(sequence);self.epoch=epoch;self.name=name;self.decisions=decisions;self.requiresTerminal=requiresTerminal
        }
        public var valid:Bool {Self.token(approvalID) && Self.token(epoch) && Self.token(name) && Self.decimal(sequence,positive:true) && !decisions.isEmpty && decisions.count<=3 && Set(decisions).count==decisions.count && decisions.allSatisfy { ["allow_once","allow_session","deny"].contains($0) }}
        private static func token(_ s:String)->Bool {!s.isEmpty && s.utf8.count<=512 && !s.contains("\0")}
        private static func decimal(_ s:String,positive:Bool=false)->Bool {UInt64(s).map {String($0)==s && (!positive || $0>0) && $0<=9_007_199_254_740_991} ?? false}
    }
    public struct Request: Codable, Equatable, Sendable {
        public let requestID, approvalID, sequence, epoch, decision:String
        public init(requestID:String,approvalID:String,sequence:String,epoch:String,decision:String) {self.requestID=requestID;self.approvalID=approvalID;self.sequence=sequence;self.epoch=epoch;self.decision=decision}
        public var valid:Bool {UUID(uuidString:requestID)?.uuidString.lowercased()==requestID && !approvalID.isEmpty && approvalID.utf8.count<=512 && !approvalID.contains("\0") && RuntimeDraftRead.token(epoch) && UInt64(sequence).map {String($0)==sequence && $0>0 && $0<=9_007_199_254_740_991} == true && ["allow_once","allow_session","deny"].contains(decision)}
        public func matches(_ offer:Offer)->Bool {valid && offer.valid && offer.approvalID==approvalID && offer.sequence==sequence && offer.epoch==epoch && offer.decisions.contains(decision) && !(offer.name=="workspace_trust" && (decision=="allow_session" || offer.requiresTerminal && decision=="allow_once"))}
    }
    /// An original approval outcome, which may have been produced by another
    /// authorized window. It deliberately has no input UUID/consumed flag.
    public struct Observation:Encodable,Equatable,Sendable {
        public let epoch, sequence, approvalID, outcome:String
        public let decision:String?
        public let message:String?
        public let source="original-core-history-v1"
        public init(epoch:String,sequence:UInt64,approvalID:String,outcome:String,decision:String?=nil,message:String?=nil) {self.epoch=epoch;self.sequence=String(sequence);self.approvalID=approvalID;self.outcome=outcome;self.decision=decision;self.message=message}
        private enum CodingKeys:String,CodingKey {case epoch,sequence,approvalID,outcome,decision,message,source}
        public func encode(to encoder:any Encoder)throws {var v=encoder.container(keyedBy:CodingKeys.self);try v.encode(epoch,forKey:.epoch);try v.encode(sequence,forKey:.sequence);try v.encode(approvalID,forKey:.approvalID);try v.encode(outcome,forKey:.outcome);try v.encode(decision,forKey:.decision);try v.encode(message,forKey:.message);try v.encode(source,forKey:.source)}
    }
    public struct Reply:Encodable,Sendable {
        public let state:String
        public let offer:Offer?
        public let access:NativeAgentConnection.Access?
        public let request:Request?
        public let dispatch:String?
        public let observation:Observation?
        public let kind="native-agent-approval-control-v1",lifetime="native-process"
        public init(_ state:String,offer:Offer?=nil,access:NativeAgentConnection.Access?=nil,request:Request?=nil,dispatch:String?=nil,observation:Observation?=nil) {self.state=state;self.offer=offer;self.access=access;self.request=request;self.dispatch=dispatch;self.observation=observation}
        private enum CodingKeys:String,CodingKey {case state,offer,access,request,dispatch,observation,kind,lifetime}
        public func encode(to encoder:any Encoder)throws {var v=encoder.container(keyedBy:CodingKeys.self);try v.encode(state,forKey:.state);try v.encode(offer,forKey:.offer);try v.encode(access,forKey:.access);try v.encode(request,forKey:.request);try v.encode(dispatch,forKey:.dispatch);try v.encode(observation,forKey:.observation);try v.encode(kind,forKey:.kind);try v.encode(lifetime,forKey:.lifetime)}
    }
    private struct Record {
        let access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target,after:UInt64
        var dispatch:String="unknown"
        var observation:Observation?
    }
    private var records:[String:Record]=[:]
    private let capacity:Int
    public init(capacity:Int=4096) {self.capacity=capacity}
    private func owner(_ a:Scope,_ b:Scope)->Bool {a.nativeEpoch==b.nativeEpoch && a.resource==b.resource && a.client==b.client && a.window==b.window && a.source==b.source && a.workspace==b.workspace}
    private func original(_ scope:Scope,_ access:NativeAgentConnection.Access,_ request:Request)->Record? {
        guard scope.valid,owner(scope,access.scope),request.valid,let r=records[request.requestID],r.access==access,r.request==request else {return nil};return r
    }
    /// Absence never grants replay or reconstructs a claim. All accepted UUIDs,
    /// including unknown ones, remain until this Native owner is destroyed.
    public func cached(scope:Scope,access:NativeAgentConnection.Access,request:Request)->Reply? {
        guard let r=original(scope,access,request) else {return nil}
        return .init(r.observation==nil ? r.dispatch:"result",access:r.access,request:r.request,dispatch:r.dispatch,observation:r.observation)
    }
    public func known(_ requestID:String)->Bool {records[requestID] != nil}
    public func target(scope:Scope,access:NativeAgentConnection.Access,request:Request)->NativeAgentConnection.Target? {original(scope,access,request)?.target}
    public func baseline(scope:Scope,access:NativeAgentConnection.Access,request:Request)->UInt64? {original(scope,access,request)?.after}
    /// Called only after the owning service validates the real HMAC access,
    /// current Core state and Model/connection. No suspension follows this claim.
    public func claim(scope:Scope,access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target,after:UInt64?=nil,now:Date=Date())->Bool {
        guard request.valid,let required=UInt64(request.sequence),let baseline=after ?? UInt64(request.sequence),baseline>=required,scope==access.scope,scope.valid,now.timeIntervalSince1970.isFinite,access.expires>now.timeIntervalSince1970,records[request.requestID]==nil,records.count<capacity else {return false}
        records[request.requestID]=Record(access:access,request:request,target:target,after:baseline);return true
    }
    public func dispatched(scope:Scope,access:NativeAgentConnection.Access,request:Request,written:Bool) {
        guard var r=original(scope,access,request) else {return};r.dispatch=written ? "written":"unknown";records[request.requestID]=r
    }
    public func observe(scope:Scope,access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target,observation:Observation?)->Reply {
        guard var r=original(scope,access,request),r.target==target else {return .init("unknown")}
        if r.observation==nil,let observation,observation.epoch==request.epoch,observation.approvalID==request.approvalID,UInt64(observation.sequence).map({$0>r.after}) == true {
            r.observation=observation;records[request.requestID]=r
        }
        return cached(scope:scope,access:access,request:request) ?? .init("unknown")
    }
    public struct Page:Sendable {
        public let epoch:String
        public let sequence:UInt64
        public let before:UInt64?
        private let pending:[Offer]
        private let outcomes:[Observation]
        public func permits(_ request:Request)->Bool {pending.filter {$0.approvalID==request.approvalID}.count==1 && pending.contains(where:{request.matches($0)})}
        public func observation(_ request:Request,after minimum:UInt64?=nil)->Observation? {
            guard epoch==request.epoch,let required=UInt64(request.sequence) else {return nil};let after=max(required,minimum ?? required)
            let matches=outcomes.filter {$0.approvalID==request.approvalID && UInt64($0.sequence)!>after}
            let resolved=matches.filter {$0.outcome=="resolved"};if resolved.count==1 {return resolved[0]};if !resolved.isEmpty{return nil}
            // A scoped failure cannot prove an independently sent cancellation.
            let failures=matches.filter {$0.outcome=="failed"};return request.decision=="allow_once" && failures.count==1 ? failures[0]:nil
        }
        private enum Invalid:Error {case input}
        private static func uint(_ value:Any?)throws->UInt64 {guard let n=value as? NSNumber,CFGetTypeID(n) != CFBooleanGetTypeID(),!["f","d"].contains(String(cString:n.objCType)),let v=UInt64(n.stringValue) else {throw Invalid.input};return v}
        public static func decode(_ data:Data,expected:RuntimeDraftRead.Origin)throws->Self? {
            guard data.count<=8*1024*1024,let raw=try JSONSerialization.jsonObject(with:data) as? [String:Any],Set(raw.keys).isSubset(of:["res","origin","page","seq"]),raw["res"] as? String=="runtime_read",let originRaw=raw["origin"] as? [String:Any] else {throw Invalid.input}
            let origin=try JSONDecoder().decode(RuntimeDraftRead.Origin.self,from:JSONSerialization.data(withJSONObject:originRaw));guard expected.valid,origin==expected else {throw Invalid.input}
            if raw["page"] is NSNull{return nil}
            guard let page=raw["page"] as? [String:Any],Set(page.keys)==Set(["type","version","epoch","sequence","before","events","state"]),["panel_snapshot","panel_history"].contains(page["type"] as? String ?? ""),try uint(page["version"])==1,let epoch=page["epoch"] as? String,RuntimeDraftRead.token(epoch),let events=page["events"] as? [[String:Any]],events.count<=100000,let state=page["state"] as? [[String:Any]],state.count<=100000 else {throw Invalid.input}
            let sequence=try uint(page["sequence"]),before=page["before"] is NSNull ? nil:try uint(page["before"])
            guard before.map({$0<=sequence}) ?? true else {throw Invalid.input}
            var last:UInt64?,outcomes:[Observation]=[],pending:[Offer]=[]
            for event in events {
                let n=try uint(event["seq"]);guard n<=sequence,last.map({n>$0}) ?? true else {throw Invalid.input};last=n
                guard let id=event["approval_id"] as? String,!id.isEmpty,id.utf8.count<=512 else {continue}
                if event["type"] as? String=="approval_resolved",let decision=event["decision"] as? String,["allow_once","allow_session","deny"].contains(decision) {outcomes.append(.init(epoch:epoch,sequence:n,approvalID:id,outcome:"resolved",decision:decision))}
                if event["type"] as? String=="protocol_error",event["operation"] as? String=="workspace_trust" {outcomes.append(.init(epoch:epoch,sequence:n,approvalID:id,outcome:"failed",message:String((event["message"] as? String ?? "").prefix(2000))))}
            }
            let onceOnly=state.contains {($0["type"] as? String)=="session_started" && ($0["capabilities"] as? [String])?.contains("approval_once_only")==true}
            for event in state where event["type"] as? String=="approval_required" {
                let n=try uint(event["seq"]);guard n<=sequence,let id=event["approval_id"] as? String,let name=event["name"] as? String else {throw Invalid.input}
                let decisions=event["allowed_decisions"] as? [String] ?? (onceOnly ? ["allow_once","deny"]:["allow_once","allow_session","deny"])
                pending.append(.init(approvalID:id,sequence:n,epoch:epoch,name:name,decisions:decisions,requiresTerminal:event["requires_terminal"] as? Bool ?? false))
            }
            return .init(epoch:epoch,sequence:sequence,before:before,pending:pending,outcomes:outcomes)
        }
    }
}
