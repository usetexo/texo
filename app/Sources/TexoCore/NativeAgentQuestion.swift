import Foundation
import CoreFoundation

/// Finite ordinary-question metadata and permanent transport claims. The
/// original Model and Core remain the business authorities; a write is unknown.
@MainActor public final class NativeAgentQuestion {
    public typealias Scope = NativeAgentConnection.Scope
    public struct Option:Codable,Equatable,Sendable {
        public let label,description:String
        public init(label:String,description:String) {self.label=label;self.description=description}
    }
    public struct Question:Codable,Equatable,Sendable {
        public let id,header,question:String
        public let options:[Option]
        public let multiSelect:Bool
        public init(id:String,header:String,question:String,options:[Option],multiSelect:Bool) {self.id=id;self.header=header;self.question=question;self.options=options;self.multiSelect=multiSelect}
    }
    public struct Offer:Codable,Equatable,Sendable {
        public let questionID,sequence,epoch,delivery:String
        public let questions:[Question]
        public init(questionID:String,sequence:UInt64,epoch:String,delivery:String,questions:[Question]) {self.questionID=questionID;self.sequence=String(sequence);self.epoch=epoch;self.delivery=delivery;self.questions=questions}
        public var valid:Bool {
            token(questionID) && token(epoch) && decimal(sequence) && ["sync","async"].contains(delivery) && !questions.isEmpty && questions.count<=16 && Set(questions.map(\.id)).count==questions.count && questions.allSatisfy {q in
                token(q.id) && text(q.header) && text(q.question,empty:false) && q.id != "Claude 需要终端交互" && q.options.count<=32 && Set(q.options.map(\.label)).count==q.options.count && q.options.allSatisfy {text($0.label,empty:false) && text($0.description)}
            } && (try? JSONEncoder().encode(self).count).map {$0<=65536} == true
        }
    }
    public struct Request:Codable,Equatable,Sendable {
        public let requestID,questionID,sequence,epoch:String
        /// nil means the explicit ordinary-question cancellation, never Stop.
        public let answers:[String:String]?
        public init(requestID:String,questionID:String,sequence:String,epoch:String,answers:[String:String]?) {self.requestID=requestID;self.questionID=questionID;self.sequence=sequence;self.epoch=epoch;self.answers=answers}
        public var valid:Bool {UUID(uuidString:requestID)?.uuidString.lowercased()==requestID && token(questionID) && token(epoch) && decimal(sequence) && (answers.map {!$0.isEmpty && $0.count<=16 && $0.allSatisfy {token($0.key) && text($0.value,empty:false) && !$0.value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty}} ?? true) && (try? JSONEncoder().encode(self).count).map {$0<=65536} == true}
        public func matches(_ offer:Offer)->Bool {valid && offer.valid && questionID==offer.questionID && sequence==offer.sequence && epoch==offer.epoch && (answers.map {Set($0.keys)==Set(offer.questions.map(\.id))} ?? true)}
        private enum CodingKeys:String,CodingKey {case requestID,questionID,sequence,epoch,answers}
        public func encode(to encoder:any Encoder)throws {var v=encoder.container(keyedBy:CodingKeys.self);try v.encode(requestID,forKey:.requestID);try v.encode(questionID,forKey:.questionID);try v.encode(sequence,forKey:.sequence);try v.encode(epoch,forKey:.epoch);try v.encode(answers,forKey:.answers)}
    }
    /// An original business terminal, possibly from another authorized window.
    /// There is deliberately no input UUID, answer text or consumed flag.
    public struct Observation:Codable,Equatable,Sendable {
        public let epoch,sequence,questionID:String
        public let outcome:String
        public let source:String
        public init(epoch:String,sequence:UInt64,questionID:String,outcome:String) {self.epoch=epoch;self.sequence=String(sequence);self.questionID=questionID;self.outcome=outcome;source="original-core-history-v1"}
    }
    public struct Reply:Encodable,Sendable {
        public let state:String,offer:Offer?,access:NativeAgentConnection.Access?,request:Request?,dispatch:String?,observation:Observation?
        public let kind="native-agent-question-control-v1",lifetime="native-process"
        public init(_ state:String,offer:Offer?=nil,access:NativeAgentConnection.Access?=nil,request:Request?=nil,dispatch:String?=nil,observation:Observation?=nil) {self.state=state;self.offer=offer;self.access=access;self.request=request;self.dispatch=dispatch;self.observation=observation}
        private enum CodingKeys:String,CodingKey {case state,offer,access,request,dispatch,observation,kind,lifetime}
        public func encode(to encoder:any Encoder)throws {var v=encoder.container(keyedBy:CodingKeys.self);try v.encode(state,forKey:.state);try v.encode(offer,forKey:.offer);try v.encode(access,forKey:.access);try v.encode(request,forKey:.request);try v.encode(dispatch,forKey:.dispatch);try v.encode(observation,forKey:.observation);try v.encode(kind,forKey:.kind);try v.encode(lifetime,forKey:.lifetime)}
    }
    nonisolated private static func token(_ s:String)->Bool {!s.isEmpty && s.utf8.count<=512 && !s.contains("\0")}
    nonisolated private static func text(_ s:String,empty:Bool=true)->Bool {(empty || !s.isEmpty) && s.utf8.count<=4096 && !s.contains("\0")}
    nonisolated private static func decimal(_ s:String)->Bool {UInt64(s).map {String($0)==s && $0>0 && $0<=9_007_199_254_740_991} ?? false}
    private struct Record {
        let access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target,after:UInt64
        var dispatch="unknown"
        var observation:Observation?
    }
    private var records:[String:Record]=[:]
    private let capacity:Int
    public init(capacity:Int=4096) {self.capacity=capacity}
    private func original(_ scope:Scope,_ access:NativeAgentConnection.Access,_ request:Request)->Record? {
        let a=scope,b=access.scope
        guard scope.valid,a.nativeEpoch==b.nativeEpoch,a.resource==b.resource,a.client==b.client,a.window==b.window,a.source==b.source,a.workspace==b.workspace,request.valid,let r=records[request.requestID],r.access==access,r.request==request else {return nil};return r
    }
    public func cached(scope:Scope,access:NativeAgentConnection.Access,request:Request)->Reply? {guard let r=original(scope,access,request) else {return nil};return .init(r.observation==nil ? r.dispatch:"result",access:access,request:request,dispatch:r.dispatch,observation:r.observation)}
    public func known(_ id:String)->Bool {records[id] != nil}
    public func target(scope:Scope,access:NativeAgentConnection.Access,request:Request)->NativeAgentConnection.Target? {original(scope,access,request)?.target}
    public func baseline(scope:Scope,access:NativeAgentConnection.Access,request:Request)->UInt64? {original(scope,access,request)?.after}
    public func claim(scope:Scope,access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target,after:UInt64,now:Date=Date())->Bool {
        guard request.valid,let required=UInt64(request.sequence),after>=required,scope==access.scope,scope.valid,now.timeIntervalSince1970.isFinite,access.expires>now.timeIntervalSince1970,records[request.requestID]==nil,records.count<capacity else {return false}
        records[request.requestID]=Record(access:access,request:request,target:target,after:after);return true
    }
    public func dispatched(scope:Scope,access:NativeAgentConnection.Access,request:Request,written:Bool) {guard var r=original(scope,access,request) else {return};r.dispatch=written ? "written":"unknown";records[request.requestID]=r}
    public func observe(scope:Scope,access:NativeAgentConnection.Access,request:Request,target:NativeAgentConnection.Target,observation:Observation?)->Reply {
        guard var r=original(scope,access,request),r.target==target else {return .init("unknown")}
        if r.observation==nil,let o=observation,o.source=="original-core-history-v1",o.epoch==request.epoch,o.questionID==request.questionID,UInt64(o.sequence).map({$0>r.after}) == true {r.observation=o;records[request.requestID]=r}
        return cached(scope:scope,access:access,request:request) ?? .init("unknown")
    }
    public struct Page:Sendable {
        public let epoch:String,sequence:UInt64,before:UInt64?
        private let pending:[Offer],outcomes:[Observation],replacements:[String:UInt64]
        public func permits(_ request:Request,offer:Offer)->Bool {epoch==request.epoch && pending.filter {$0.questionID==request.questionID}.count==1 && pending.contains(offer) && request.matches(offer)}
        public func observations(_ request:Request,after:UInt64)->[Observation] {outcomes.filter {$0.questionID==request.questionID && UInt64($0.sequence)!>after}}
        public func replaces(_ request:Request,after:UInt64)->Bool {replacements[request.questionID].map {$0>after} ?? false}
        private enum Invalid:Error {case input}
        private static func uint(_ value:Any?)throws->UInt64 {guard let n=value as? NSNumber,CFGetTypeID(n) != CFBooleanGetTypeID(),!["f","d"].contains(String(cString:n.objCType)),let v=UInt64(n.stringValue),v<=9_007_199_254_740_991 else {throw Invalid.input};return v}
        public static func decode(_ data:Data,expected:RuntimeDraftRead.Origin)throws->Self? {
            guard data.count<=8*1024*1024,let raw=try JSONSerialization.jsonObject(with:data) as? [String:Any],Set(raw.keys).isSubset(of:["res","origin","page","seq"]),raw["res"] as? String=="runtime_read",let originRaw=raw["origin"] as? [String:Any] else {throw Invalid.input}
            let origin=try JSONDecoder().decode(RuntimeDraftRead.Origin.self,from:JSONSerialization.data(withJSONObject:originRaw));guard expected.valid,origin==expected else {throw Invalid.input}
            if raw["page"] is NSNull {return nil}
            guard let page=raw["page"] as? [String:Any],Set(page.keys)==Set(["type","version","epoch","sequence","before","events","state"]),["panel_snapshot","panel_history"].contains(page["type"] as? String ?? ""),try uint(page["version"])==1,let epoch=page["epoch"] as? String,token(epoch),let events=page["events"] as? [[String:Any]],events.count<=100000,let state=page["state"] as? [[String:Any]],state.count<=100000 else {throw Invalid.input}
            let sequence=try uint(page["sequence"]),before=page["before"] is NSNull ? nil:try uint(page["before"])
            guard before.map({$0<=sequence}) ?? true else {throw Invalid.input}
            var last:UInt64?,outcomes:[Observation]=[],replacements:[String:UInt64]=[:],pending:[Offer]=[]
            for event in events {
                let n=try uint(event["seq"]);guard n<=sequence,last.map({n>$0}) ?? true else {throw Invalid.input};last=n
                guard let id=event["request_id"] as? String,token(id) else {continue}
                if event["type"] as? String=="user_input_required" {replacements[id]=n}
                if event["type"] as? String=="user_input_resolved" {
                    if let raw=event["cancelled"], !(raw is NSNull) {guard let n=raw as? NSNumber,CFGetTypeID(n)==CFBooleanGetTypeID() else {throw Invalid.input}}
                    let outcome=event["cancelled"] as? Bool==true ? "cancelled":event["timed_out"] as? Bool==true ? "closed":event["answers"] is [String:Any] ? "answered":"closed"
                    outcomes.append(.init(epoch:epoch,sequence:n,questionID:id,outcome:outcome))
                }
            }
            for event in state where event["type"] as? String=="user_input_required" {
                let n=try uint(event["seq"]);guard n<=sequence else {throw Invalid.input}
                // Unsupported terminal/legacy projections remain unavailable.
                guard event["terminal_interaction"]==nil || event["terminal_interaction"] is NSNull,let id=event["request_id"] as? String,let rows=event["questions"] as? [[String:Any]],event["delivery"]==nil || event["delivery"] is NSNull || event["delivery"] as? String=="async" else {continue}
                var questions:[Question]=[]
                for q in rows {
                    guard let question=q["question"] as? String else {throw Invalid.input}
                    let options=(q["options"] as? [[String:Any]] ?? []).compactMap {o -> Option? in guard let label=o["label"] as? String,!label.isEmpty else {return nil};return .init(label:label,description:o["description"] as? String ?? "")}
                    questions.append(.init(id:q["id"] as? String ?? question,header:q["header"] as? String ?? "Question",question:question,options:options,multiSelect:q["multi_select"] as? Bool ?? false))
                }
                let offer=Offer(questionID:id,sequence:n,epoch:epoch,delivery:event["delivery"] as? String ?? "sync",questions:questions)
                if offer.valid {pending.append(offer)}
            }
            return .init(epoch:epoch,sequence:sequence,before:before,pending:pending,outcomes:outcomes,replacements:replacements)
        }
    }
}
