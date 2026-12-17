import Foundation

/// Finite process-local claims over the one Composer store. No method sends
/// input, restores a runtime, initializes history, or persists a receipt.
@MainActor public final class AgentDraftHandoff {
    public struct Scope: Codable, Equatable, Sendable {
        public let nativeEpoch,resource,client,window,document,source,workspace:String
        public init(nativeEpoch:String,resource:String,client:String,window:String,document:String,source:String,workspace:String) {
            self.nativeEpoch=nativeEpoch;self.resource=resource;self.client=client;self.window=window;self.document=document;self.source=source;self.workspace=workspace
        }
        public var valid:Bool {
            [nativeEpoch,client,document].allSatisfy {UUID(uuidString:$0) != nil} && RuntimeDraftRead.token(resource) &&
            !window.isEmpty && window.utf8.count<=128 && !window.contains("\0") && !source.isEmpty && source.utf8.count<=2048 && !source.contains("\0") && RuntimeDraftRead.token(workspace)
        }
        fileprivate var documentKey:String { AgentDraftHandoff.fingerprint([nativeEpoch,resource,client,window,document]) }
        fileprivate func sameOwner(_ b:Self)->Bool {
            AgentDraftHandoff.fingerprint([nativeEpoch,resource,client,window]) == AgentDraftHandoff.fingerprint([b.nativeEpoch,b.resource,b.client,b.window])
        }
        fileprivate func sameAuthority(_ b:Self)->Bool {
            AgentDraftHandoff.fingerprint([nativeEpoch,resource,client,window,source,workspace]) == AgentDraftHandoff.fingerprint([b.nativeEpoch,b.resource,b.client,b.window,b.source,b.workspace])
        }
    }
    /// Only the live, resolved same-Model adapter supplies these private values.
    /// Neither the draft key nor native/core object tokens are encoded in IPC.
    public struct Target: Equatable, Sendable {
        public let nativeID:String
        public let created:UInt64
        public let identity,resolutionToken,coreToken,nativeHost:String
        public init(nativeID:String,created:UInt64,identity:String,resolutionToken:String,coreToken:String,nativeHost:String) {
            self.nativeID=nativeID;self.created=created;self.identity=identity;self.resolutionToken=resolutionToken;self.coreToken=coreToken;self.nativeHost=nativeHost
        }
        public static func ==(a:Self,b:Self)->Bool {
            a.created==b.created && AgentDraftHandoff.fingerprint([a.nativeID,a.identity,a.resolutionToken,a.coreToken,a.nativeHost]) == AgentDraftHandoff.fingerprint([b.nativeID,b.identity,b.resolutionToken,b.coreToken,b.nativeHost])
        }
    }
    public struct Value: Encodable, Equatable, Sendable {
        public let storeEpoch,version,text:String
        fileprivate init(_ value:AgentTextDraftStore.Value) {storeEpoch=value.storeEpoch;version=String(value.version);text=value.text}
    }
    public struct Offer: Codable, Equatable, Sendable {
        public let format:Int
        public let offerID,sequence:String
        public let scope:Scope
        public let runtime:RuntimeDraftRead.Attach
        public let nativeID:String
        public let created:UInt64
        public let storeEpoch,baseVersion:String
        public let expires:Double
    }
    public struct Ticket: Codable, Equatable, Sendable {
        public let offer:Offer
        public let requestID,textHash:String
        public let baseline:RuntimeDraftRead.Baseline
    }
    public struct Receipt: Encodable, Equatable, Sendable {
        public let ticket:Ticket
        public let outcome:String
        public let proof:RuntimeDraftRead.Proof?
        public let storeEpoch,storeVersion,digest:String
    }
    public struct Reply: Encodable, Sendable {
        public let state:String
        public let value:Value?
        public let offer:Offer?
        public let ticket:Ticket?
        public let receipt:Receipt?
        public let lifetime="native-process"
        public init(_ state:String,value:Value?=nil,offer:Offer?=nil,ticket:Ticket?=nil,receipt:Receipt?=nil) {self.state=state;self.value=value;self.offer=offer;self.ticket=ticket;self.receipt=receipt}
        private enum CodingKeys:String,CodingKey {case state,value,offer,ticket,receipt,lifetime}
        public func encode(to encoder:any Encoder)throws {
            var values=encoder.container(keyedBy:CodingKeys.self)
            try values.encode(state,forKey:.state);try values.encode(value,forKey:.value);try values.encode(offer,forKey:.offer)
            try values.encode(ticket,forKey:.ticket);try values.encode(receipt,forKey:.receipt);try values.encode(lifetime,forKey:.lifetime)
        }
    }
    public struct EditReceipt:Encodable,Equatable,Sendable {
        public let offer:Offer
        public let outcome:String
        public let value:Value
        public let proposedHash:String?
        public let digest:String
        private enum CodingKeys:String,CodingKey {case offer,outcome,value,proposedHash,digest}
        public func encode(to encoder:any Encoder)throws {
            var fields=encoder.container(keyedBy:CodingKeys.self)
            try fields.encode(offer,forKey:.offer);try fields.encode(outcome,forKey:.outcome)
            try fields.encode(value,forKey:.value);try fields.encode(proposedHash,forKey:.proposedHash);try fields.encode(digest,forKey:.digest)
        }
    }
    /// Deliberately separate from the frozen sender Reply; an edit receipt can
    /// never stand in for a Core consumption proof or a prompt request_id.
    public struct EditReply:Encodable,Sendable {
        public let state:String
        public let value:Value?
        public let offer:Offer?
        public let receipt:EditReceipt?
        public let lifetime="native-process"
        public init(_ state:String,value:Value?=nil,offer:Offer?=nil,receipt:EditReceipt?=nil) {
            self.state=state;self.value=value;self.offer=offer;self.receipt=receipt
        }
        private enum CodingKeys:String,CodingKey {case state,value,offer,receipt,lifetime}
        public func encode(to encoder:any Encoder)throws {
            var fields=encoder.container(keyedBy:CodingKeys.self)
            try fields.encode(state,forKey:.state);try fields.encode(value,forKey:.value);try fields.encode(offer,forKey:.offer)
            try fields.encode(receipt,forKey:.receipt);try fields.encode(lifetime,forKey:.lifetime)
        }
    }
    private struct Issued {let offer:Offer;let target:Target;let base:AgentTextDraftStore.Value}
    private struct Record {let issued:Issued;let ticket:Ticket;var receipt:Receipt?;var clearing=false}
    private struct EditRecord {let issued:Issued;let proposedHash:String?;var receipt:EditReceipt?;var applying:Bool}
    private struct Document {
        let scope:Scope
        var sequence:UInt64=0
        var retiredThrough:UInt64=0
        var current:Issued?
        var record:Record?
        var edit:EditRecord?
    }
    private let store:AgentTextDraftStore
    private let maxDocuments,maxRetiredDocuments,maxTextBytes:Int
    private var documents:[String:Document]=[:]
    private var retiredDocuments=Set<String>()
    public init(store:AgentTextDraftStore,maxDocuments:Int=128,maxRetiredDocuments:Int=4096,maxTextBytes:Int=65536) {
        self.store=store;self.maxDocuments=maxDocuments;self.maxRetiredDocuments=maxRetiredDocuments;self.maxTextBytes=maxTextBytes
    }
    nonisolated private static func fingerprint(_ values:[String])->String {RuntimeDraftRead.lengthPrefixedHash(values)}
    private func exact<T:Encodable>(_ a:T,_ b:T)->Bool {
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
        guard let first=try? encoder.encode(a),let second=try? encoder.encode(b) else {return false};return first==second
    }
    private func receipt(_ record:Record,outcome:String,proof:RuntimeDraftRead.Proof?,value:AgentTextDraftStore.Value)->Receipt {
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
        let ticket=String(decoding:try! encoder.encode(record.ticket),as:UTF8.self)
        let p=proof.map {[$0.epoch,$0.sequence,$0.requestID,$0.textHash]} ?? ["no-proof"]
        let digest=Self.fingerprint([ticket,outcome,value.storeEpoch,String(value.version)]+p)
        return .init(ticket:record.ticket,outcome:outcome,proof:proof,storeEpoch:value.storeEpoch,storeVersion:String(value.version),digest:digest)
    }
    private func original(scope:Scope,offer:Offer)->Reply? {
        guard scope.valid,scope.sameAuthority(offer.scope) else {return Reply(scope.nativeEpoch==offer.scope.nativeEpoch ? "unavailable":"owner-changed")}
        guard let number=UInt64(offer.sequence),number>0,String(number)==offer.sequence else {return Reply("rejected")}
        if retiredDocuments.contains(offer.scope.documentKey) || documents[offer.scope.documentKey].map({number<=$0.retiredThrough}) == true {return Reply("retired")}
        return nil
    }
    public func read(scope:Scope,target:Target,runtime:RuntimeDraftRead.Attach,now:Date=Date())->Reply {
        guard scope.valid,runtime.valid,target.created==runtime.created,!target.identity.isEmpty,now.timeIntervalSince1970.isFinite else {return Reply("unavailable")}
        let key=scope.documentKey
        guard !retiredDocuments.contains(key) else {return Reply("retired")}
        let old=documents.filter {$0.key != key && $0.value.scope.sameOwner(scope) && $0.value.record==nil && $0.value.edit==nil}.map(\.key)
        guard retiredDocuments.count+old.count<=maxRetiredDocuments else {return Reply("capacity")}
        for previous in old {retiredDocuments.insert(previous);documents.removeValue(forKey:previous)}
        if documents[key]==nil {guard documents.count<maxDocuments else {return Reply("capacity")};documents[key]=Document(scope:scope)}
        var doc=documents[key]!
        if doc.edit != nil {return Reply("blocked")}
        if let record=doc.record {
            guard exact(record.ticket.offer.scope,scope),RuntimeDraftRead.equal(record.ticket.offer.nativeID,target.nativeID),record.ticket.offer.created==target.created,record.ticket.offer.runtime==runtime else {return Reply("blocked")}
            return Reply(record.clearing ? "unknown":"unconfirmed",ticket:record.ticket,receipt:record.receipt)
        }
        let base=store.value(for:target.identity)
        guard base.text.utf8.count<=maxTextBytes else {return Reply("too-large")}
        if let current=doc.current,current.target != target || !exact(current.offer.scope,scope) || current.offer.runtime != runtime || current.base != base || current.offer.expires<=now.timeIntervalSince1970 {
            doc.retiredThrough=doc.sequence;doc.current=nil
        }
        if doc.current==nil {
            guard doc.sequence<UInt64.max else {return Reply("exhausted")};doc.sequence+=1
            let offer=Offer(format:1,offerID:UUID().uuidString.lowercased(),sequence:String(doc.sequence),scope:scope,runtime:runtime,nativeID:target.nativeID,created:target.created,storeEpoch:base.storeEpoch,baseVersion:String(base.version),expires:now.addingTimeInterval(120).timeIntervalSince1970)
            doc.current=Issued(offer:offer,target:target,base:base)
        }
        documents[key]=doc;return Reply("available",value:Value(base),offer:doc.current!.offer)
    }
    /// Before Core I/O, distinguish an exact duplicate from a fresh operation.
    public func preparation(scope:Scope,offer:Offer,text:String,now:Date=Date())->Reply? {
        if let answer=original(scope:scope,offer:offer) {return answer}
        guard exact(scope,offer.scope),let doc=documents[offer.scope.documentKey],let issued=doc.current,exact(issued.offer,offer) else {return Reply("rejected")}
        if doc.edit != nil {return Reply("blocked")}
        let hash=RuntimeDraftRead.hash(text)
        if let record=doc.record {return record.ticket.textHash==hash ? Reply(record.clearing ? "unknown":"prepared",ticket:record.ticket,receipt:record.receipt):Reply("rejected")}
        guard offer.expires>now.timeIntervalSince1970,now.timeIntervalSince1970.isFinite,!text.isEmpty,text.utf8.count<=maxTextBytes else {return Reply("rejected")}
        guard !text.trimmingCharacters(in:.whitespacesAndNewlines).hasPrefix("/") else {return Reply("unsupported")}
        return nil
    }
    public func active(_ offer:Offer)->Bool {
        guard !retiredDocuments.contains(offer.scope.documentKey),let doc=documents[offer.scope.documentKey],let current=doc.current else {return false}
        return exact(current.offer,offer) && UInt64(offer.sequence).map({$0>doc.retiredThrough}) == true
    }
    public func prepare(scope:Scope,offer:Offer,text:String,currentTarget:Target,baseline:RuntimeDraftRead.Baseline,now:Date=Date())->Reply {
        if let answer=preparation(scope:scope,offer:offer,text:text,now:now) {return answer}
        let key=offer.scope.documentKey
        guard var doc=documents[key],let issued=doc.current,issued.target==currentTarget,
              store.value(for:issued.target.identity)==issued.base,RuntimeDraftRead.token(baseline.epoch),
              let number=UInt64(baseline.sequence),String(number)==baseline.sequence else {return Reply("conflict")}
        let ticket=Ticket(offer:offer,requestID:UUID().uuidString.lowercased(),textHash:RuntimeDraftRead.hash(text),baseline:baseline)
        doc.record=Record(issued:issued,ticket:ticket);documents[key]=doc;return Reply("prepared",ticket:ticket)
    }
    /// Lost prepare replies recover by the original offer, never by preparing
    /// again. A returned ticket is observation only, not a new send permit.
    /// The service rejects this while any original async operation is active.
    public func queryPreparation(scope:Scope,offer:Offer)->Reply {
        if let result=original(scope:scope,offer:offer) {return result}
        let key=offer.scope.documentKey
        guard let doc=documents[key],let issued=doc.current,exact(issued.offer,offer) else {return Reply("unknown")}
        guard doc.edit==nil else {return Reply("blocked")}
        if let record=doc.record {
            if record.clearing {return Reply("unknown",ticket:record.ticket)}
            if let receipt=record.receipt,receipt.outcome != "consumed" {return Reply("result",ticket:record.ticket,receipt:receipt)}
            return Reply("unconfirmed",ticket:record.ticket,receipt:record.receipt)
        }
        // No prepare can still be in flight here. Fence the unused sequence so
        // a delayed original prepare cannot turn this query into future input.
        documents[key]!.retiredThrough=doc.sequence;documents[key]!.current=nil
        return Reply("retired")
    }
    private func record(scope:Scope,ticket:Ticket)->(String,Record)? {
        guard scope.valid,scope.sameAuthority(ticket.offer.scope),let doc=documents[ticket.offer.scope.documentKey],let record=doc.record,exact(record.ticket,ticket) else {return nil}
        return (ticket.offer.scope.documentKey,record)
    }
    public func cached(scope:Scope,ticket:Ticket)->Reply? {
        if let answer=original(scope:scope,offer:ticket.offer) {return answer}
        guard let (_,record)=record(scope:scope,ticket:ticket) else {return Reply("unknown")}
        if record.clearing {return Reply("unknown",ticket:ticket)}
        if let receipt=record.receipt,receipt.outcome != "consumed" {return Reply("result",ticket:ticket,receipt:receipt)}
        return nil
    }
    public func matches(scope:Scope,ticket:Ticket,target:Target)->Bool {
        original(scope:scope,offer:ticket.offer)==nil && record(scope:scope,ticket:ticket)?.1.issued.target==target
    }
    public func canClear(scope:Scope,ticket:Ticket)->Bool {
        guard exact(scope,ticket.offer.scope),let (_,record)=record(scope:scope,ticket:ticket),!record.clearing else {return false}
        return record.receipt?.outcome=="consumed" && record.receipt?.proof != nil
    }
    private func valid(_ proof:RuntimeDraftRead.Proof,ticket:Ticket)->Bool {
        guard let sequence=UInt64(proof.sequence),let before=UInt64(ticket.baseline.sequence) else {return false}
        return sequence>before && RuntimeDraftRead.equal(proof.epoch,ticket.baseline.epoch) && RuntimeDraftRead.equal(proof.requestID,ticket.requestID) && proof.textHash==ticket.textHash
    }
    public func observe(scope:Scope,ticket:Ticket,currentTarget:Target,proof:RuntimeDraftRead.Proof?)->Reply {
        if let answer=cached(scope:scope,ticket:ticket) {return answer}
        guard let (key,record)=record(scope:scope,ticket:ticket),record.issued.target==currentTarget,let proof,valid(proof,ticket:ticket),record.receipt?.proof.map({$0==proof}) ?? true else {return Reply("unknown",ticket:ticket)}
        let result=record.receipt ?? receipt(record,outcome:"consumed",proof:proof,value:record.issued.base)
        documents[key]!.record!.receipt=result;return Reply("confirmed",ticket:ticket,receipt:result)
    }
    /// The trusted service freshly re-reads Core before this synchronous CAS.
    /// No await may separate target validation from the one original-store clear.
    public func clear(scope:Scope,ticket:Ticket,currentTarget:Target,proof:RuntimeDraftRead.Proof?)->Reply {
        if let answer=cached(scope:scope,ticket:ticket) {return answer}
        guard exact(scope,ticket.offer.scope),let (key,record)=record(scope:scope,ticket:ticket),record.issued.target==currentTarget,
              record.receipt?.outcome=="consumed",let originalProof=record.receipt?.proof,
              let proof,valid(proof,ticket:ticket),originalProof==proof else {return Reply("unknown",ticket:ticket)}
        documents[key]!.record!.clearing=true
        let mutation=store.clear(ifUnchanged:record.issued.base)
        let outcome:String
        switch mutation {case .applied:outcome="cleared";case .unchanged:outcome="unchanged";case .conflict:outcome="conflict";case .exhausted:outcome="exhausted"}
        let result=receipt(record,outcome:outcome,proof:proof,value:mutation.value)
        documents[key]!.record!.receipt=result;documents[key]!.record!.clearing=false
        return Reply("result",ticket:ticket,receipt:result)
    }
    public func ack(scope:Scope,ticket:Ticket,digest:String)->Reply {
        if let answer=original(scope:scope,offer:ticket.offer) {return answer}
        guard let (key,record)=record(scope:scope,ticket:ticket),!record.clearing,let receipt=record.receipt else {return Reply("unknown")}
        guard RuntimeDraftRead.equal(receipt.digest,digest) else {return Reply("rejected")}
        documents[key]!.retiredThrough=documents[key]!.sequence;documents[key]!.record=nil;documents[key]!.current=nil
        return Reply("retired")
    }

