import TexoCore
import Foundation

/// The only production resolver is installed by the same WorkspaceModel. Its
/// closures retain the already-connected BrokerClient; no connect/start API is
/// available to this service. The Native owner awaits this entire operation.
@MainActor final class AgentDraftHandoffService {
    typealias Scope=AgentDraftHandoff.Scope
    struct Target {
        let value:AgentDraftHandoff.Target
        let snapshot:@MainActor () async throws -> RuntimeDraftRead.Snapshot
        let proof:@MainActor (RuntimeDraftRead.Origin,RuntimeDraftRead.ProofQuery) async throws -> RuntimeDraftRead.ProofRead
    }
    enum Resolution {case ready(Target),resolving,unavailable}
    enum Unavailable:Error {case source,resolving}
    typealias Resolver = @MainActor (Scope,RuntimeDraftRead.Attach)throws->Resolution
    private let ledger:AgentDraftHandoff
    private let resolve:Resolver
    private var active=Set<String>()
    private struct Pin {let offer:AgentDraftHandoff.Offer;let target:Target}
    // Retain the actual original BrokerClient closures for every live offer or
    // unknown record. ObjectIdentifier alone must never permit pointer ABA.
    private var pins:[String:Pin]=[:]
    init(store:AgentTextDraftStore,resolve:@escaping Resolver) {
        ledger=AgentDraftHandoff(store:store);self.resolve=resolve
    }
    private func target(_ scope:Scope,_ runtime:RuntimeDraftRead.Attach,validate:()throws->Void)throws->Target {
        try validate();guard scope.valid,runtime.valid else {throw Unavailable.source}
        switch try resolve(scope,runtime) {
        case .resolving:throw Unavailable.resolving
        case .unavailable:throw Unavailable.source
        case .ready(let target):
            guard target.value.created==runtime.created,!target.value.identity.isEmpty,!target.value.coreToken.isEmpty,
                  !target.value.resolutionToken.isEmpty,!target.value.nativeHost.isEmpty else {throw Unavailable.source}
            return target
        }
    }
    private func current(_ original:Target,_ scope:Scope,_ runtime:RuntimeDraftRead.Attach,validate:()throws->Void)throws {
        guard try target(scope,runtime,validate:validate).value==original.value else {throw Unavailable.source}
    }
    private func key(_ scope:Scope)->String {
        RuntimeDraftRead.lengthPrefixedHash([scope.nativeEpoch,scope.resource,scope.client,scope.window,scope.document])
    }
    private func checked(_ target:Target,_ scope:Scope,_ runtime:RuntimeDraftRead.Attach,validate:()throws->Void) async throws {
        let snapshot=try await target.snapshot();try current(target,scope,runtime,validate:validate)
        guard snapshot.admits(runtime) else {throw Unavailable.source}
    }
    private func proof(_ scope:Scope,_ ticket:AgentDraftHandoff.Ticket,validate:()throws->Void) async throws -> (AgentDraftHandoff.Target,RuntimeDraftRead.Proof?) {
        let runtime=ticket.offer.runtime,current=try target(scope,runtime,validate:validate)
        guard let pin=pins[key(ticket.offer.scope)],pin.offer.offerID==ticket.offer.offerID,pin.target.value==current.value else {throw Unavailable.source}
        let target=pin.target
        guard ledger.matches(scope:scope,ticket:ticket,target:target.value) else {throw Unavailable.source}
        try await checked(target,scope,runtime,validate:validate)
        let observation=try await target.proof(runtime.origin,.consumed(baseline:ticket.baseline,requestID:ticket.requestID,textHash:ticket.textHash))
        guard observation.origin==runtime.origin else {throw Unavailable.source}
        try self.current(target,scope,runtime,validate:validate)
        try await checked(target,scope,runtime,validate:validate)
        return (target.value,observation.proof)
    }
    func read(scope:Scope,runtime:RuntimeDraftRead.Attach,validate:()throws->Void) async -> AgentDraftHandoff.Reply {
        let token=key(scope);guard active.insert(token).inserted else {return .init("blocked")};defer{active.remove(token)}
        do {
            let target=try target(scope,runtime,validate:validate)
            try await checked(target,scope,runtime,validate:validate)
            let result=ledger.read(scope:scope,target:target.value,runtime:runtime)
            for (key,pin) in pins where !ledger.active(pin.offer) {pins.removeValue(forKey:key)}
            if let offer=result.offer {pins[key(offer.scope)]=Pin(offer:offer,target:target)}
            return result
        } catch Unavailable.resolving {return .init("resolving")} catch {return .init("unavailable")}
    }
    func prepare(scope:Scope,offer:AgentDraftHandoff.Offer,text:String,validate:()throws->Void) async -> AgentDraftHandoff.Reply {
        do {try validate()}catch{return .init("unknown")}
        if let result=ledger.preparation(scope:scope,offer:offer,text:text) {return result}
        let token=key(offer.scope);guard active.insert(token).inserted else {return .init("unknown")};defer{active.remove(token)}
        do {
            let current=try target(scope,offer.runtime,validate:validate)
            guard let pin=pins[key(offer.scope)],pin.offer.offerID==offer.offerID,pin.target.value==current.value else {return .init("unknown")}
            let target=pin.target
            try await checked(target,scope,offer.runtime,validate:validate)
            let observation=try await target.proof(offer.runtime.origin,.baseline)
            guard observation.origin==offer.runtime.origin,let baseline=observation.baseline,observation.proof==nil else {return .init("unavailable")}
            try self.current(target,scope,offer.runtime,validate:validate)
            try await checked(target,scope,offer.runtime,validate:validate)
            return ledger.prepare(scope:scope,offer:offer,text:text,currentTarget:target.value,baseline:baseline)
        } catch Unavailable.resolving {return .init("resolving")} catch {return .init("unknown")}
    }
    func preparationQuery(scope:Scope,offer:AgentDraftHandoff.Offer,validate:()throws->Void)->AgentDraftHandoff.Reply {
        do {
            try validate();let token=key(offer.scope)
            guard !active.contains(token) else {return .init("unknown")}
            let result=ledger.queryPreparation(scope:scope,offer:offer)
            if result.state=="retired",pins[token]?.offer.offerID==offer.offerID {pins.removeValue(forKey:token)}
            return result
        }catch{return .init("unknown")}
    }
    func query(scope:Scope,ticket:AgentDraftHandoff.Ticket,validate:()throws->Void) async -> AgentDraftHandoff.Reply {
        do {try validate()}catch{return .init("unknown")}
        if let result=ledger.cached(scope:scope,ticket:ticket) {return result}
        let token=key(ticket.offer.scope);guard active.insert(token).inserted else {return .init("unknown")};defer{active.remove(token)}
        do {
            let (target,proof)=try await self.proof(scope,ticket,validate:validate)
            return ledger.observe(scope:scope,ticket:ticket,currentTarget:target,proof:proof)
        } catch {return .init("unknown",ticket:ticket)}
    }
    func clear(scope:Scope,ticket:AgentDraftHandoff.Ticket,validate:()throws->Void) async -> AgentDraftHandoff.Reply {
        do {try validate()}catch{return .init("unknown")}
        if let result=ledger.cached(scope:scope,ticket:ticket) {return result}
        guard ledger.canClear(scope:scope,ticket:ticket) else {return .init("unknown",ticket:ticket)}
        let token=key(ticket.offer.scope);guard active.insert(token).inserted else {return .init("unknown")};defer{active.remove(token)}
        do {
            let (target,proof)=try await self.proof(scope,ticket,validate:validate)
            // current() ran after the final await. The store CAS and receipt
            // publication below are one MainActor turn with no intervening await.
            return ledger.clear(scope:scope,ticket:ticket,currentTarget:target,proof:proof)
        } catch {return .init("unknown",ticket:ticket)}
    }
    func ack(scope:Scope,ticket:AgentDraftHandoff.Ticket,digest:String,validate:()throws->Void)->AgentDraftHandoff.Reply {
        do {
            try validate();let result=ledger.ack(scope:scope,ticket:ticket,digest:digest),token=key(ticket.offer.scope)
            if result.state=="retired",pins[token]?.offer.offerID==ticket.offer.offerID {pins.removeValue(forKey:token)}
            return result
        }catch{return .init("unknown")}
    }
    func editSet(scope:Scope,offer:AgentDraftHandoff.Offer,text:String,validate:()throws->Void) async -> AgentDraftHandoff.EditReply {
        do {try validate()}catch{return .init("unknown")}
        let token=key(offer.scope);guard active.insert(token).inserted else {return .init("unknown",offer:offer)};defer{active.remove(token)}
        if let result=ledger.beginEdit(scope:scope,offer:offer,text:text) {return result}
        // This defer runs only once the actual bounded Core await has returned.
        // It cannot retire the claim while an abandoned task still owns work.
        defer{ledger.finishUnappliedEdit(scope:scope,offer:offer)}
        do {
            let current=try target(scope,offer.runtime,validate:validate)
            guard let pin=pins[key(offer.scope)],pin.offer.offerID==offer.offerID,pin.target.value==current.value else {return .init("unknown",offer:offer)}
            let target=pin.target
            try await checked(target,scope,offer.runtime,validate:validate)
            return ledger.completeEdit(scope:scope,offer:offer,text:text,currentTarget:target.value)
        }catch{return .init("unknown",offer:offer)}
    }
    func editQuery(scope:Scope,offer:AgentDraftHandoff.Offer,validate:()throws->Void)->AgentDraftHandoff.EditReply {
        do {try validate();return ledger.queryEdit(scope:scope,offer:offer)}catch{return .init("unknown")}
    }
    func editAck(scope:Scope,offer:AgentDraftHandoff.Offer,digest:String,validate:()throws->Void)->AgentDraftHandoff.EditReply {
        do {
            try validate();let result=ledger.ackEdit(scope:scope,offer:offer,digest:digest),token=key(offer.scope)
            if result.state=="retired",pins[token]?.offer.offerID==offer.offerID {pins.removeValue(forKey:token)}
            return result
        }catch{return .init("unknown")}
    }
    private func handleEdit(scope:Scope,command:[String:Any],action:String,validate:()throws->Void) async throws -> AgentDraftHandoff.EditReply {
        switch action {
        case "online-draft-edit-set":
            guard Set(command.keys)==["action","offer","text"],let text=command["text"] as? String,text.utf8.count<=65536 else {throw Unavailable.source}
            return await editSet(scope:scope,offer:try offer(command["offer"]),text:text,validate:validate)
        case "online-draft-edit-query":
            guard Set(command.keys)==["action","offer"] else {throw Unavailable.source}
            return editQuery(scope:scope,offer:try offer(command["offer"]),validate:validate)
        case "online-draft-edit-ack":
            guard Set(command.keys)==["action","offer","receiptDigest"],let digest=command["receiptDigest"] as? String,digest.utf8.count==64,
                  digest.allSatisfy({$0.isHexDigit && !$0.isUppercase}) else {throw Unavailable.source}
            return editAck(scope:scope,offer:try offer(command["offer"]),digest:digest,validate:validate)
        default:throw Unavailable.source
        }
    }
    private func decode<T:Decodable>(_ type:T.Type,raw:Any?,fields:Set<String>)throws->T {
        guard let raw=raw as? [String:Any],Set(raw.keys)==fields else {throw Unavailable.source}
        return try JSONDecoder().decode(type,from:JSONSerialization.data(withJSONObject:raw))
    }
    private func runtime(_ raw:Any?)throws->RuntimeDraftRead.Attach {
        guard let raw=raw as? [String:Any],let source=raw["source"] as? [String:Any],Set(source.keys)==["protocol","resource","root","incarnation"] else {throw Unavailable.source}
        let value=try decode(RuntimeDraftRead.Attach.self,raw:raw,fields:["protocol","machine","source","session","created","kind","host"])
        guard value.valid else {throw Unavailable.source};return value
    }
    private func offer(_ raw:Any?)throws->AgentDraftHandoff.Offer {
        guard let raw=raw as? [String:Any],let scope=raw["scope"] as? [String:Any],Set(scope.keys)==["nativeEpoch","resource","client","window","document","source","workspace"] else {throw Unavailable.source}
        _ = try runtime(raw["runtime"])
        let value=try decode(AgentDraftHandoff.Offer.self,raw:raw,fields:["format","offerID","sequence","scope","runtime","nativeID","created","storeEpoch","baseVersion","expires"])
        guard value.format==1,value.scope.valid,value.expires.isFinite,UUID(uuidString:value.offerID) != nil,UUID(uuidString:value.storeEpoch) != nil,
              let number=UInt64(value.sequence),number>0,String(number)==value.sequence,
              let version=UInt64(value.baseVersion),String(version)==value.baseVersion else {throw Unavailable.source}
        return value
    }
    private func ticket(_ raw:Any?)throws->AgentDraftHandoff.Ticket {
        guard let raw=raw as? [String:Any],let baseline=raw["baseline"] as? [String:Any],Set(baseline.keys)==["epoch","sequence"] else {throw Unavailable.source}
        _ = try offer(raw["offer"])
        let value=try decode(AgentDraftHandoff.Ticket.self,raw:raw,fields:["offer","requestID","textHash","baseline"])
        guard UUID(uuidString:value.requestID) != nil,value.textHash.utf8.count==64,value.textHash.allSatisfy({$0.isHexDigit && !$0.isUppercase}),
              RuntimeDraftRead.token(value.baseline.epoch),let number=UInt64(value.baseline.sequence),String(number)==value.baseline.sequence else {throw Unavailable.source}
        return value
    }
    private func status(_ state:String,command:[String:Any])->[String:Any] {
        var reply:[String:Any]=["state":state,"value":NSNull(),"offer":NSNull(),"receipt":NSNull(),"lifetime":"native-process"]
        if !(command["action"] as? String ?? "").hasPrefix("online-draft-edit-") {reply["ticket"]=NSNull()}
        return reply
    }
    func handle(scope:Scope,command:[String:Any],validate:()throws->Void) async -> [String:Any] {
        do {
            try validate();guard scope.valid,let data=try? JSONSerialization.data(withJSONObject:command),data.count<=131072,
                  let action=command["action"] as? String else {throw Unavailable.source}
            if action.hasPrefix("online-draft-edit-") {
                let result=try await handleEdit(scope:scope,command:command,action:action,validate:validate)
                try validate();return try JSONSerialization.jsonObject(with:JSONEncoder().encode(result)) as! [String:Any]
            }
            let result:AgentDraftHandoff.Reply
            switch action {
            case "online-draft-read":
                guard Set(command.keys)==["action","runtime"] else {throw Unavailable.source}
                result=await read(scope:scope,runtime:try runtime(command["runtime"]),validate:validate)
            case "online-draft-prepare":
                guard Set(command.keys)==["action","offer","text"],let text=command["text"] as? String,text.utf8.count<=65536 else {throw Unavailable.source}
                result=await prepare(scope:scope,offer:try offer(command["offer"]),text:text,validate:validate)
            case "online-draft-prepare-query":
                guard Set(command.keys)==["action","offer"] else {throw Unavailable.source}
                result=preparationQuery(scope:scope,offer:try offer(command["offer"]),validate:validate)
            case "online-draft-query","online-draft-clear":
                guard Set(command.keys)==["action","ticket"] else {throw Unavailable.source}
                let ticket=try ticket(command["ticket"])
                if action=="online-draft-query" {result=await query(scope:scope,ticket:ticket,validate:validate)}else{result=await clear(scope:scope,ticket:ticket,validate:validate)}
            case "online-draft-ack":
                guard Set(command.keys)==["action","ticket","receiptDigest"],let digest=command["receiptDigest"] as? String else {throw Unavailable.source}
                result=ack(scope:scope,ticket:try ticket(command["ticket"]),digest:digest,validate:validate)
            default:throw Unavailable.source
            }
            try validate()
            return try JSONSerialization.jsonObject(with:JSONEncoder().encode(result)) as! [String:Any]
        } catch Unavailable.resolving {
            return status(command["action"] as? String=="online-draft-read" ? "resolving":"unknown",command:command)
        } catch {return status("unknown",command:command)}
    }
}
