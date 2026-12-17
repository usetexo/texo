import CryptoKit
import Foundation

/// One process-local edit slot per document. This is neither a durable journal
/// nor a runtime/input capability. Unknown receipts are never expired.
@MainActor
public final class AgentDraftEdits {
    public struct Scope: Codable, Equatable, Sendable {
        public let nativeEpoch, resource, client, window, document, source, workspace: String
        public init(nativeEpoch:String,resource:String,client:String,window:String,document:String,source:String,workspace:String) {
            self.nativeEpoch=nativeEpoch;self.resource=resource;self.client=client;self.window=window
            self.document=document;self.source=source;self.workspace=workspace
        }
        fileprivate var documentKey: String { [nativeEpoch,resource,client,window,document].joined(separator:"\0") }
        fileprivate func sameAuthority(_ other:Self) -> Bool {
            nativeEpoch==other.nativeEpoch && resource==other.resource && client==other.client &&
            window==other.window && source==other.source && workspace==other.workspace
        }
    }
    /// Only the same Model supplies identity. It never travels over IPC.
    public struct Target: Equatable, Sendable {
        public let nativeID, cacheRevision, identity: String
        public let created: UInt64
        public init(nativeID:String,created:UInt64,cacheRevision:String,identity:String) {
            self.nativeID=nativeID;self.created=created;self.cacheRevision=cacheRevision;self.identity=identity
        }
    }
    public struct Value: Codable, Equatable, Sendable {
        public let storeEpoch, version, text: String
        fileprivate init(_ value:AgentTextDraftStore.Value) {
            storeEpoch=value.storeEpoch;version=String(value.version);text=value.text
        }
    }
    public struct Ticket: Codable, Equatable, Sendable {
        public let format: Int
        public let requestID, sequence: String
        public let scope: Scope
        public let nativeID, cacheRevision: String
        public let created: UInt64
        public let storeEpoch, baseVersion: String
        public let expires: Double
    }
    public struct Receipt: Codable, Equatable, Sendable {
        public let ticket: Ticket
        public let outcome: String
        public let value: Value
        public let proposedHash: String?
        public let digest: String
        private enum CodingKeys:String,CodingKey {case ticket,outcome,value,proposedHash,digest}
        public func encode(to encoder:any Encoder) throws {
            var values=encoder.container(keyedBy:CodingKeys.self)
            try values.encode(ticket,forKey:.ticket);try values.encode(outcome,forKey:.outcome)
            try values.encode(value,forKey:.value);try values.encode(proposedHash,forKey:.proposedHash);try values.encode(digest,forKey:.digest)
        }
    }
    public struct Reply: Encodable, Sendable {
        public let state: String
        public let value: Value?
        public let ticket: Ticket?
        public let receipt: Receipt?
        public let lifetime = "native-process"
        fileprivate init(_ state:String,value:Value?=nil,ticket:Ticket?=nil,receipt:Receipt?=nil) {
            self.state=state;self.value=value;self.ticket=ticket;self.receipt=receipt
        }
        private enum CodingKeys:String,CodingKey {case state,value,ticket,receipt,lifetime}
        public func encode(to encoder:any Encoder) throws {
            var values=encoder.container(keyedBy:CodingKeys.self)
            try values.encode(state,forKey:.state);try values.encode(lifetime,forKey:.lifetime)
            try values.encode(value,forKey:.value);try values.encode(ticket,forKey:.ticket);try values.encode(receipt,forKey:.receipt)
        }
    }
    private struct Issued {
        let ticket: Ticket
        let target: Target
        let base: AgentTextDraftStore.Value
    }
    private struct Document {
        let scope: Scope
        var lastIssued: UInt64=0
        var retiredThrough: UInt64=0
        var current: Issued?
        var receipt: Receipt?
        var inProgress=false
    }
    private let store: AgentTextDraftStore
    private let maxDocuments, maxRetiredDocuments, maxTextBytes: Int
    private var documents: [String:Document]=[:]
    private var retiredDocuments=Set<String>()
    public init(store:AgentTextDraftStore,maxDocuments:Int=128,maxRetiredDocuments:Int=4096,maxTextBytes:Int=65536) {
        self.store=store;self.maxDocuments=maxDocuments;self.maxRetiredDocuments=maxRetiredDocuments;self.maxTextBytes=maxTextBytes
    }
    private func hash(_ text:String) -> String {
        SHA256.hash(data:Data(text.utf8)).map {String(format:"%02x",$0)}.joined()
    }
    private func receipt(_ issued:Issued,outcome:String,value:Value,proposedHash:String?) -> Receipt {
        let t=issued.ticket,s=t.scope
        let fields:[String]=[String(t.format),t.requestID,t.sequence,s.nativeEpoch,s.resource,s.client,s.window,s.document,
            s.source,s.workspace,t.nativeID,t.cacheRevision,String(t.created),t.storeEpoch,t.baseVersion,
            String(t.expires.bitPattern),outcome,value.storeEpoch,value.version,value.text,
            proposedHash.map {"value:"+$0} ?? "none"]
        let proof=RuntimeDraftRead.lengthPrefixed(fields)
        let digest=hash(proof)
        return Receipt(ticket:issued.ticket,outcome:outcome,value:value,proposedHash:proposedHash,digest:digest)
    }
    private func retired(_ ticket:Ticket,_ scope:Scope) -> Reply? {
        guard scope.sameAuthority(ticket.scope) else {return Reply(scope.nativeEpoch==ticket.scope.nativeEpoch ? "unavailable":"owner-changed")}
        let key=ticket.scope.documentKey
        if retiredDocuments.contains(key) {return Reply("retired")}
        guard let sequence=UInt64(ticket.sequence),String(sequence)==ticket.sequence,sequence>0 else {return Reply("rejected")}
        if let doc=documents[key],sequence<=doc.retiredThrough {return Reply("retired")}
        return nil
    }
    public func read(scope:Scope,target:Target,now:Date=Date()) -> Reply {
        guard now.timeIntervalSince1970.isFinite else {return Reply("rejected")}
        let key=scope.documentKey
        guard !retiredDocuments.contains(key) else {return Reply("retired")}
        // A new authorized Root document fences old unused tickets in this
        // window. Unconfirmed results remain queryable, never TTL-collected.
        let old=documents.filter {$0.key != key && $0.value.scope.nativeEpoch==scope.nativeEpoch &&
            $0.value.scope.resource==scope.resource && $0.value.scope.client==scope.client &&
            $0.value.scope.window==scope.window && $0.value.receipt==nil && !$0.value.inProgress}.map(\.key)
        guard retiredDocuments.count+old.count<=maxRetiredDocuments else {return Reply("capacity")}
        for previous in old {retiredDocuments.insert(previous);documents.removeValue(forKey:previous)}
        if documents[key]==nil {
            guard documents.count<maxDocuments else {return Reply("capacity")}
            documents[key]=Document(scope:scope)
        }
        var doc=documents[key]!
        if doc.inProgress {return Reply("blocked")}
        if let pending=doc.receipt {
            guard pending.ticket.scope==scope,pending.ticket.nativeID==target.nativeID,
                  pending.ticket.created==target.created else {return Reply("blocked")}
            return Reply("unconfirmed",receipt:pending)
        }
        let current=store.value(for:target.identity)
        guard current.text.utf8.count<=maxTextBytes else {return Reply("too-large")}
        if let issued=doc.current,issued.target != target || issued.ticket.scope != scope ||
            issued.ticket.expires<=now.timeIntervalSince1970 || issued.base != current {
            doc.retiredThrough=doc.lastIssued;doc.current=nil
        }
        if doc.current==nil {
            guard doc.lastIssued<UInt64.max else {return Reply("exhausted")}
            doc.lastIssued+=1
            let ticket=Ticket(format:1,requestID:UUID().uuidString.lowercased(),sequence:String(doc.lastIssued),scope:scope,
                nativeID:target.nativeID,cacheRevision:target.cacheRevision,created:target.created,
                storeEpoch:current.storeEpoch,baseVersion:String(current.version),expires:now.addingTimeInterval(120).timeIntervalSince1970)
            doc.current=Issued(ticket:ticket,target:target,base:current)
        }
        documents[key]=doc
        return Reply("available",value:Value(current),ticket:doc.current!.ticket)
    }
    public func set(scope:Scope,ticket:Ticket,text:String,currentTarget:Target?,now:Date=Date()) -> Reply {
        if let result=retired(ticket,scope) {return result}
        guard scope==ticket.scope,let doc=documents[scope.documentKey],let issued=doc.current,issued.ticket==ticket else {return Reply("rejected")}
        guard !doc.inProgress else {return Reply("unknown")}
        let proposed=hash(text)
        if let old=doc.receipt {
            return old.proposedHash==proposed ? Reply("result",receipt:old):Reply("rejected")
        }
        guard text.utf8.count<=maxTextBytes,currentTarget==issued.target,ticket.expires>now.timeIntervalSince1970 else {return Reply("rejected")}
        guard store.value(for:issued.target.identity).text.utf8.count<=maxTextBytes else {return Reply("too-large")}
        documents[scope.documentKey]!.inProgress=true
        let mutation=store.set(text,for:issued.target.identity,matching:issued.base)
        let outcome:String
        switch mutation {case .applied,.unchanged:outcome="memory-applied";case .conflict:outcome="conflict";case .exhausted:outcome="exhausted"}
        let result=receipt(issued,outcome:outcome,value:Value(mutation.value),proposedHash:proposed)
        documents[scope.documentKey]!.receipt=result
        documents[scope.documentKey]!.inProgress=false
        return Reply("result",receipt:result)
    }
    public func query(scope:Scope,ticket:Ticket) -> Reply {
        if let result=retired(ticket,scope) {return result}
        guard let doc=documents[ticket.scope.documentKey],let issued=doc.current,issued.ticket==ticket else {return Reply("unknown")}
        guard !doc.inProgress else {return Reply("unknown")}
        if let result=doc.receipt {return Reply("result",receipt:result)}
        return Reply("result",receipt:receipt(issued,outcome:"unapplied",value:Value(issued.base),proposedHash:nil))
    }
    public func ack(scope:Scope,ticket:Ticket,digest:String) -> Reply {
        if let result=retired(ticket,scope) {return result}
        let key=ticket.scope.documentKey
        guard var doc=documents[key],let issued=doc.current,issued.ticket==ticket else {return Reply("unknown")}
        guard !doc.inProgress else {return Reply("unknown")}
        let original=doc.receipt ?? receipt(issued,outcome:"unapplied",value:Value(issued.base),proposedHash:nil)
        guard original.digest==digest else {return Reply("rejected")}
        doc.retiredThrough=doc.lastIssued;doc.current=nil;doc.receipt=nil;documents[key]=doc
        return Reply("retired")
    }
}
