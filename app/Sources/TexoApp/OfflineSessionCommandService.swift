import TexoCore
import CoreFoundation
import CryptoKit
import Foundation

struct OfflineSessionTarget: Equatable {
    let session: Session
    let history: SyncCoordinator.ResolvedHistory
    let historyIdentity: String?
    let panelIdentity: String
    let remote: Remote?
    let core: BrokerClient
    let source, workspace: String
    static func == (a: Self, b: Self) -> Bool {
        a.session==b.session && a.history==b.history && a.historyIdentity==b.historyIdentity &&
        a.panelIdentity==b.panelIdentity && a.remote==b.remote && a.core===b.core && a.source==b.source && a.workspace==b.workspace
    }
    var targetRevision: String? {
        guard let remote, !remote.isSelf else {return nil}
        func digest(_ values: [String]) -> String {
            let data=(try? JSONSerialization.data(withJSONObject:values)) ?? Data()
            return SHA256.hash(data:data).map {String(format:"%02x",$0)}.joined()
        }
        // The first half survives config edits/restarts: unknown cannot be
        // bypassed by a new description or a changed address of the same name.
        return digest([source,remote.name])+"/"+digest([remote.name,remote.host,remote.texoHome.map {"value:"+$0} ?? "none",remote.texoBin.map {"value:"+$0} ?? "none",String(remote.auto)])
    }
}

