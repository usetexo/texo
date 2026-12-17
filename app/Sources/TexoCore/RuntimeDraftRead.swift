import CoreFoundation
import CryptoKit
import Foundation

/// Value-only decoding for the original broker's read endpoints. These values
/// neither attach a host nor authorize input. Layout identity is kept separate.
public enum RuntimeDraftRead {
    public enum Failure: Error { case invalid, tooLarge }
    public static func equal(_ a:String,_ b:String)->Bool { a.utf8.elementsEqual(b.utf8) }
    public static func hash(_ text:String)->String { hash(Data(text.utf8)) }
    public static func hash(_ data:Data)->String { SHA256.hash(data:data).map {String(format:"%02x",$0)}.joined() }
    public static func lengthPrefixed(_ parts:[String])->String {
        var out=""
        for part in parts {
            out.append(String(part.utf8.count))
            out.append(":")
            out.append(part)
        }
        return out
    }
    public static func lengthPrefixedHash(_ parts:[String])->String { hash(lengthPrefixed(parts)) }
    public static func token(_ text:String)->Bool { !text.isEmpty && text.utf8.count<=256 && !text.contains("\0") }
    /// An intentionally finite read protocol. No generic broker request or
    /// transport constructor is exposed by the Native handoff adapter.
    public enum Request: Sendable {
        case sessions
        case history(origin:Origin,epoch:String?,before:UInt64? = nil)
        case proofFeatures
        case proof(origin:Origin,query:ProofQuery)
        public func encoded(sequence:UInt64)throws->Data {
            guard sequence>0 else {throw Failure.invalid}
            var value:[String:Any]=["seq":sequence]
            switch self {
            case .sessions:value["req"]="runtime_sessions"
            case .proofFeatures:value["req"]="hello"
            case let .proof(origin,query):
                guard origin.valid,origin.kind=="agent_stream",query.valid else {throw Failure.invalid}
                value["req"]="read_runtime_draft_proof";value["origin"]=try JSONSerialization.jsonObject(with:JSONEncoder().encode(origin));value["query"]=query.object
            case let .history(origin,epoch,before):
                guard origin.valid,origin.kind=="agent_stream",epoch.map(RuntimeDraftRead.token) ?? true else {throw Failure.invalid}
                value["req"]="read_runtime";value["origin"]=try JSONSerialization.jsonObject(with:JSONEncoder().encode(origin))
                if let epoch {value["epoch"]=epoch}
                if let before {value["before"]=before}
            }
            return try JSONSerialization.data(withJSONObject:value)+Data([10])
        }
    }
    public struct Source: Codable, Equatable, Sendable {
        public let `protocol`:Int
        public let resource,root,incarnation:String
        public init(protocol:Int=1,resource:String,root:String,incarnation:String) {
            self.protocol=`protocol`;self.resource=resource;self.root=root;self.incarnation=incarnation
        }
        public var valid:Bool { self.protocol==1 && [resource,root,incarnation].allSatisfy(RuntimeDraftRead.token) }
        public static func ==(a:Self,b:Self)->Bool { a.protocol==b.protocol && equal(a.resource,b.resource) && equal(a.root,b.root) && equal(a.incarnation,b.incarnation) }
    }
    public struct Origin: Codable, Equatable, Sendable {
        public let `protocol`:Int
        public let machine:String
        public let source:Source
        public let session:String
        public let created:UInt64
        public let kind:String
        public init(protocol:Int=1,machine:String,source:Source,session:String,created:UInt64,kind:String) {
            self.protocol=`protocol`;self.machine=machine;self.source=source;self.session=session;self.created=created;self.kind=kind
        }
        public var valid:Bool { self.protocol==1 && source.valid && [machine,session,kind].allSatisfy(RuntimeDraftRead.token) }
        public static func ==(a:Self,b:Self)->Bool { a.protocol==b.protocol && a.source==b.source && a.created==b.created && equal(a.machine,b.machine) && equal(a.session,b.session) && equal(a.kind,b.kind) }
    }
    public struct Attach: Codable, Equatable, Sendable {
        public let `protocol`:Int
        public let machine:String
        public let source:Source
        public let session:String
        public let created:UInt64
        public let kind,host:String
        public init(protocol:Int=1,machine:String,source:Source,session:String,created:UInt64,kind:String,host:String) {
            self.protocol=`protocol`;self.machine=machine;self.source=source;self.session=session;self.created=created;self.kind=kind;self.host=host
        }
        public var origin:Origin { .init(protocol:self.protocol,machine:machine,source:source,session:session,created:created,kind:kind) }
        public var valid:Bool { origin.valid && kind=="agent_stream" && token(host) && created<=9_007_199_254_740_991 }
        public static func ==(a:Self,b:Self)->Bool { a.origin==b.origin && equal(a.host,b.host) }
    }
    public struct Entry: Equatable, Sendable {
        public let session,kind:String
        public let created:UInt64
        public let archived:Bool
        public let host:String?
        public init(session:String,created:UInt64,kind:String,archived:Bool,host:String?) { self.session=session;self.created=created;self.kind=kind;self.archived=archived;self.host=host }
    }
    public struct Snapshot: Equatable, Sendable {
        public let source:Source
        public let sessions:[Entry]
        public init(source:Source,sessions:[Entry]) { self.source=source;self.sessions=sessions }
        public func admits(_ target:Attach)->Bool {
            guard target.valid,source==target.source else {return false}
            let rows=sessions.filter {equal($0.session,target.session)}
            guard rows.count==1,let row=rows.first,!row.archived,row.created==target.created,equal(row.kind,target.kind),let host=row.host else {return false}
            return equal(host,target.host)
        }
    }
    public struct Baseline: Codable, Equatable, Sendable {
        public let epoch:String
        public let sequence:String
        public init(epoch:String,sequence:UInt64) { self.epoch=epoch;self.sequence=String(sequence) }
    }
    public struct Proof: Encodable, Equatable, Sendable {
        public let epoch,sequence,requestID,textHash:String
        fileprivate init(epoch:String,sequence:UInt64,requestID:String,textHash:String) { self.epoch=epoch;self.sequence=String(sequence);self.requestID=requestID;self.textHash=textHash }
    }
    /// This finite query carries no draft body and cannot send or attach.
    public enum ProofQuery: Equatable, Sendable {
        case baseline
        case consumed(baseline:Baseline,requestID:String,textHash:String)
        fileprivate var valid:Bool {
            switch self {
            case .baseline:return true
            case let .consumed(base,id,hash):
                return token(base.epoch) && UInt64(base.sequence).map {String($0)==base.sequence} == true && !id.isEmpty && id.utf8.count<=64 && id.utf8.allSatisfy {(48...57).contains($0)||(65...90).contains($0)||(97...122).contains($0)||$0==45||$0==95} && hash.utf8.count==64 && hash.utf8.allSatisfy {(48...57).contains($0)||(97...102).contains($0)}
            }
        }
        fileprivate var object:[String:Any] {
            switch self {
            case .baseline:return ["kind":"baseline"]
            case let .consumed(base,id,hash):return ["kind":"consumed","baseline":["epoch":base.epoch,"sequence":base.sequence],"request_id":id,"text_hash":hash]
            }
        }
    }
    public struct ProofRead: Equatable, Sendable {
        public let origin:Origin
        public let baseline:Baseline?
        public let proof:Proof?
        fileprivate init(origin:Origin,baseline:Baseline?,proof:Proof?) {self.origin=origin;self.baseline=baseline;self.proof=proof}
    }
    public struct History: Equatable, Sendable {
        public let origin:Origin
        public let baseline:Baseline
        private let messages:[Message]
        private struct Message:Equatable,Sendable {let sequence:UInt64;let requestID:String?;let text:String?;let plain:Bool}
        private init(origin:Origin,epoch:String,sequence:UInt64,messages:[Message]) { self.origin=origin;baseline = .init(epoch:epoch,sequence:sequence);self.messages=messages }
        /// Only original Core page `events` are considered. Renderer snapshots,
        /// state-only observations and local echoes never enter this accessor.
        public func proof(after original:Baseline,requestID:String,textHash:String)->Proof? {
            guard equal(baseline.epoch,original.epoch),let minimum=UInt64(original.sequence),String(minimum)==original.sequence,
                  let current=UInt64(baseline.sequence),current>=minimum else {return nil}
            let found=messages.filter {$0.requestID.map {equal($0,requestID)} == true}
            guard found.count==1,let event=found.first,event.sequence>minimum,event.sequence<=current,event.plain,
                  let text=event.text,hash(text)==textHash else {return nil}
            return .init(epoch:baseline.epoch,sequence:event.sequence,requestID:requestID,textHash:textHash)
        }
        fileprivate static func decode(_ raw:Any,origin:Origin,maxEvents:Int)throws->Self {
            let page=try object(raw,required:["type","version","epoch","sequence","before","events","state"])
            guard ["panel_snapshot","panel_history"].contains(page["type"] as? String ?? ""),try uint(page["version"])==1,
                  let epoch=page["epoch"] as? String,token(epoch),let events=page["events"] as? [Any],events.count<=maxEvents,
                  let state=page["state"] as? [Any],state.count<=maxEvents else {throw Failure.invalid}
            let sequence=try uint(page["sequence"])
            if !(page["before"] is NSNull) {guard try uint(page["before"])<=sequence else {throw Failure.invalid}}
            var messages:[Message]=[],last:UInt64?
            for raw in events {
                guard let event=raw as? [String:Any],let type=event["type"] as? String,token(type) else {throw Failure.invalid}
                let number=try uint(event["seq"])
                guard number<=sequence,last.map({number>$0}) ?? true else {throw Failure.invalid};last=number
                guard type=="user_message" else {continue}
                let plain=["images","files","attachments"].allSatisfy {key in event[key]==nil || (event[key] as? [Any])?.isEmpty == true}
                messages.append(.init(sequence:number,requestID:event["request_id"] as? String,text:event["text"] as? String,plain:plain))
            }
            return .init(origin:origin,epoch:epoch,sequence:sequence,messages:messages)
        }
    }
    private static func object(_ raw:Any?,required:Set<String>,optional:Set<String>=[])throws->[String:Any] {
        guard let value=raw as? [String:Any],required.isSubset(of:Set(value.keys)),Set(value.keys).isSubset(of:required.union(optional)) else {throw Failure.invalid}
        return value
    }
    private static func uint(_ raw:Any?)throws->UInt64 {
        guard let value=raw as? NSNumber,CFGetTypeID(value) != CFBooleanGetTypeID(),
              !["f","d"].contains(String(cString:value.objCType)),let result=UInt64(value.stringValue) else {throw Failure.invalid}
        return result
    }
    private static func source(_ raw:Any?)throws->Source {
        let value=try object(raw,required:["protocol","resource","root","incarnation"])
        guard try uint(value["protocol"])==1,let resource=value["resource"] as? String,let root=value["root"] as? String,let incarnation=value["incarnation"] as? String else {throw Failure.invalid}
        let source=Source(resource:resource,root:root,incarnation:incarnation);guard source.valid else {throw Failure.invalid};return source
    }
    private static func origin(_ raw:Any?)throws->Origin {
        let value=try object(raw,required:["protocol","machine","source","session","created","kind"])
        guard try uint(value["protocol"])==1,let machine=value["machine"] as? String,let session=value["session"] as? String,let kind=value["kind"] as? String else {throw Failure.invalid}
        let origin=Origin(machine:machine,source:try source(value["source"]),session:session,created:try uint(value["created"]),kind:kind);guard origin.valid else {throw Failure.invalid};return origin
    }
    private static func json(_ data:Data,maxBytes:Int)throws->[String:Any] {
        guard data.count<=maxBytes else {throw Failure.tooLarge}
        guard let value=try JSONSerialization.jsonObject(with:data) as? [String:Any] else {throw Failure.invalid};return value
    }
    public static func decodeSnapshot(_ data:Data,maxBytes:Int=8*1024*1024,maxSessions:Int=100000)throws->Snapshot {
        let raw=try object(json(data,maxBytes:maxBytes),required:["res","protocol","resource","root","incarnation","sessions"],optional:["seq"])
        guard raw["res"] as? String=="runtime_sessions",let values=raw["sessions"] as? [Any],values.count<=maxSessions else {throw Failure.invalid}
        if let seq=raw["seq"] {_ = try uint(seq)}
        let source=try source(["protocol":raw["protocol"]!,"resource":raw["resource"]!,"root":raw["root"]!,"incarnation":raw["incarnation"]!])
        let rows=try values.map {raw -> Entry in
            let value=try object(raw,required:["session","created","kind","archived"],optional:["host"])
            guard let session=value["session"] as? String,token(session),let kind=value["kind"] as? String,token(kind),
                  let archived=value["archived"] as? NSNumber,CFGetTypeID(archived)==CFBooleanGetTypeID() else {throw Failure.invalid}
            let host=value["host"] as? String
            if value["host"] != nil {guard let host,token(host) else {throw Failure.invalid}}
            return .init(session:session,created:try uint(value["created"]),kind:kind,archived:archived.boolValue,host:host)
        }
        return .init(source:source,sessions:rows)
    }
    public static func decodeHistory(_ data:Data,expected:Origin,maxBytes:Int=8*1024*1024,maxEvents:Int=100000)throws->History? {
        let raw=try object(json(data,maxBytes:maxBytes),required:["res","origin","page"],optional:["seq"])
        guard raw["res"] as? String=="runtime_read",try origin(raw["origin"])==expected else {throw Failure.invalid}
        if let seq=raw["seq"] {_ = try uint(seq)}
        if raw["page"] is NSNull {return nil}
        return try .decode(raw["page"]!,origin:expected,maxEvents:maxEvents)
    }
    public static func decodeProofFeature(_ data:Data,maxBytes:Int=16384)throws->Bool {
        let raw=try object(json(data,maxBytes:maxBytes),required:["res","build","pid"],optional:["seq","exe","features"])
        guard raw["res"] as? String=="hello",let build=raw["build"] as? String,token(build),try uint(raw["pid"])<=UInt64(UInt32.max) else {throw Failure.invalid}
        if let seq=raw["seq"] {_ = try uint(seq)}
        if let exe=raw["exe"],!(exe is NSNull) {guard let exe=exe as? String,exe.utf8.count<=4096 else {throw Failure.invalid}}
        guard raw["features"] != nil else {return false}
        guard let features=raw["features"] as? [String],features.count<=256,features.allSatisfy(token) else {throw Failure.invalid}
        return features.contains("runtime_draft_proof")
    }
    /// Decode only the scalar original-journal response. A supplied positive
    /// proof must match this exact query, original epoch, and bounded sequence.
    public static func decodeProof(_ data:Data,expected:Origin,query:ProofQuery,maxBytes:Int=16384)throws->ProofRead {
        guard query.valid else {throw Failure.invalid}
        let raw=try object(json(data,maxBytes:maxBytes),required:["res","origin","baseline","proof"],optional:["seq"])
        guard raw["res"] as? String=="runtime_draft_proof",try origin(raw["origin"])==expected else {throw Failure.invalid}
        if let seq=raw["seq"] {_ = try uint(seq)}
        if raw["baseline"] is NSNull {guard raw["proof"] is NSNull else {throw Failure.invalid};return .init(origin:expected,baseline:nil,proof:nil)}
        let base=try object(raw["baseline"],required:["epoch","sequence"])
        guard let epoch=base["epoch"] as? String,token(epoch),let sequence=base["sequence"] as? String,let current=UInt64(sequence),String(current)==sequence else {throw Failure.invalid}
        let baseline=Baseline(epoch:epoch,sequence:current)
        if raw["proof"] is NSNull {return .init(origin:expected,baseline:baseline,proof:nil)}
        guard case let .consumed(original,id,hash)=query,let after=UInt64(original.sequence),equal(epoch,original.epoch),current>=after else {throw Failure.invalid}
        let proof=try object(raw["proof"],required:["epoch","sequence","request_id","text_hash"])
        guard let eventEpoch=proof["epoch"] as? String,equal(eventEpoch,epoch),let sequence=proof["sequence"] as? String,let event=UInt64(sequence),String(event)==sequence,event>after,event<=current,
              let requestID=proof["request_id"] as? String,equal(requestID,id),let textHash=proof["text_hash"] as? String,equal(textHash,hash) else {throw Failure.invalid}
        return .init(origin:expected,baseline:baseline,proof:.init(epoch:epoch,sequence:event,requestID:id,textHash:hash))
    }
}
