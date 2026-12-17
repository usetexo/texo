import TexoCore
import Foundation

/// Pure text operations over the same process store used by the GUI Composer.
/// No AgentStreamModel/history accessor is constructed to resolve a draft key.
@MainActor final class OfflineDraftCommandService {
    private let edits=AgentDraftEdits(store:.shared)
    private struct Invalid:Error {}
    private let ticketFields:Set<String>=["format","requestID","sequence","scope","nativeID","cacheRevision","created","storeEpoch","baseVersion","expires"]
    private let scopeFields:Set<String>=["nativeEpoch","resource","client","window","document","source","workspace"]
    private func uuid(_ value:Any?) -> Bool { (value as? String).flatMap(UUID.init(uuidString:)) != nil }
    private func ticket(_ raw:Any?) throws -> AgentDraftEdits.Ticket {
        guard let raw=raw as? [String:Any],Set(raw.keys)==ticketFields,
              let scope=raw["scope"] as? [String:Any],Set(scope.keys)==scopeFields,
              uuid(raw["requestID"]),uuid(raw["cacheRevision"]),uuid(raw["storeEpoch"]),
              uuid(scope["nativeEpoch"]),uuid(scope["client"]),uuid(scope["document"]) else {throw Invalid()}
        let value=try JSONDecoder().decode(AgentDraftEdits.Ticket.self,from:JSONSerialization.data(withJSONObject:raw))
        guard value.format==1,value.created<=9_007_199_254_740_991,value.expires.isFinite,
              let sequence=UInt64(value.sequence),sequence>0,String(sequence)==value.sequence,
              let version=UInt64(value.baseVersion),String(version)==value.baseVersion else {throw Invalid()}
        return value
    }
    private func projection(_ value:AgentDraftEdits.Reply) throws -> [String:Any] {
        try JSONSerialization.jsonObject(with:JSONEncoder().encode(value)) as! [String:Any]
    }
    private func status(_ state:String) -> [String:Any] {
        ["state":state,"value":NSNull(),"ticket":NSNull(),"receipt":NSNull(),"lifetime":"native-process"]
    }
    private func target(_ value:OfflineSessionTarget,revision:String) -> AgentDraftEdits.Target? {
        guard value.session.kind.tag=="agent_stream" else {return nil}
        let identity:String
        if value.history.state=="unscoped",value.history.replica==nil {
            identity=AgentTextDraftStore.identity(sessionID:value.session.id,replicaScope:nil,canonical:nil)
        } else if value.history.state=="resolved",let replica=value.history.replica,let canonical=value.historyIdentity {
            identity=AgentTextDraftStore.identity(sessionID:value.session.id,replicaScope:replica.scope,canonical:canonical)
        } else {return nil}
        return .init(nativeID:value.session.id,created:value.session.createdAt,cacheRevision:revision,identity:identity)
    }
    func handle(_ command:[String:Any],scope:OfflineSessionCommandService.Scope,
                resolve:([String:Any]) throws -> OfflineSessionTarget,
                validate:() throws -> Void) -> [String:Any] {
        let action=command["action"] as? String ?? ""
        do {
            try validate()
            guard uuid(scope.client),uuid(scope.document),let bytes=try? JSONSerialization.data(withJSONObject:command),bytes.count<=131072 else {throw Invalid()}
            let bound=AgentDraftEdits.Scope(nativeEpoch:scope.epoch,resource:scope.resource,client:scope.client,
                window:scope.window,document:scope.document,source:scope.source,workspace:scope.workspace)
            let result:AgentDraftEdits.Reply
            if action=="draft-read" {
                guard Set(command.keys)==["action","nativeID","created","cacheRevision"],let revision=command["cacheRevision"] as? String else {throw Invalid()}
                let resolved=try resolve(command)
                guard let current=target(resolved,revision:revision) else {
                    return status(resolved.history.state=="unavailable" ? "unavailable":"resolving")
                }
                result=edits.read(scope:bound,target:current)
            } else {
                let expected:Set<String>=action=="draft-set" ? ["action","ticket","text"]:
                    action=="draft-ack" ? ["action","ticket","receiptDigest"]:["action","ticket"]
                guard ["draft-set","draft-query","draft-ack"].contains(action),Set(command.keys)==expected else {throw Invalid()}
                let original=try ticket(command["ticket"])
                switch action {
                case "draft-set":
                    guard let text=command["text"] as? String,text.utf8.count<=65536 else {throw Invalid()}
                    let raw:[String:Any] = ["action":"draft-read","nativeID":original.nativeID,"created":original.created,"cacheRevision":original.cacheRevision]
                    // A duplicate can still adopt its original result after the
                    // descriptor expires. A fresh mutation needs the exact same
                    // currently resolved target; query never resolves a target.
                    let current=(try? resolve(raw)).flatMap {target($0,revision:original.cacheRevision)}
                    try validate()
                    result=edits.set(scope:bound,ticket:original,text:text,currentTarget:current)
                case "draft-query":result=edits.query(scope:bound,ticket:original)
                default:
                    guard let digest=command["receiptDigest"] as? String,digest.count==64,digest.allSatisfy(\.isHexDigit) else {throw Invalid()}
                    result=edits.ack(scope:bound,ticket:original,digest:digest)
                }
            }
            try validate()
            return try projection(result)
        } catch {return status(action=="draft-read" ? "unavailable":"unknown")}
    }
}