/// Finite adapter over the existing owner. No inventory, service startup,
/// transport fallback, or replay is hidden in describe/read/prepare/query.
@MainActor final class OfflineSessionCommandService {
    struct Scope: Equatable {
        let epoch, resource, client, window, document, source, workspace: String
    }
    private struct Descriptor {let scope: Scope;let target: OfflineSessionTarget;let expires: Date}
    private struct Cursor {let descriptor: String;let epoch: String;let sequence, before: UInt64;let revision: String}
    private var descriptors: [String:Descriptor]=[:]
    private var cursors: [String:Cursor]=[:]
    private var prepared: [String:(OfflineReconnectJournal.Intent,Descriptor)]=[:]
    private var active=Set<String>()
    private var finished=Set<String>()
    private var uncertain=Set<String>()
    private var journal: OfflineReconnectJournal?
    private func store() throws -> OfflineReconnectJournal {
        if let journal {return journal}
        let value=try OfflineReconnectJournal();journal=value;return value
    }
    private struct Failure: Error {}
    private func number(_ value: Any?) throws -> UInt64 {
        guard let n=value as? NSNumber,CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue>=0,n.doubleValue<=9_007_199_254_740_991,n.doubleValue.rounded(.down)==n.doubleValue else {throw Failure()}
        return n.uint64Value
    }
    private func object<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with:JSONEncoder().encode(value))
    }
    private func resolve(_ command: [String:Any], scope: Scope, model: WorkspaceModel) throws -> OfflineSessionTarget {
        guard let id=command["nativeID"] as? String,id.utf8.count<=512 else {throw Failure()}
        return try model.offlineTarget(source:scope.source,workspace:scope.workspace,nativeID:id,created:number(command["created"]))
    }
    private func descriptor(_ command: [String:Any], scope: Scope, model: WorkspaceModel) throws -> (String,Descriptor) {
        guard let id=command["cacheRevision"] as? String,let value=descriptors[id],value.expires>Date(),value.scope==scope,
              try resolve(command,scope:scope,model:model)==value.target else {throw Failure()}
        return (id,value)
    }
    func draftTarget(_ command:[String:Any],scope:Scope,model:WorkspaceModel) throws -> OfflineSessionTarget {
        try descriptor(command,scope:scope,model:model).1.target
    }
    private func response(_ receipt: OfflineReconnectJournal.Receipt?) throws -> [String:Any] {
        guard let receipt else {return ["outcome":"unknown","receipt":NSNull()]}
        let value=uncertain.contains(receipt.intent.requestID) ? OfflineReconnectJournal.Receipt(intent:receipt.intent,outcome:"unknown") : receipt
        return ["outcome":value.outcome,"receipt":try object(value)]
    }
    func handle(_ command: [String:Any], scope: Scope, model: WorkspaceModel,
                validate: @escaping @MainActor () throws -> Void) async -> [String:Any] {
        var admitted: OfflineReconnectJournal.Intent?
        do {
            try validate()
            let schemas: [String:Set<String>] = [
                "describe":["action","nativeID","created"],
                "history":["action","nativeID","created","cacheRevision","cursor"],
                "prepare-reconnect":["action","nativeID","created","cacheRevision"],
                "execute-reconnect":["action","intent"],"query-reconnect":["action","requestID"]]
            guard let action=command["action"] as? String,let schema=schemas[action],Set(command.keys).isSubset(of:schema),
                  command.count>=2 else {throw Failure()}
            if action=="query-reconnect" {
                guard Set(command.keys)==schema,let id=command["requestID"] as? String else {throw Failure()}
                let receipt=try store().read(id)
                if let receipt {
                    guard receipt.intent.source==scope.source,receipt.intent.resource==scope.resource,
                          receipt.intent.workspace==scope.workspace else {throw Failure()}
                }
                var result=try response(receipt)
                if let receipt {result["observed"]=model.offlineConnectionObservation(nativeID:receipt.intent.nativeID,created:receipt.intent.created)}
                try validate();return result
            }
            if action=="execute-reconnect" {
                guard Set(command.keys)==schema,let raw=command["intent"] as? [String:Any],
                      Set(raw.keys)==["version","requestID","nativeEpoch","resource","source","window","document","workspace","nativeID","created","kind","cacheRevision","targetRevision","operation","expires"] else {throw Failure()}
                let intent=try JSONDecoder().decode(OfflineReconnectJournal.Intent.self,from:JSONSerialization.data(withJSONObject:raw))
                guard intent.source==scope.source,intent.resource==scope.resource,intent.workspace==scope.workspace else {throw Failure()}
                if let old=try store().read(intent.requestID) {
                    guard old.intent==intent else {throw Failure()}
                    return try response(old) // Even unknown is query-only forever.
                }
                guard let frozen=prepared[intent.requestID],frozen.0==intent,frozen.1.scope==scope,
                      intent.nativeEpoch==scope.epoch,intent.expires>Date().timeIntervalSince1970,
                      !active.contains(intent.targetRevision),
                      try model.offlineTarget(source:scope.source,workspace:scope.workspace,nativeID:intent.nativeID,created:intent.created)==frozen.1.target,
                      frozen.1.target.targetRevision==intent.targetRevision else {throw Failure()}
                try validate()
                guard let operationOwner=NativeBusinessHost.current,operationOwner.epoch==scope.epoch,
                      operationOwner.owner.resource==scope.resource else {throw Failure()}
                try operationOwner.check()
                _ = try store().begin(intent) // fsync admission precedes every IO.
                admitted=intent;prepared.removeValue(forKey:intent.requestID);active.insert(intent.targetRevision)
                let deadline=Date().addingTimeInterval(18)
                var didStart=false
                // Retain the real in-flight owner through timeout and eventual
                // completion. Ordered drain cannot retire a writer with IO live.
                let operation: @MainActor () async -> Data = { [self] in
                    didStart=true
                    do {
                        let remote=try await model.offlineConnect(frozen.1.target)
                        try validate()
                        guard Date()<deadline,!uncertain.contains(intent.requestID),remote.state.isUp,
                              model.offlineReconnectCurrent(frozen.1.target) else {throw Failure()}
                        _ = try store().acknowledge(intent)
                        finished.insert(intent.requestID)
                        // Explicit user intent alone takes the original normal
                        // attach/replay/recovery path. Query never calls this.
                        await model.refreshRemotes()
                    } catch {uncertain.insert(intent.requestID)}
                    return Data()
                }
                Task { @MainActor in
                    defer {active.remove(intent.targetRevision);finished.insert(intent.requestID)}
                    _ = await operationOwner.perform(operation)
                    if !didStart {uncertain.insert(intent.requestID)}
                }
                while !finished.contains(intent.requestID),Date()<deadline {
                    try await Task.sleep(for:.milliseconds(20))
                    try validate()
                }
                if !finished.contains(intent.requestID) {uncertain.insert(intent.requestID)}
                var result=try response(store().read(intent.requestID))
                result["observed"]=model.offlineConnectionObservation(nativeID:intent.nativeID,created:intent.created)
                return result
            }
            let target=try resolve(command,scope:scope,model:model)
            if action=="describe" {
                guard Set(command.keys)==schema else {throw Failure()}
                descriptors=descriptors.filter {$0.value.expires>Date()}
                if descriptors.count>=128 {descriptors.removeAll();cursors.removeAll()}
                let id=UUID().uuidString.lowercased()
                descriptors[id]=Descriptor(scope:scope,target:target,expires:Date().addingTimeInterval(120))
                return ["outcome":"read","descriptor":["format":1,"nativeID":target.session.id,"created":target.session.createdAt,
                    "kind":target.session.kind.tag,"workspace":scope.workspace,"cacheRevision":id,
                    "historyState":target.session.kind.tag != "agent_stream" ? "unavailable" : (target.history.replica != nil && target.historyIdentity == nil) ? "resolving" :
                        ["unscoped","resolved"].contains(target.history.state) ? "readable":target.history.state,
                    "reconnectState":target.targetRevision == nil ? "unavailable":"available"]]
            }
            let (id,frozen)=try descriptor(command,scope:scope,model:model)
            if action=="prepare-reconnect" {
                guard Set(command.keys)==schema,let revision=target.targetRevision,
                      !active.contains(revision),!(try store().hasUnknown(targetRevision:revision,source:scope.source)) else {throw Failure()}
                if prepared.count>=128 {prepared.removeAll()}
                let intent=OfflineReconnectJournal.Intent(requestID:UUID().uuidString.lowercased(),nativeEpoch:scope.epoch,resource:scope.resource,
                    source:scope.source,window:scope.window,document:scope.document,workspace:scope.workspace,nativeID:target.session.id,
                    created:target.session.createdAt,kind:target.session.kind.tag,cacheRevision:id,targetRevision:revision,
                    expires:Date().addingTimeInterval(120).timeIntervalSince1970)
                prepared[intent.requestID]=(intent,frozen)
                return ["outcome":"read","intent":try object(intent)]
            }
            guard action=="history",target.session.kind.tag=="agent_stream" else {throw Failure()}
            if target.history.state=="resolving" || target.history.state=="unavailable" || (target.history.replica != nil && target.historyIdentity == nil) {
                return ["outcome":"read","state":target.history.state=="resolving" || (target.history.replica != nil && target.historyIdentity == nil) ? "resolving":"unavailable","content":NSNull(),"cursor":NSNull()]
            }
            var cursor: Cursor?
            if let requested=command["cursor"] {
                guard let token=requested as? String,let saved=cursors[token],saved.descriptor==id else {throw Failure()}
                cursor=saved
            }
            var result: [String:Any]
            if let replica=target.history.replica,let identity=target.historyIdentity {
                let page=await replica.localPage(identity:identity,epoch:cursor?.epoch,before:cursor?.before,
                    sequence:cursor?.sequence,expectedRevision:cursor?.revision)
                if let value=page.page {
                    let envelope=try JSONSerialization.jsonObject(with:value.historyEnvelope(before:cursor?.before ?? value.upper,
                        at:cursor?.sequence ?? value.sequence,gapUntil:page.gapUntil)) as! [String:Any]
                    let display:Set<String>=["user_message","assistant_delta","assistant_message","reasoning_delta","reasoning_message",
                        "tool_requested","tool_started","tool_completed","tool_reused","tool_output","notice","turn_started","turn_completed","turn_cancelled","turn_failed","plan_updated","subagent_started","subagent_progress","subagent_completed"]
                    let events=(envelope["events"] as? [[String:Any]] ?? []).filter {display.contains($0["type"] as? String ?? "")}.map { raw in
                        var event=raw
                        for field in ["images","files"] {if let refs=event[field] as? [[String:Any]] {event[field]=refs.map {$0.filter {$0.key != "path"}}}}
                        return event
                    }
                    var next: Any=NSNull()
                    if value.lower>0,let revision=page.revision {
                        if cursors.count>=256 {cursors.removeAll()}
                        let token=UUID().uuidString.lowercased();cursors[token]=Cursor(descriptor:id,epoch:value.epoch,
                            sequence:cursor?.sequence ?? value.sequence,before:value.lower,revision:revision);next=token
                    }
                    result=["outcome":"read","state":page.state,"cursor":next,"content":["kind":"replica-page","epoch":value.epoch,
                        "sequence":value.sequence,"lower":value.lower,"upper":value.upper,"events":events]]
                } else if page.state=="missing",cursor==nil {
                    result=await panel(target)
                } else {result=["outcome":"read","state":page.state,"content":NSNull(),"cursor":NSNull()]}
            } else {result=await panel(target)}
            try validate()
            guard try model.offlineTarget(source:scope.source,workspace:scope.workspace,nativeID:target.session.id,created:target.session.createdAt)==target else {throw Failure()}
            return result
        } catch {
            if let admitted {uncertain.insert(admitted.requestID);return ["outcome":"unknown","requestID":admitted.requestID]}
            return ["outcome":"rejected","message":"原对象或来源尚未确认；请重新查看。"]
        }
    }
    private func panel(_ target: OfflineSessionTarget) async -> [String:Any] {
        let value=await AgentStreamModel.localPanelHistory(identity:target.panelIdentity)
        guard ["cached","partial"].contains(value.state) else {return ["outcome":"read","state":value.state,"content":NSNull(),"cursor":NSNull()]}
        do {
            let messages=try value.messages.map { message -> [String:Any] in
                var item=try object(message) as! [String:Any]
                item["id"]=String(message.id);item["role"]=String(describing:message.role)
                for field in ["images","files"] {if let refs=item[field] as? [[String:Any]] {item[field]=refs.map {ref in ref.filter {$0.key != "path"}}}}
                return item
            }
            return ["outcome":"read","state":value.state,"cursor":NSNull(),"content":["kind":"panel-cache","messages":messages,
                "epoch":value.epoch as Any? ?? NSNull(),"sequence":value.sequence as Any? ?? NSNull(),"before":value.before as Any? ?? NSNull()]]
        } catch {return ["outcome":"read","state":"corrupt","content":NSNull(),"cursor":NSNull()]}
    }
}