    private func editOriginal(scope:Scope,offer:Offer)->EditReply? {
        original(scope:scope,offer:offer).map {EditReply($0.state)}
    }
    private func editIssued(scope:Scope,offer:Offer)->Issued? {
        guard scope.valid,scope.sameAuthority(offer.scope),let doc=documents[offer.scope.documentKey],
              let issued=doc.current,exact(issued.offer,offer) else {return nil}
        return issued
    }
    private func editReceipt(_ issued:Issued,outcome:String,value:AgentTextDraftStore.Value,proposedHash:String?)->EditReceipt {
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
        let offer=String(decoding:try! encoder.encode(issued.offer),as:UTF8.self)
        let digest=Self.fingerprint([offer,outcome,value.storeEpoch,String(value.version),value.text,proposedHash.map {"value:"+$0} ?? "none"])
        return EditReceipt(offer:issued.offer,outcome:outcome,value:Value(value),proposedHash:proposedHash,digest:digest)
    }
    /// Reserve the same document slot BEFORE the service awaits a Core read.
    /// nil means this exact operation is now in-flight, not permission to send.
    public func beginEdit(scope:Scope,offer:Offer,text:String,now:Date=Date())->EditReply? {
        if let result=editOriginal(scope:scope,offer:offer) {return result}
        guard exact(scope,offer.scope),let issued=editIssued(scope:scope,offer:offer) else {return EditReply("rejected")}
        let key=offer.scope.documentKey,hash=RuntimeDraftRead.hash(text)
        guard documents[key]!.record==nil else {return EditReply("blocked")}
        if let edit=documents[key]!.edit {
            if edit.applying {return EditReply("unknown",offer:offer)}
            guard let receipt=edit.receipt,receipt.proposedHash==hash else {return EditReply("rejected")}
            return EditReply("result",offer:offer,receipt:receipt)
        }
        guard now.timeIntervalSince1970.isFinite,offer.expires>now.timeIntervalSince1970,text.utf8.count<=maxTextBytes else {return EditReply("rejected")}
        guard store.value(for:issued.target.identity).text.utf8.count<=maxTextBytes else {return EditReply("too-large")}
        documents[key]!.edit=EditRecord(issued:issued,proposedHash:hash,applying:true)
        return nil
    }
    /// The service has just revalidated the original live target after its last
    /// await. Store publication may reenter: the slot remains applying until
    /// the immutable result is recorded, so no reentrant ACK/read retires it.
    public func completeEdit(scope:Scope,offer:Offer,text:String,currentTarget:Target)->EditReply {
        if let result=editOriginal(scope:scope,offer:offer) {return result}
        let key=offer.scope.documentKey
        guard exact(scope,offer.scope),let issued=editIssued(scope:scope,offer:offer),let edit=documents[key]!.edit,
              edit.applying,edit.issued.target==currentTarget,edit.proposedHash==RuntimeDraftRead.hash(text),text.utf8.count<=maxTextBytes else {return EditReply("unknown",offer:offer)}
        let mutation=store.set(text,for:issued.target.identity,matching:issued.base)
        let outcome:String
        switch mutation {case .applied,.unchanged:outcome="memory-applied";case .conflict:outcome="conflict";case .exhausted:outcome="exhausted"}
        let receipt=editReceipt(issued,outcome:outcome,value:mutation.value,proposedHash:edit.proposedHash)
        documents[key]!.edit!.receipt=receipt;documents[key]!.edit!.applying=false
        return EditReply("result",offer:offer,receipt:receipt)
    }
    /// Only the service's outer defer uses this after pre-CAS validation failed.
    /// No mutation occurred; the original UUID remains queryable and is never
    /// retried. Do not call this to cancel an operation still awaiting a reply.
    public func finishUnappliedEdit(scope:Scope,offer:Offer) {
        let key=offer.scope.documentKey
        guard exact(scope,offer.scope),let issued=editIssued(scope:scope,offer:offer),let edit=documents[key]!.edit,edit.applying else {return}
        documents[key]!.edit!.receipt=editReceipt(issued,outcome:"unapplied",value:issued.base,proposedHash:edit.proposedHash)
        documents[key]!.edit!.applying=false
    }
    /// Pure ledger observation: no resolver, Core read, Store read or mutation.
    /// Observing a never-executed offer fences a delayed set until exact ACK.
    public func queryEdit(scope:Scope,offer:Offer)->EditReply {
        if let result=editOriginal(scope:scope,offer:offer) {return result}
        guard let issued=editIssued(scope:scope,offer:offer) else {return EditReply("unknown")}
        let key=offer.scope.documentKey
        guard documents[key]!.record==nil else {return EditReply("blocked")}
        if let edit=documents[key]!.edit {
            guard !edit.applying,let receipt=edit.receipt else {return EditReply("unknown",offer:offer)}
            return EditReply("result",offer:offer,receipt:receipt)
        }
        let receipt=editReceipt(issued,outcome:"unapplied",value:issued.base,proposedHash:nil)
        documents[key]!.edit=EditRecord(issued:issued,proposedHash:nil,receipt:receipt,applying:false)
        return EditReply("result",offer:offer,receipt:receipt)
    }
    public func ackEdit(scope:Scope,offer:Offer,digest:String)->EditReply {
        if let result=editOriginal(scope:scope,offer:offer) {return result}
        guard editIssued(scope:scope,offer:offer) != nil else {return EditReply("unknown")}
        let key=offer.scope.documentKey
        guard let edit=documents[key]!.edit,!edit.applying,let receipt=edit.receipt else {return EditReply("unknown")}
        guard RuntimeDraftRead.equal(receipt.digest,digest) else {return EditReply("rejected")}
        documents[key]!.retiredThrough=documents[key]!.sequence;documents[key]!.edit=nil;documents[key]!.current=nil
        return EditReply("retired")
    }
}
