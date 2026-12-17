import TexoCore
import Foundation

/// Owning-Model injection only. These closures pin actual Model/connection/Core
/// objects; this service has no socket path, session creation or generic input.
@MainActor final class NativeAgentConnectionService {
    typealias Scope=NativeAgentConnection.Scope
    struct Target {
        let value:NativeAgentConnection.Target
        let canPrompt:@MainActor ()->Bool
        let snapshot:@MainActor () async throws -> RuntimeDraftRead.Snapshot
        let proof:@MainActor (RuntimeDraftRead.Origin,RuntimeDraftRead.ProofQuery) async throws -> RuntimeDraftRead.ProofRead
        let send:@MainActor (_ exactText:String,_ requestID:String)throws->Void
        let observe:@MainActor (NativeAgentLiveRelay.Cursor?,String)->NativeAgentLiveRelay.Batch
        let endObservation:@MainActor (String)->Void
        var attachmentQueue:@MainActor ()->NativeAgentAttachments.Queue? = {nil}
        var importAttachments:@MainActor ([URL],@escaping @MainActor () async throws->Void,@escaping @MainActor (NativeAgentAttachments.ImportResult)->Void)->Void = {_,_,done in done(.init(addedIDs:[],complete:false))}
        var removeAttachment:@MainActor (String)->Bool = {_ in false}
        var attachmentSubmission:@MainActor ()->NativeAttachmentSubmission.Basis? = {nil}
        var sendAttachments:@MainActor (String,String,NativeAttachmentSubmission.Basis)->Bool = {_,_,_ in false}
        var commandSubmission:@MainActor ()->NativeCommandSubmission.Basis? = {nil}
        var sendCommand:@MainActor (String,String,NativeCommandSubmission.Basis)->Bool = {_,_,_ in false}
        var steerOffer:@MainActor ()->NativeAgentConnection.SteerBasis? = {nil}
        var sendSteer:@MainActor (String,String,NativeAgentConnection.SteerBasis)throws->Void = {_,_,_ in throw CocoaError(.fileWriteUnknown)}
        var steerHistory:@MainActor (RuntimeDraftRead.Origin,String) async throws -> NativeAgentStop.Page? = {_,_ in nil}
        var proofReadCurrent:@MainActor (Scope,RuntimeDraftRead.Origin)throws->Void = {_,_ in throw CocoaError(.fileReadUnknown)}
        var stopOffer:@MainActor ()->NativeAgentStop.Offer? = {nil}
        var cancelStop:@MainActor (NativeAgentStop.Request)->Bool = {_ in false}
        var stopReadCurrent:@MainActor (Scope,RuntimeDraftRead.Origin)throws->Void = {_,_ in throw CocoaError(.fileReadUnknown)}
        var stopHistory:@MainActor (RuntimeDraftRead.Origin,String,UInt64?) async throws -> NativeAgentStop.Page? = {_,_,_ in nil}
        var approval:@MainActor ()->NativeAgentApproval.Offer? = {nil}
        var decideApproval:@MainActor (NativeAgentApproval.Request)->Bool = {_ in false}
        var approvalReadCurrent:@MainActor (Scope,RuntimeDraftRead.Origin)throws->Void = {_,_ in throw CocoaError(.fileReadUnknown)}
        var approvalHistory:@MainActor (RuntimeDraftRead.Origin,String,UInt64?) async throws -> NativeAgentApproval.Page? = {_,_,_ in nil}
        var selection:@MainActor ()->NativeAgentSelection.State? = {nil}
        var select:@MainActor (NativeAgentSelection.Request)->Void = {_ in}
        var question:@MainActor ()->NativeAgentQuestion.Offer? = {nil}
        var answerQuestion:@MainActor (NativeAgentQuestion.Request)->Bool = {_ in false}
        var questionReadCurrent:@MainActor (Scope,RuntimeDraftRead.Origin)throws->Void = {_,_ in throw CocoaError(.fileReadUnknown)}
        var questionHistory:@MainActor (RuntimeDraftRead.Origin,String,UInt64?) async throws -> NativeAgentQuestion.Page? = {_,_,_ in nil}
    }
    enum Resolution {case ready(Target),unopened,connecting,resolving,unavailable}
    typealias Resolver=@MainActor (Scope,RuntimeDraftRead.Origin)throws->Resolution
    typealias Admission=@MainActor ()throws->Void
    typealias Preflight=@MainActor (Scope,RuntimeDraftRead.Origin) async throws -> Admission
    typealias Acquire=@MainActor (Scope,RuntimeDraftRead.Origin,Admission) async throws -> Void
    private enum Failure:Error {case unavailable,resolving}
    private let store:AgentTextDraftStore
    private let commands=NativeCommandSubmission()
    private var commandReads:[String:ProofReadPin]=[:]
    private let submissions=NativeAttachmentSubmission()
    private var submissionReads:[String:ProofReadPin]=[:]
    private let ledger:NativeAgentConnection
    private let resolve:Resolver
    private let preflight:Preflight
    private let acquire:Acquire
    /// A claimed control only needs the captured original Core for readback.
    /// Copy these function values directly; a closure around Target would keep
    /// its unrelated live Model/witness/wire and presentation callbacks alive.
    private struct HistoryReadPin<Page> {
        let value:NativeAgentConnection.Target
        let snapshot:@MainActor () async throws -> RuntimeDraftRead.Snapshot
        let current:@MainActor (Scope,RuntimeDraftRead.Origin)throws->Void
        let history:@MainActor (RuntimeDraftRead.Origin,String,UInt64?) async throws -> Page?
    }
    private let attachments=NativeAgentAttachments()
    private var attachmentTargets:[String:Target]=[:]
    private var attachmentReads:[String:ProofReadPin]=[:]
    private let selections=NativeAgentSelection()
    private struct ProofReadPin {
        let value:NativeAgentConnection.Target
        let snapshot:@MainActor () async throws -> RuntimeDraftRead.Snapshot
        let current:@MainActor (Scope,RuntimeDraftRead.Origin)throws->Void
        let proof:@MainActor (RuntimeDraftRead.Origin,RuntimeDraftRead.ProofQuery) async throws -> RuntimeDraftRead.ProofRead
    }
    private var proofTargets:[String:ProofReadPin]=[:]
    private let stops=NativeAgentStop()
    private var stopTargets:[String:HistoryReadPin<NativeAgentStop.Page>]=[:]
    private let questions=NativeAgentQuestion()
    private var questionTargets:[String:HistoryReadPin<NativeAgentQuestion.Page>]=[:]
    private let approvals=NativeAgentApproval()
    private var approvalTargets:[String:HistoryReadPin<NativeAgentApproval.Page>]=[:]
    private var active=Set<String>()
    private var pins:[String:Target]=[:]
    private struct Observation {let scope:Scope;let origin:RuntimeDraftRead.Origin;let target:Target}
    private var observations:[String:Observation]=[:]
    private var observationAdmissions:[String:(scope:Scope,token:UUID)]=[:]
    struct ObserveReply:Encodable {
        let state:String
        let origin:RuntimeDraftRead.Origin?
        let connectionGeneration:String?
        let cursor:NativeAgentLiveRelay.Cursor?
        let frames:[NativeAgentLiveRelay.Frame]
        let more:Bool
        let reason:String?
        let lifetime="native-connection"
        private enum CodingKeys:String,CodingKey {case state,origin,connectionGeneration,cursor,frames,more,reason,lifetime}
        func encode(to encoder:any Encoder)throws {var v=encoder.container(keyedBy:CodingKeys.self);try v.encode(state,forKey:.state);try v.encode(origin,forKey:.origin);try v.encode(connectionGeneration,forKey:.connectionGeneration);try v.encode(cursor,forKey:.cursor);try v.encode(frames,forKey:.frames);try v.encode(more,forKey:.more);try v.encode(reason,forKey:.reason);try v.encode(lifetime,forKey:.lifetime)}
        static func unavailable(_ reason:String)->Self {.init(state:"unavailable",origin:nil,connectionGeneration:nil,cursor:nil,frames:[],more:false,reason:reason)}
    }
    init(store:AgentTextDraftStore,resolve:@escaping Resolver,preflight:@escaping Preflight,acquire:@escaping Acquire) {
        self.store=store;self.ledger=NativeAgentConnection(store:store);self.resolve=resolve;self.preflight=preflight;self.acquire=acquire
    }
    private func key(_ scope:Scope)->String {RuntimeDraftRead.lengthPrefixedHash([scope.nativeEpoch,scope.resource,scope.client,scope.window,scope.document])}
    private func target(_ scope:Scope,_ origin:RuntimeDraftRead.Origin,validate:()throws->Void)throws->Target {
        try validate();guard scope.valid,origin.valid,origin.kind=="agent_stream" else {throw Failure.unavailable}
        switch try resolve(scope,origin) {
        case .ready(let target):guard target.value.created==origin.created else {throw Failure.unavailable};return target
        case .resolving:throw Failure.resolving
        default:throw Failure.unavailable
        }
    }
    private func current(_ target:Target,_ scope:Scope,_ origin:RuntimeDraftRead.Origin,validate:()throws->Void)throws {
        guard try self.target(scope,origin,validate:validate).value==target.value else {throw Failure.unavailable}
    }
    private func checked(_ target:Target,_ scope:Scope,_ origin:RuntimeDraftRead.Origin,validate:()throws->Void) async throws {
        let snapshot=try await target.snapshot();try current(target,scope,origin,validate:validate)
        guard NativeAgentConnection.permitsRead(origin,snapshot:snapshot) else {throw Failure.unavailable}
    }
    /// Read only through the originally captured Core. A retired Model/wire is
    /// not a different history source, and cannot erase a persisted terminal.
    private func currentApprovalHistory(_ target:HistoryReadPin<NativeAgentApproval.Page>,_ scope:Scope,_ origin:RuntimeDraftRead.Origin,validate:()throws->Void)throws {
        try validate();guard scope.valid,origin.valid,origin.kind=="agent_stream" else {throw Failure.unavailable}
        try target.current(scope,origin)
    }
    private func checkedApprovalHistory(_ target:HistoryReadPin<NativeAgentApproval.Page>,_ scope:Scope,_ origin:RuntimeDraftRead.Origin,validate:()throws->Void) async throws {
        try currentApprovalHistory(target,scope,origin,validate:validate)
        let snapshot=try await target.snapshot();try currentApprovalHistory(target,scope,origin,validate:validate)
        guard NativeAgentConnection.permitsRead(origin,snapshot:snapshot) else {throw Failure.unavailable}
    }
    private func currentQuestionHistory(_ target:HistoryReadPin<NativeAgentQuestion.Page>,_ scope:Scope,_ origin:RuntimeDraftRead.Origin,validate:()throws->Void)throws {
        try validate();guard scope.valid,origin.valid,origin.kind=="agent_stream" else {throw Failure.unavailable}
        try target.current(scope,origin)
    }
    private func checkedQuestionHistory(_ target:HistoryReadPin<NativeAgentQuestion.Page>,_ scope:Scope,_ origin:RuntimeDraftRead.Origin,validate:()throws->Void) async throws {
        try currentQuestionHistory(target,scope,origin,validate:validate)
        let snapshot=try await target.snapshot();try currentQuestionHistory(target,scope,origin,validate:validate)
        guard NativeAgentConnection.permitsRead(origin,snapshot:snapshot) else {throw Failure.unavailable}
    }
    private func pinned(_ scope:Scope,_ access:NativeAgentConnection.Access,control:Bool=false,validate:()throws->Void)throws->Target {
        let current=try target(scope,access.origin,validate:validate)
        guard let original=pins[access.accessID],original.value==current.value,(control ? ledger.controlMatches(scope:scope,access:access,target:original.value):ledger.matches(scope:scope,access:access,target:original.value)) else {throw Failure.unavailable}
        return original
    }
    private func prune(){for (id,access) in accesses where !ledger.active(access) {accesses.removeValue(forKey:id);pins.removeValue(forKey:id);proofTargets.removeValue(forKey:id)}}
    private var accesses:[String:NativeAgentConnection.Access]=[:]
    private func open(_ scope:Scope,_ origin:RuntimeDraftRead.Origin,_ target:Target,observation:UUID)->NativeAgentConnection.Reply {
        let reply=ledger.open(scope:scope,target:target.value,origin:origin)
        for (id,access) in accesses where !ledger.active(access) {accesses.removeValue(forKey:id);pins.removeValue(forKey:id);proofTargets.removeValue(forKey:id)}
        if let access=reply.access {pins[access.accessID]=target;accesses[access.accessID]=access}
        if observationAdmissions[observationKey(scope,origin)]?.token==observation {installObservation(scope,origin,target)}
        return reply
    }
    private func observationKey(_ scope:Scope,_ origin:RuntimeDraftRead.Origin)->String {
        let e=JSONEncoder();e.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
        return RuntimeDraftRead.hash(try! e.encode(scope)+e.encode(origin))
    }
    private func removeObservation(_ id:String) {observations.removeValue(forKey:id)?.target.endObservation(id)}
    private func installObservation(_ scope:Scope,_ origin:RuntimeDraftRead.Origin,_ target:Target) {
        let id=observationKey(scope,origin)
        for (old,pin) in observations where RuntimeDraftRead.equal(pin.scope.nativeEpoch,scope.nativeEpoch) && RuntimeDraftRead.equal(pin.scope.resource,scope.resource) && RuntimeDraftRead.equal(pin.scope.client,scope.client) && RuntimeDraftRead.equal(pin.scope.window,scope.window) &&
            (!RuntimeDraftRead.equal(pin.scope.document,scope.document) || !RuntimeDraftRead.equal(pin.scope.source,scope.source) || !RuntimeDraftRead.equal(pin.scope.workspace,scope.workspace)) {removeObservation(old)}
        if let previous=observations[id],previous.target.value != target.value {removeObservation(id)}
        guard observations[id] != nil || observations.count<128 else {return}
        observations[id]=Observation(scope:scope,origin:origin,target:target)
    }
    private func admitObservation(_ scope:Scope,_ origin:RuntimeDraftRead.Origin)->UUID {let token=UUID();observationAdmissions[observationKey(scope,origin)]=(scope,token);return token}
    private func finishObservation(_ scope:Scope,_ origin:RuntimeDraftRead.Origin,_ token:UUID) {let id=observationKey(scope,origin);if observationAdmissions[id]?.token==token {observationAdmissions.removeValue(forKey:id)}}
    func retireObservations(client:String) {
        ledger.retireControls(client:client);prune()
        for id in attachmentTargets.keys where attachments.client(id)==client {attachmentTargets.removeValue(forKey:id)}
        for (id,pin) in observations where RuntimeDraftRead.equal(pin.scope.client,client) {removeObservation(id)}
        for (id,entry) in observationAdmissions where RuntimeDraftRead.equal(entry.scope.client,client) {observationAdmissions.removeValue(forKey:id)}
    }
    /// Presentation-only cleanup of the caller's exact original pin. Host lease
    /// validation remains mandatory; old business source/document cleanup does
    /// not acquire data authority or affect another/new document's pin.
    func unobserve(scope:Scope,origin:RuntimeDraftRead.Origin,validate:()throws->Void)->ObserveReply {
        do {try validate();guard scope.valid,origin.valid else {return .unavailable("invalid")};let id=observationKey(scope,origin);observationAdmissions.removeValue(forKey:id);removeObservation(id);return .unavailable("unobserved")}catch{return .unavailable("source")}
    }
    /// Pure presentation pull. It never installs a pin, resolves history, reads
    /// Core, prepares a Model or contributes any consumption proof.
    func observe(scope:Scope,origin:RuntimeDraftRead.Origin,cursor:NativeAgentLiveRelay.Cursor?,validate:()throws->Void)->ObserveReply {
        let id=observationKey(scope,origin)
        guard let pin=observations[id] else {return .unavailable("unopened")}
        do {
            try validate();let current=try target(scope,origin,validate:validate)
            guard current.value==pin.target.value else {throw Failure.unavailable}
            let batch=pin.target.observe(cursor,id)
            guard batch.state != "unavailable" else {removeObservation(id);return .unavailable(batch.reason ?? "connection")}
            return .init(state:batch.state,origin:origin,connectionGeneration:String(pin.target.value.generation),cursor:batch.cursor,frames:batch.frames,more:batch.more,reason:batch.reason)
        }catch {removeObservation(id);return .unavailable("source")}
    }
    /// No Core read, prepare, connection or history initialization here.
    func describe(scope:Scope,origin:RuntimeDraftRead.Origin,validate:()throws->Void)->String {
        do {
            try validate();guard scope.valid,origin.valid,origin.kind=="agent_stream" else {return "unavailable"}
            switch try resolve(scope,origin) {
            case .ready(let target):return target.canPrompt() ? "ready":"not-ready"
            case .unopened:return "unopened"
            case .connecting:return "connecting"
            case .resolving:return "resolving"
            case .unavailable:return "unavailable"
            }
        }catch{return "unavailable"}
    }
    /// Explicit original-row action. Concurrent acquire cannot repeat prepare;
    /// normal GUI preparation itself reuses its one existing Model/connection.
    func acquire(scope:Scope,origin:RuntimeDraftRead.Origin,validate:@escaping @MainActor ()throws->Void) async -> NativeAgentConnection.Reply {
        let token=key(scope);guard active.insert(token).inserted else {return .init("connecting")};defer{active.remove(token)}
        let observation=admitObservation(scope,origin);defer{finishObservation(scope,origin,observation)}
        do {
            try validate();guard scope.valid,origin.valid,origin.kind=="agent_stream" else {return .init("unavailable")}
            switch try resolve(scope,origin) {
            case .unopened:
                // Core origin is read authority, not a Native connection grant.
                // Validate it before normal prepare can create any connection.
                let original=try await preflight(scope,origin);try validate()
                let admission:Admission={try validate();try original()}
                try await acquire(scope,origin,admission);try validate()
            case .connecting:return .init("connecting")
            case .resolving:return .init("resolving")
            case .unavailable:return .init("unavailable")
            default:break
            }
            let target=try target(scope,origin,validate:validate);try await checked(target,scope,origin,validate:validate)
            return open(scope,origin,target,observation:observation)
        }catch Failure.resolving{return .init("resolving")}catch{return .init("unavailable")}
    }
    /// Fresh observation of the actual existing Model. It can issue a new
    /// sequence after ACK, but neither reconstructs a retired grant nor calls
    /// acquire when a Model/connection is absent.
    func read(scope:Scope,origin:RuntimeDraftRead.Origin,validate:()throws->Void) async -> NativeAgentConnection.Reply {
        let token=key(scope);guard active.insert(token).inserted else {return .init("blocked")};defer{active.remove(token)}
        let observation=admitObservation(scope,origin);defer{finishObservation(scope,origin,observation)}
        let state=describe(scope:scope,origin:origin,validate:validate);if !["ready","not-ready"].contains(state) {return .init(state)}
        do {let target=try target(scope,origin,validate:validate);try await checked(target,scope,origin,validate:validate);return open(scope,origin,target,observation:observation)}catch Failure.resolving{return .init("resolving")}catch{return .init("unavailable")}
    }
    /// Existing Model only; separate finite purpose, never a draft read/acquire.
    func controlRead(scope:Scope,origin:RuntimeDraftRead.Origin,validate:()throws->Void) async -> NativeAgentConnection.Reply {
        do {
            let t=try target(scope,origin,validate:validate);try await checked(t,scope,origin,validate:validate)
            let reply=ledger.openControl(scope:scope,target:t.value,origin:origin);prune()
            if let access=reply.access {pins[access.accessID]=t;accesses[access.accessID]=access}
            return reply
        }catch{return .init("unavailable")}
    }
    func prepare(scope:Scope,access:NativeAgentConnection.Access,text:String,steer:NativeAgentConnection.SteerBasis?=nil,validate:()throws->Void) async -> NativeAgentConnection.Reply {
        do {try validate()}catch{return .init("unknown")}
        if let result=ledger.preparation(scope:scope,access:access,text:text,steer:steer) {return result}
        let token=key(access.scope);guard active.insert(token).inserted else {return .init("unknown")};defer{active.remove(token)}
        do {
            let target=try pinned(scope,access,validate:validate);guard steer.map({$0.valid && target.steerOffer()==$0}) ?? target.canPrompt() else {return .init("not-ready")}
            try await checked(target,scope,access.origin,validate:validate)
            let observation=try await target.proof(access.origin,.baseline)
            guard observation.origin==access.origin,let baseline=observation.baseline,observation.proof==nil else {return .init("unavailable")}
            try current(target,scope,access.origin,validate:validate);try await checked(target,scope,access.origin,validate:validate)
            if let steer {
                guard baseline.epoch==steer.epoch,let page=try await target.steerHistory(access.origin,steer.epoch),permitsSteer(page,steer) else {return .init("not-ready")}
                try await checked(target,scope,access.origin,validate:validate)
            }
            guard steer.map({target.steerOffer()==$0}) ?? target.canPrompt() else {return .init("not-ready")}
            return ledger.prepare(scope:scope,access:access,text:text,target:target.value,baseline:baseline,steer:steer)
        }catch{return .init("unknown")}
    }
    func preparationQuery(scope:Scope,access:NativeAgentConnection.Access,validate:()throws->Void)->NativeAgentConnection.Reply {
        do {try validate();guard !active.contains(key(access.scope)) else {return .init("unknown")};let reply=ledger.preparationQuery(scope:scope,access:access);prune();return reply}catch{return .init("unknown")}
    }
    /// No suspension separates the actual live scope/Model/wire validation,
    /// one-shot claim and that same Model's existing synchronous send wrapper.
    func execute(scope:Scope,ticket:NativeAgentConnection.Ticket,validate:()throws->Void)->NativeAgentConnection.Reply {
        do {
            try validate();guard !active.contains(key(ticket.access.scope)) else {return .init("unknown")}
            if let reply=ledger.execution(scope:scope,ticket:ticket) {return reply}
            let target=try pinned(scope,ticket.access,validate:validate);guard ledger.steerBasis(scope:scope,ticket:ticket)==nil,target.canPrompt() else {return .init("not-ready")}
            guard let claim=ledger.claim(scope:scope,ticket:ticket,target:target.value) else {return .init("unknown",ticket:ticket)}
            // Only this permanent exact claim admits readback. Copy original
            // Core function values, never a closure retaining the live Target.
            proofTargets[ticket.access.accessID] = .init(value:target.value,snapshot:target.snapshot,current:target.proofReadCurrent,proof:target.proof)
            try target.send(claim.text,claim.ticket.requestID)
            return .init("written",ticket:ticket) // Never consumption or clear.
        }catch{return .init("unknown",ticket:ticket)}
    }
    private func permitsSteer(_ page:NativeAgentStop.Page,_ basis:NativeAgentConnection.SteerBasis)->Bool {
        let o=page.observation
        return basis.valid && o.epoch==basis.epoch && String(page.sessionSequence)==basis.sessionSequence && o.turnSequence==basis.turnSequence && o.busy && !o.synchronousQuestion
    }
    /// Busy records cannot enter the legacy synchronous idle execution path.
    /// Last await rechecks original Core source/birth; final work/claim/write
    /// remain adjacent on MainActor. This is Native invocation, not runtime CAS.
    func executePrepared(scope:Scope,ticket:NativeAgentConnection.Ticket,validate:()throws->Void) async -> NativeAgentConnection.Reply {
        guard let basis=ledger.steerBasis(scope:scope,ticket:ticket) else {return execute(scope:scope,ticket:ticket,validate:validate)}
        do {try validate()}catch{return .init("unknown",ticket:ticket)}
        if let reply=ledger.execution(scope:scope,ticket:ticket) {return reply}
        let token=key(ticket.access.scope);guard active.insert(token).inserted else {return .init("unknown",ticket:ticket)};defer{active.remove(token)}
        do {
            let t=try pinned(scope,ticket.access,validate:validate);guard t.steerOffer()==basis else {return .init("not-ready")}
            try await checked(t,scope,ticket.access.origin,validate:validate)
            guard let page=try await t.steerHistory(ticket.access.origin,basis.epoch),permitsSteer(page,basis) else {return .init("not-ready")}
            try await checked(t,scope,ticket.access.origin,validate:validate)
            try current(t,scope,ticket.access.origin,validate:validate)
            guard t.steerOffer()==basis,let claim=ledger.claim(scope:scope,ticket:ticket,target:t.value),claim.steer==basis else {return .init("not-ready")}
            proofTargets[ticket.access.accessID] = .init(value:t.value,snapshot:t.snapshot,current:t.proofReadCurrent,proof:t.proof)
            try t.sendSteer(claim.text,claim.ticket.requestID,basis)
            return .init("written",ticket:ticket)
        }catch{return .init("unknown",ticket:ticket)}
    }
    private func currentProof(_ pin:ProofReadPin,_ scope:Scope,_ origin:RuntimeDraftRead.Origin,validate:()throws->Void)throws {
        try validate();guard scope.valid,origin.valid,origin.kind=="agent_stream" else {throw Failure.unavailable}
        try pin.current(scope,origin)
    }
    private func checkedProof(_ pin:ProofReadPin,_ scope:Scope,_ origin:RuntimeDraftRead.Origin,validate:()throws->Void) async throws {
        try currentProof(pin,scope,origin,validate:validate)
        let snapshot=try await pin.snapshot();try currentProof(pin,scope,origin,validate:validate)
        guard NativeAgentConnection.permitsRead(origin,snapshot:snapshot) else {throw Failure.unavailable}
    }
    private func proof(_ scope:Scope,_ ticket:NativeAgentConnection.Ticket,validate:()throws->Void) async throws -> (ProofReadPin,RuntimeDraftRead.Proof?) {
        guard let pin=proofTargets[ticket.access.accessID],ledger.claimed(scope:scope,ticket:ticket,target:pin.value) else {throw Failure.unavailable}
        let origin=ticket.access.origin
        try await checkedProof(pin,scope,origin,validate:validate)
        let observation=try await pin.proof(origin,.consumed(baseline:ticket.baseline,requestID:ticket.requestID,textHash:ticket.textHash))
        guard observation.origin==origin else {throw Failure.unavailable}
        try await checkedProof(pin,scope,origin,validate:validate)
        return (pin,observation.proof)
    }
    func query(scope:Scope,ticket:NativeAgentConnection.Ticket,validate:()throws->Void) async -> NativeAgentConnection.Reply {
        do {try validate()}catch{return .init("unknown")}
        guard !active.contains(key(ticket.access.scope)) else {return .init("unknown")}
        if let reply=ledger.cached(scope:scope,ticket:ticket) {return reply}
        let original=ledger.preparationQuery(scope:scope,access:ticket.access)
        if original.receipt?.outcome=="unapplied" {return original}
        let token=key(ticket.access.scope);guard active.insert(token).inserted else {return .init("unknown")};defer{active.remove(token)}
        do {let (target,proof)=try await proof(scope,ticket,validate:validate);try currentProof(target,scope,ticket.access.origin,validate:validate);return ledger.observe(scope:scope,ticket:ticket,target:target.value,proof:proof)}catch{return .init("unknown",ticket:ticket)}
    }
    func clear(scope:Scope,ticket:NativeAgentConnection.Ticket,validate:()throws->Void) async -> NativeAgentConnection.Reply {
        do {try validate()}catch{return .init("unknown")}
        if let reply=ledger.cached(scope:scope,ticket:ticket) {return reply}
        guard ledger.canClear(scope:scope,ticket:ticket) else {return .init("unknown")}
        let token=key(ticket.access.scope);guard active.insert(token).inserted else {return .init("unknown")};defer{active.remove(token)}
        do {let (target,proof)=try await proof(scope,ticket,validate:validate);try currentProof(target,scope,ticket.access.origin,validate:validate);return ledger.clear(scope:scope,ticket:ticket,target:target.value,proof:proof)}catch{return .init("unknown",ticket:ticket)}
    }
    func ack(scope:Scope,ticket:NativeAgentConnection.Ticket,digest:String,validate:()throws->Void)->NativeAgentConnection.Reply {
        do {try validate();guard !active.contains(key(ticket.access.scope)) else {return .init("unknown")};let reply=ledger.ack(scope:scope,ticket:ticket,digest:digest);prune();return reply}catch{return .init("unknown")}
    }
    func edit(scope:Scope,access:NativeAgentConnection.Access,text:String,validate:()throws->Void) async -> NativeAgentConnection.EditReply {
        do {try validate()}catch{return .init("unknown")}
        let token=key(access.scope);guard active.insert(token).inserted else {return .init("unknown")};defer{active.remove(token)}
        if let result=ledger.editPreflight(scope:scope,access:access,text:text) {return result}
        do {let target=try pinned(scope,access,validate:validate);try await checked(target,scope,access.origin,validate:validate);return ledger.edit(scope:scope,access:access,text:text,target:target.value)}catch{return .init("unknown")}
    }
    func editQuery(scope:Scope,access:NativeAgentConnection.Access,validate:()throws->Void)->NativeAgentConnection.EditReply {
        do {try validate();guard !active.contains(key(access.scope)) else {return .init("unknown")};return ledger.editQuery(scope:scope,access:access)}catch{return .init("unknown")}
    }
    func editAck(scope:Scope,access:NativeAgentConnection.Access,digest:String,validate:()throws->Void)->NativeAgentConnection.EditReply {
        do {try validate();guard !active.contains(key(access.scope)) else {return .init("unknown")};let reply=ledger.editAck(scope:scope,access:access,digest:digest);prune();return reply}catch{return .init("unknown")}
    }

    func commandState(scope:Scope,origin:RuntimeDraftRead.Origin,validate:()throws->Void) async -> NativeCommandSubmission.Reply {
        do {let t=try target(scope,origin,validate:validate);try await checked(t,scope,origin,validate:validate);guard let basis=t.commandSubmission(),basis.commandValid,!ledger.hasPendingText(target:t.value) else {return .init("unavailable")};return .init("available",basis:basis,targetHash:t.value.digest)}catch{return .init("unavailable")}
    }
    func queryCommand(scope:Scope,access:NativeAgentConnection.Access,request:NativeCommandSubmission.Request,validate:()throws->Void) async -> NativeCommandSubmission.Reply {
        do {try validate();guard let pin=commandReads[request.requestID],commands.target(scope:scope,access:access,request:request)==pin.value else {return .init("unknown")};try await checkedProof(pin,scope,access.origin,validate:validate);return commands.query(scope:scope,access:access,request:request)}catch{return .init("unknown")}
    }
    func prepareCommand(scope:Scope,access:NativeAgentConnection.Access,request:NativeCommandSubmission.Request,text:String,validate:()throws->Void) async -> NativeCommandSubmission.Reply {
        do {
            try validate();guard scope==access.scope,request.valid,text.utf8.count<=65536 else {return .init("rejected")}
            if commands.known(request.requestID) {return await queryCommand(scope:scope,access:access,request:request,validate:validate)}
            let t=try pinned(scope,access,control:true,validate:validate);try await checked(t,scope,access.origin,validate:validate)
            let base=store.value(for:t.value.identity)
            guard base.text.utf8.elementsEqual(text.utf8),request.matches(base),t.commandSubmission()==request.basis,!ledger.hasPendingText(target:t.value),ledger.controlMatches(scope:scope,access:access,target:t.value) else {return .init("rejected")}
            guard commands.prepare(scope:scope,access:access,request:request,target:t.value,base:base) else {return .init("blocked")}
            commandReads[request.requestID] = .init(value:t.value,snapshot:t.snapshot,current:t.proofReadCurrent,proof:t.proof)
            return commands.query(scope:scope,access:access,request:request)
        }catch{return .init("unknown")}
    }
    func executeCommand(scope:Scope,access:NativeAgentConnection.Access,request:NativeCommandSubmission.Request,validate:()throws->Void) async -> NativeCommandSubmission.Reply {
        do {
            try validate();guard scope==access.scope,request.valid else {return .init("unknown")}
            let old=commands.query(scope:scope,access:access,request:request)
            guard old.state=="prepared" else {return await queryCommand(scope:scope,access:access,request:request,validate:validate)}
            let t=try pinned(scope,access,control:true,validate:validate);try await checked(t,scope,access.origin,validate:validate)
            guard t.commandSubmission()==request.basis,request.matches(store.value(for:t.value.identity)),!ledger.hasPendingText(target:t.value),ledger.controlMatches(scope:scope,access:access,target:t.value),let claim=commands.claim(scope:scope,access:access,request:request,target:t.value) else {return .init("unknown")}
            // No await separates final guards, permanent claim and original send.
            if t.sendCommand(claim.text,request.requestID,request.basis) {commands.submitted(scope:scope,access:access,request:request,mutation:store.clear(ifUnchanged:claim.base))}
            return commands.query(scope:scope,access:access,request:request)
        }catch{return .init("unknown")}
    }
    func submissionState(scope:Scope,origin:RuntimeDraftRead.Origin,validate:()throws->Void) async -> NativeAttachmentSubmission.Reply {
        do {let t=try target(scope,origin,validate:validate);try await checked(t,scope,origin,validate:validate);guard let basis=t.attachmentSubmission(),basis.valid,!ledger.hasPendingText(target:t.value) else {return .init("unavailable")};return .init("available",basis:basis,targetHash:t.value.digest)}catch{return .init("unavailable")}
    }
    func querySubmission(scope:Scope,access:NativeAgentConnection.Access,request:NativeAttachmentSubmission.Request,validate:()throws->Void) async -> NativeAttachmentSubmission.Reply {
        do {try validate();guard let pin=submissionReads[request.requestID],submissions.target(scope:scope,access:access,request:request)==pin.value else {return .init("unknown")};try await checkedProof(pin,scope,access.origin,validate:validate);return submissions.query(scope:scope,access:access,request:request)}catch{return .init("unknown")}
    }
    func prepareSubmission(scope:Scope,access:NativeAgentConnection.Access,request:NativeAttachmentSubmission.Request,text:String,validate:()throws->Void) async -> NativeAttachmentSubmission.Reply {
        do {
            try validate();guard scope==access.scope,request.valid,text.utf8.count<=65536 else {return .init("rejected")}
            if submissions.known(request.requestID) {return await querySubmission(scope:scope,access:access,request:request,validate:validate)}
            let t=try pinned(scope,access,control:true,validate:validate);try await checked(t,scope,access.origin,validate:validate)
            let base=store.value(for:t.value.identity)
            guard base.text.utf8.elementsEqual(text.utf8),request.matches(base),t.attachmentSubmission()==request.basis,!ledger.hasPendingText(target:t.value),ledger.controlMatches(scope:scope,access:access,target:t.value) else {return .init("rejected")}
            guard submissions.prepare(scope:scope,access:access,request:request,target:t.value,base:base) else {return .init("blocked")}
            submissionReads[request.requestID] = .init(value:t.value,snapshot:t.snapshot,current:t.proofReadCurrent,proof:t.proof)
            return submissions.query(scope:scope,access:access,request:request)
        }catch{return .init("unknown")}
    }
    func executeSubmission(scope:Scope,access:NativeAgentConnection.Access,request:NativeAttachmentSubmission.Request,validate:()throws->Void) async -> NativeAttachmentSubmission.Reply {
        do {
            try validate();guard scope==access.scope,request.valid else {return .init("unknown")}
            let old=submissions.query(scope:scope,access:access,request:request)
            guard old.state=="prepared" else {return await querySubmission(scope:scope,access:access,request:request,validate:validate)}
            let t=try pinned(scope,access,control:true,validate:validate);try await checked(t,scope,access.origin,validate:validate)
            guard t.attachmentSubmission()==request.basis,request.matches(store.value(for:t.value.identity)),!ledger.hasPendingText(target:t.value),ledger.controlMatches(scope:scope,access:access,target:t.value),let claim=submissions.claim(scope:scope,access:access,request:request,target:t.value) else {return .init("unknown")}
            // No await separates final guards, permanent claim and original send.
            if t.sendAttachments(claim.text,request.requestID,request.basis) {submissions.submitted(scope:scope,access:access,request:request,mutation:store.clear(ifUnchanged:claim.base))}
            return submissions.query(scope:scope,access:access,request:request)
        }catch{return .init("unknown")}
    }
    func attachmentState(scope:Scope,origin:RuntimeDraftRead.Origin,validate:()throws->Void) async -> NativeAgentAttachments.Reply {
        do {let t=try target(scope,origin,validate:validate);try await checked(t,scope,origin,validate:validate);guard let queue=t.attachmentQueue(),queue.valid else {return .init("unavailable")};return .init("available",queue:queue,targetHash:t.value.digest)}catch{return .init("unavailable")}
    }
    func queryAttachment(scope:Scope,access:NativeAgentConnection.Access,request:NativeAgentAttachments.Request,validate:()throws->Void) async -> NativeAgentAttachments.Reply {
        do {
            try validate();let result=attachments.query(scope:scope,access:access,request:request)
            guard let pin=attachmentReads[request.requestID],attachments.target(scope:scope,access:access,request:request)==pin.value else {return .init("unknown")}
            try await checkedProof(pin,scope,access.origin,validate:validate);return result
        }catch{return .init("unknown")}
    }
    func reserveAttachment(scope:Scope,access:NativeAgentConnection.Access,request:NativeAgentAttachments.Request,validate:()throws->Void) async -> NativeAgentAttachments.Reply {
        do {
            try validate();guard request.valid,request.operation=="pick",scope==access.scope else {return .init("unknown")}
            // Known UUIDs query only; never reopen a picker or reconstruct claim.
            if attachments.known(request.requestID) {let r=await queryAttachment(scope:scope,access:access,request:request,validate:validate);return r.request==nil ? .init("unknown"):.init("known",access:r.access,request:r.request,targetHash:r.targetHash,addedIDs:r.addedIDs,removedID:r.removedID)}
            let t=try pinned(scope,access,control:true,validate:validate);try await checked(t,scope,access.origin,validate:validate)
            guard let queue=t.attachmentQueue(),queue.valid,queue.canPick,ledger.controlMatches(scope:scope,access:access,target:t.value) else {return .init("unavailable")}
            guard attachments.reserve(scope:scope,access:access,request:request,target:t.value) else {return .init("capacity")}
            attachmentTargets[request.requestID]=t;attachmentReads[request.requestID] = .init(value:t.value,snapshot:t.snapshot,current:t.proofReadCurrent,proof:t.proof)
            return .init("reserved",queue:queue,access:access,request:request,targetHash:t.value.digest)
        }catch{return .init("unknown")}
    }
    func removeAttachment(scope:Scope,access:NativeAgentConnection.Access,request:NativeAgentAttachments.Request,validate:()throws->Void) async -> NativeAgentAttachments.Reply {
        do {
            try validate();guard request.valid,request.operation=="remove",scope==access.scope else {return .init("unknown")}
            if attachments.known(request.requestID) {return await queryAttachment(scope:scope,access:access,request:request,validate:validate)}
            let t=try pinned(scope,access,control:true,validate:validate);try await checked(t,scope,access.origin,validate:validate)
            guard let id=request.attachmentID,let queue=t.attachmentQueue(),queue.valid,queue.items.contains(where:{$0.id==id}),ledger.controlMatches(scope:scope,access:access,target:t.value) else {return .init("rejected")}
            guard attachments.reserve(scope:scope,access:access,request:request,target:t.value) else {return .init("capacity")}
            attachmentReads[request.requestID] = .init(value:t.value,snapshot:t.snapshot,current:t.proofReadCurrent,proof:t.proof)
            attachments.removed(scope:scope,access:access,request:request,removed:t.removeAttachment(id))
            return attachments.query(scope:scope,access:access,request:request)
        }catch{return .init("unknown")}
    }
    /// Private trusted Main picker payload; public nativeAgent commands cannot
    /// carry URLs, filenames, bytes or an arbitrary file path.
    func importAttachmentURLs(scope:Scope,access:NativeAgentConnection.Access,admission:NativeAgentConnection.Access,request:NativeAgentAttachments.Request,handle:String,paths:[String],validate:@escaping @MainActor ()throws->Void) async -> NativeAgentAttachments.Reply {
        do {
            try validate();guard request.valid,request.operation=="pick",scope==access.scope,scope==admission.scope,UUID(uuidString:handle) != nil,!paths.isEmpty,paths.count<=8,paths.allSatisfy({$0.hasPrefix("/") && !$0.contains("\0") && $0.utf8.count<=4096}) else {return .init("unknown")}
            guard let t=attachmentTargets[request.requestID],attachments.target(scope:scope,access:access,request:request)==t.value else {return await queryAttachment(scope:scope,access:access,request:request,validate:validate)}
            let fresh=try pinned(scope,admission,control:true,validate:validate);guard fresh.value==t.value else {return .init("unknown")}
            try await checked(t,scope,access.origin,validate:validate)
            guard let queue=t.attachmentQueue(),queue.valid,queue.canPick,ledger.controlMatches(scope:scope,access:admission,target:t.value) else {return .init("unavailable")}
            let payload=RuntimeDraftRead.lengthPrefixedHash([handle]+paths)
            guard attachments.begin(scope:scope,access:access,request:request,target:t.value,payloadHash:payload) else {return await queryAttachment(scope:scope,access:access,request:request,validate:validate)}
            // Starting the original serial job sets Model.loading synchronously.
            // Return its claimed reading state; results are queried, not resent.
            t.importAttachments(paths.map {URL(fileURLWithPath:$0)}, {
                try await self.checked(t,scope,access.origin,validate:validate)
                try self.current(t,scope,access.origin,validate:validate)
            },{[weak self] result in
                self?.attachments.finish(scope:scope,access:access,request:request,result:result)
                self?.attachmentTargets.removeValue(forKey:request.requestID)
            })
            return attachments.query(scope:scope,access:access,request:request)
        }catch{return .init("unknown")}
    }
    func cancelAttachmentPicker(scope:Scope,access:NativeAgentConnection.Access,request:NativeAgentAttachments.Request,validate:()throws->Void)->NativeAgentAttachments.Reply {
        do {try validate();guard scope==access.scope,attachments.target(scope:scope,access:access,request:request) != nil else {return .init("unknown")};attachments.cancelled(scope:scope,access:access,request:request);let result=attachments.query(scope:scope,access:access,request:request);if result.state=="cancelled" {attachmentTargets.removeValue(forKey:request.requestID)};return result}catch{return .init("unknown")}
    }
    func selectionState(scope:Scope,origin:RuntimeDraftRead.Origin,validate:()throws->Void) async -> NativeAgentSelection.Reply {
        do {let t=try target(scope,origin,validate:validate);try await checked(t,scope,origin,validate:validate);guard let view=t.selection(),view.valid else {return .init("unavailable")};return .init("available",view:view,targetHash:t.value.digest)}catch{return .init("unavailable")}
    }
    func executeSelection(scope:Scope,access:NativeAgentConnection.Access,request:NativeAgentSelection.Request,validate:()throws->Void) async -> NativeAgentSelection.Reply {
        do {
            try validate();guard scope==access.scope,request.valid else {return .init("unknown")}
            if selections.known(request.requestID) {return await querySelection(scope:scope,access:access,request:request,validate:validate)}
            let t=try pinned(scope,access,control:true,validate:validate);try await checked(t,scope,access.origin,validate:validate)
            guard let view=t.selection(),view==request.basis,view.valid else {return .init("rejected")}
            try current(t,scope,access.origin,validate:validate)
            // No await after the last Core/source check: permanent UUID claim,
            // then one original Model method. Its Void return is not a receipt.
            guard ledger.controlMatches(scope:scope,access:access,target:t.value) else {return .init("unknown")}
            guard selections.claim(scope:scope,access:access,request:request,target:t.value) else {return .init("capacity")}
            t.select(request)
            return .init("unknown",view:t.selection(),targetHash:t.value.digest,access:access,request:request)
        }catch{return .init("unknown")}
    }
    func querySelection(scope:Scope,access:NativeAgentConnection.Access,request:NativeAgentSelection.Request,validate:()throws->Void) async -> NativeAgentSelection.Reply {
        do {
            let t=try target(scope,access.origin,validate:validate)
            guard selections.original(scope:scope,access:access,request:request,target:t.value) else {return .init("unknown")}
            try await checked(t,scope,access.origin,validate:validate)
            guard let view=t.selection(),view.valid,view.epoch==request.basis.epoch else {return .init("unknown")}
            let business=selections.observation(request,view:view)
            return .init(business==nil ? "unknown":"business",view:view,targetHash:t.value.digest,access:access,request:request,business:business)
        }catch{return .init("unknown")}
    }

    private func currentStopHistory(_ t:HistoryReadPin<NativeAgentStop.Page>,_ scope:Scope,_ origin:RuntimeDraftRead.Origin,validate:()throws->Void)throws {
        try validate();guard scope.valid,origin.valid,origin.kind=="agent_stream" else {throw Failure.unavailable};try t.current(scope,origin)
    }
    private func checkedStopHistory(_ t:HistoryReadPin<NativeAgentStop.Page>,_ scope:Scope,_ origin:RuntimeDraftRead.Origin,validate:()throws->Void) async throws {
        try currentStopHistory(t,scope,origin,validate:validate)
        let snapshot=try await t.snapshot();try currentStopHistory(t,scope,origin,validate:validate)
        guard NativeAgentConnection.permitsRead(origin,snapshot:snapshot) else {throw Failure.unavailable}
    }
    func stopState(scope:Scope,origin:RuntimeDraftRead.Origin,validate:()throws->Void)->NativeAgentStop.Reply {
        do {let t=try target(scope,origin,validate:validate);try current(t,scope,origin,validate:validate);guard let offer=t.stopOffer(),offer.valid else {return .init("empty")};return .init("available",offer:offer,targetHash:t.value.controlIdentity)}catch{return .init("unavailable")}
    }
    func executeStop(scope:Scope,access:NativeAgentConnection.Access,request:NativeAgentStop.Request,validate:()throws->Void) async -> NativeAgentStop.Reply {
        do {
            try validate();guard scope==access.scope,request.valid else {return .init("unknown")}
            if let cached=stops.cached(scope:scope,access:access,request:request) {return cached}
            guard !stops.known(request.requestID),access.expires>Date().timeIntervalSince1970 else {return .init("unknown")}
            let t=try pinned(scope,access,control:true,validate:validate);try await checked(t,scope,access.origin,validate:validate)
            guard let page=try await t.stopHistory(access.origin,request.basis.epoch,nil),page.permits(request.basis) else {return .init("rejected")}
            // A Core-only source/birth change during the final history await
            // must not be hidden by still-current Native Model metadata.
            try await checked(t,scope,access.origin,validate:validate)
            try current(t,scope,access.origin,validate:validate)
            guard let offer=t.stopOffer(),offer==request.basis else {return .init("rejected")}
            // Same actor turn: exact original owner/Model/wire -> permanent
            // claim -> one original Model.cancel invocation, with no await.
            guard ledger.controlMatches(scope:scope,access:access,target:t.value) else {return .init("unknown")}
            guard stops.claim(scope:scope,access:access,request:request,target:t.value) else {return stops.cached(scope:scope,access:access,request:request) ?? .init("blocked")}
            stopTargets[request.requestID] = .init(value:t.value,snapshot:t.snapshot,current:t.stopReadCurrent,history:t.stopHistory)
            stops.attempted(scope:scope,access:access,request:request,invoked:t.cancelStop(request))
            return stops.cached(scope:scope,access:access,request:request) ?? .init("unknown")
        }catch{return .init("unknown")}
    }
    func queryStop(scope:Scope,access:NativeAgentConnection.Access,request:NativeAgentStop.Request,validate:()throws->Void) async -> NativeAgentStop.Reply {
        do {
            try validate();guard let cached=stops.cached(scope:scope,access:access,request:request),let t=stopTargets[request.requestID],stops.target(scope:scope,access:access,request:request)==t.value else {return .init("unknown")}
            try await checkedStopHistory(t,scope,access.origin,validate:validate)
            guard let page=try await t.history(access.origin,request.basis.epoch,nil),page.observation.epoch==request.basis.epoch,let sequence=UInt64(page.observation.sequence),sequence>=UInt64(request.basis.turnSequence)!,sequence>=UInt64(request.basis.ongoingSequence)! else {return .init("unknown")}
            try await checkedStopHistory(t,scope,access.origin,validate:validate)
            try currentStopHistory(t,scope,access.origin,validate:validate)
            return .init("observed",access:access,request:request,dispatch:cached.dispatch,observation:page.observation,targetHash:t.value.controlIdentity)
        }catch{return .init("unknown")}
    }

    /// Only the original Model's current ordinary question; never prepares it.
    func questionState(scope:Scope,origin:RuntimeDraftRead.Origin,validate:()throws->Void)->NativeAgentQuestion.Reply {
        do {let t=try target(scope,origin,validate:validate);try current(t,scope,origin,validate:validate);guard let offer=t.question(),offer.valid else {return .init("empty")};return .init("available",offer:offer)}catch{return .init("unavailable")}
    }
    func executeQuestion(scope:Scope,access:NativeAgentConnection.Access,request:NativeAgentQuestion.Request,validate:()throws->Void) async -> NativeAgentQuestion.Reply {
        do {
            try validate();guard scope==access.scope,request.valid else {return .init("unknown")}
            if let cached=questions.cached(scope:scope,access:access,request:request) {return cached}
            guard !questions.known(request.requestID),access.expires>Date().timeIntervalSince1970 else {return .init("unknown")}
            let t=try pinned(scope,access,control:true,validate:validate);try await checked(t,scope,access.origin,validate:validate)
            guard let first=try await t.questionHistory(access.origin,request.epoch,nil),first.epoch==request.epoch else {return .init("unknown")}
            try await checked(t,scope,access.origin,validate:validate)
            guard let page=try await t.questionHistory(access.origin,request.epoch,nil),page.epoch==request.epoch else {return .init("unknown")}
            // The Core source/birth may change while the final history read
            // suspends, before Native metadata or the Model learns that fact.
            try await checked(t,scope,access.origin,validate:validate)
            try current(t,scope,access.origin,validate:validate)
            guard let offer=t.question(),request.matches(offer),first.permits(request,offer:offer),page.permits(request,offer:offer) else {return .init("rejected")}
            // Final exact owner/Model/wire checks, permanent UUID claim and the
            // original Model.answer wrapper have no suspension between them.
            guard ledger.controlMatches(scope:scope,access:access,target:t.value) else {return .init("unknown")}
            guard questions.claim(scope:scope,access:access,request:request,target:t.value,after:page.sequence) else {return questions.cached(scope:scope,access:access,request:request) ?? .init("capacity")}
            questionTargets[request.requestID] = .init(value:t.value,snapshot:t.snapshot,current:t.questionReadCurrent,history:t.questionHistory)
            questions.dispatched(scope:scope,access:access,request:request,written:t.answerQuestion(request))
            return questions.cached(scope:scope,access:access,request:request) ?? .init("unknown")
        }catch{return .init("unknown")}
    }
    func queryQuestion(scope:Scope,access:NativeAgentConnection.Access,request:NativeAgentQuestion.Request,validate:()throws->Void) async -> NativeAgentQuestion.Reply {
        do {
            try validate();guard let cached=questions.cached(scope:scope,access:access,request:request) else {return .init("unknown")}
            guard let t=questionTargets[request.requestID],questions.target(scope:scope,access:access,request:request)==t.value,let baseline=questions.baseline(scope:scope,access:access,request:request) else {return .init("unknown")}
            try await checkedQuestionHistory(t,scope,access.origin,validate:validate)
            if cached.observation != nil {return cached}
            var before:UInt64?,found:[String:NativeAgentQuestion.Observation]=[:],covered=false,replaced=false
            // Require coverage back to the actual dispatch baseline. A newer
            // reuse of a business ID or a truncated page never proves this card.
            for _ in 0..<4 {
                guard let page=try await t.history(access.origin,request.epoch,before),page.epoch==request.epoch else {return .init("unknown")}
                try await checkedQuestionHistory(t,scope,access.origin,validate:validate)
                for o in page.observations(request,after:baseline) {found[o.sequence]=o}
                replaced = replaced || page.replaces(request,after:baseline)
                if page.before==nil || page.before!<=baseline {covered=true;break}
                guard let next=page.before,next>0,before.map({next<$0}) ?? true else {break};before=next
            }
            try currentQuestionHistory(t,scope,access.origin,validate:validate)
            return questions.observe(scope:scope,access:access,request:request,target:t.value,observation:covered && !replaced && found.count==1 ? found.values.first:nil)
        }catch{return .init("unknown")}
    }

    /// Metadata from the actual Model, not a new authorization or consumption
    /// receipt. An unavailable/unopened Model is never created by this read.
    func approvalState(scope:Scope,origin:RuntimeDraftRead.Origin,validate:()throws->Void)->NativeAgentApproval.Reply {
        do {let t=try target(scope,origin,validate:validate);try current(t,scope,origin,validate:validate);guard let offer=t.approval(),offer.valid else {return .init("empty")};return .init("available",offer:offer)}catch{return .init("unavailable")}
    }
    func executeApproval(scope:Scope,access:NativeAgentConnection.Access,request:NativeAgentApproval.Request,validate:()throws->Void) async -> NativeAgentApproval.Reply {
        do {
            try validate();guard scope==access.scope,request.valid else {return .init("unknown")}
            if let cached=approvals.cached(scope:scope,access:access,request:request) {return cached}
            guard !approvals.known(request.requestID),access.expires>Date().timeIntervalSince1970 else {return .init("unknown")}
            let t=try pinned(scope,access,control:true,validate:validate);try await checked(t,scope,access.origin,validate:validate)
            guard let page=try await t.approvalHistory(access.origin,request.epoch,nil),page.epoch==request.epoch else {return .init("unknown")}
            try await checked(t,scope,access.origin,validate:validate)
            guard let offer=t.approval(),request.matches(offer),page.permits(request) else {return .init("rejected")}
            try current(t,scope,access.origin,validate:validate)
            // No await between final real owner/Model/wire validation, permanent
            // UUID claim and the original Model.decide wrapper. A false/throwing
            // transport may be partial and remains unknown; never retry it.
            guard ledger.controlMatches(scope:scope,access:access,target:t.value) else {return .init("unknown")}
            guard approvals.claim(scope:scope,access:access,request:request,target:t.value,after:page.sequence) else {return approvals.cached(scope:scope,access:access,request:request) ?? .init("capacity")}
            approvalTargets[request.requestID] = .init(value:t.value,snapshot:t.snapshot,current:t.approvalReadCurrent,history:t.approvalHistory)
            approvals.dispatched(scope:scope,access:access,request:request,written:t.decideApproval(request))
            return approvals.cached(scope:scope,access:access,request:request) ?? .init("unknown")
        }catch{return .init("unknown")}
    }
    func queryApproval(scope:Scope,access:NativeAgentConnection.Access,request:NativeAgentApproval.Request,validate:()throws->Void) async -> NativeAgentApproval.Reply {
        do {
            try validate();guard let cached=approvals.cached(scope:scope,access:access,request:request) else {return .init("unknown")}
            if cached.observation != nil {approvalTargets.removeValue(forKey:request.requestID);return cached}
            guard let t=approvalTargets[request.requestID],approvals.target(scope:scope,access:access,request:request)==t.value,let baseline=approvals.baseline(scope:scope,access:access,request:request) else {return .init("unknown")}
            try await checkedApprovalHistory(t,scope,access.origin,validate:validate)
            var before:UInt64?,proof:NativeAgentApproval.Observation?
            // Bounded reads only. A result outside these original pages stays
            // unknown; a missing result is never absence/permission to replay.
            for _ in 0..<4 {
                guard let page=try await t.history(access.origin,request.epoch,before),page.epoch==request.epoch else {return .init("unknown")}
                try await checkedApprovalHistory(t,scope,access.origin,validate:validate)
                if let found=page.observation(request,after:baseline) {proof=found;break}
                guard let next=page.before,next>0,before.map({next<$0}) ?? true,next>baseline else {break};before=next
            }
            try currentApprovalHistory(t,scope,access.origin,validate:validate)
            let reply=approvals.observe(scope:scope,access:access,request:request,target:t.value,observation:proof)
            // The permanent scalar UUID claim and cached business observation
            // remain; neither requires a history Core pin once resolved.
            if reply.observation != nil {approvalTargets.removeValue(forKey:request.requestID)}
            return reply
        }catch{return .init("unknown")}
    }

    private struct Invalid:Error {}
    private func object(_ raw:Any?,fields:Set<String>)throws->[String:Any] {
        guard let v=raw as? [String:Any],Set(v.keys)==fields else {throw Invalid()};return v
    }
    private func decode<T:Decodable>(_ type:T.Type,_ raw:[String:Any])throws->T {try JSONDecoder().decode(type,from:JSONSerialization.data(withJSONObject:raw))}
    private func hex(_ raw:String)->Bool {raw.utf8.count==64 && raw.utf8.allSatisfy {(48...57).contains($0)||(97...102).contains($0)}}
    private func decimal(_ raw:String,positive:Bool=false)->Bool {UInt64(raw).map {String($0)==raw && (!positive || $0>0)} ?? false}
    private func origin(_ raw:Any?)throws->RuntimeDraftRead.Origin {
        let v=try object(raw,fields:["protocol","machine","source","session","created","kind"])
        _ = try object(v["source"],fields:["protocol","resource","root","incarnation"])
        let origin=try decode(RuntimeDraftRead.Origin.self,v)
        guard origin.valid,origin.kind=="agent_stream",origin.created<=9_007_199_254_740_991 else {throw Invalid()};return origin
    }
    private func access(_ raw:Any?)throws->NativeAgentConnection.Access {
        let v=try object(raw,fields:["format","kind","accessID","sequence","scope","origin","nativeID","created","connectionGeneration","targetHash","storeEpoch","baseVersion","expires","seal"])
        _ = try object(v["scope"],fields:["nativeEpoch","resource","client","window","document","source","workspace"])
        let origin=try origin(v["origin"]),a=try decode(NativeAgentConnection.Access.self,v)
        guard a.format==1,a.kind=="native-agent-connection",a.scope.valid,a.created==origin.created,a.origin==origin,
              UUID(uuidString:a.accessID) != nil,UUID(uuidString:a.storeEpoch) != nil,
              RuntimeDraftRead.token(a.nativeID),decimal(a.sequence,positive:true),decimal(a.connectionGeneration,positive:true),decimal(a.baseVersion),a.expires.isFinite,
              hex(a.targetHash),hex(a.seal) else {throw Invalid()};return a
    }
    private func ticket(_ raw:Any?)throws->NativeAgentConnection.Ticket {
        let v=try object(raw,fields:["access","requestID","textHash","baseline"]);_ = try access(v["access"])
        _ = try object(v["baseline"],fields:["epoch","sequence"])
        let ticket=try decode(NativeAgentConnection.Ticket.self,v)
        guard UUID(uuidString:ticket.requestID) != nil,hex(ticket.textHash),RuntimeDraftRead.token(ticket.baseline.epoch),decimal(ticket.baseline.sequence) else {throw Invalid()};return ticket
    }
    private func projection<T:Encodable>(_ value:T)->[String:Any] {
        (try? JSONSerialization.jsonObject(with:JSONEncoder().encode(value))) as? [String:Any] ?? [:]
    }
    /// Independent finite IPC schema. No generic Model method, broker request,
    /// raw Native ID, socket path or caller-supplied proof can enter here.
    func handleAttachmentPicker(scope:Scope,command:[String:Any],validate:@escaping @MainActor ()throws->Void) async -> [String:Any] {
        do {
            try validate();guard let action=command["action"] as? String,["selected","cancelled"].contains(action) else {throw Invalid()}
            _ = try object(command,fields:action=="selected" ? ["action","access","admission","request","handle","paths"]:["action","access","request"])
            let a=try access(command["access"]),raw=try object(command["request"],fields:["requestID","operation","attachmentID"]),r=try decode(NativeAgentAttachments.Request.self,raw)
            guard r.valid,r.operation=="pick" else {throw Invalid()}
            if action=="cancelled" {return projection(cancelAttachmentPicker(scope:scope,access:a,request:r,validate:validate))}
            guard let handle=command["handle"] as? String,let paths=command["paths"] as? [String] else {throw Invalid()}
            return projection(await importAttachmentURLs(scope:scope,access:a,admission:try access(command["admission"]),request:r,handle:handle,paths:paths,validate:validate))
        }catch{return projection(NativeAgentAttachments.Reply("unknown"))}
    }
    func handle(scope:Scope,command:[String:Any],validate:@escaping @MainActor ()throws->Void) async -> [String:Any] {
        let action=command["action"] as? String ?? "",editing=action.hasPrefix("native-agent-edit-")
        if action.hasPrefix("native-agent-selection-") {
            do {
                try validate();guard scope.valid,let data=try? JSONSerialization.data(withJSONObject:command),data.count<=131072 else {throw Invalid()}
                if action=="native-agent-selection-state" {_ = try object(command,fields:["action","origin"]);return projection(await selectionState(scope:scope,origin:try origin(command["origin"]),validate:validate))}
                guard ["native-agent-selection-execute","native-agent-selection-query"].contains(action) else {throw Invalid()}
                _ = try object(command,fields:["action","access","request"])
                let raw=try object(command["request"],fields:["requestID","operation","value","basis"]),request=try decode(NativeAgentSelection.Request.self,raw)
                _ = try object(raw["basis"],fields:["epoch","model","effort","permission","models","efforts","permissions","enabled","turnPending","runtimePending","busy","ongoing","configuring","catalogLoading","modelSequence","permissionSequence","errorSequence","catalogSequence","errorControl"])
                guard request.valid else {throw Invalid()};let a=try access(command["access"])
                return projection(action=="native-agent-selection-execute" ? await executeSelection(scope:scope,access:a,request:request,validate:validate):await querySelection(scope:scope,access:a,request:request,validate:validate))
            }catch{return projection(NativeAgentSelection.Reply("unknown"))}
        }
        if action.hasPrefix("native-agent-command-") {
            do {
                if action=="native-agent-command-state" {_ = try object(command,fields:["action","origin"]);return projection(await commandState(scope:scope,origin:try origin(command["origin"]),validate:validate))}
                _ = try object(command,fields:action=="native-agent-command-prepare" ? ["action","access","request","text"]:["action","access","request"])
                let raw=try object(command["request"],fields:["requestID","storeEpoch","storeVersion","rawHash","textHash","basis"]),r=try decode(NativeCommandSubmission.Request.self,raw),a=try access(command["access"])
                _ = try object(raw["basis"],fields:["queueEpoch","queueRevision","contentHash","epoch","sessionSequence","turnSequence","ids","busy","expectedTurn"])
                guard r.valid else {throw Invalid()}
                if action=="native-agent-command-query" {return projection(await queryCommand(scope:scope,access:a,request:r,validate:validate))}
                if action=="native-agent-command-execute" {return projection(await executeCommand(scope:scope,access:a,request:r,validate:validate))}
                guard action=="native-agent-command-prepare",let text=command["text"] as? String else {throw Invalid()}
                return projection(await prepareCommand(scope:scope,access:a,request:r,text:text,validate:validate))
            }catch{return projection(NativeCommandSubmission.Reply("unknown"))}
        }
        if action.hasPrefix("native-agent-submission-") {
            do {
                if action=="native-agent-submission-state" {_ = try object(command,fields:["action","origin"]);return projection(await submissionState(scope:scope,origin:try origin(command["origin"]),validate:validate))}
                _ = try object(command,fields:action=="native-agent-submission-prepare" ? ["action","access","request","text"]:["action","access","request"])
                let raw=try object(command["request"],fields:["requestID","storeEpoch","storeVersion","rawHash","textHash","basis"]),r=try decode(NativeAttachmentSubmission.Request.self,raw),a=try access(command["access"])
                _ = try object(raw["basis"],fields:["queueEpoch","queueRevision","contentHash","epoch","sessionSequence","turnSequence","ids","busy","expectedTurn"])
                guard r.valid else {throw Invalid()}
                if action=="native-agent-submission-query" {return projection(await querySubmission(scope:scope,access:a,request:r,validate:validate))}
                if action=="native-agent-submission-execute" {return projection(await executeSubmission(scope:scope,access:a,request:r,validate:validate))}
                guard action=="native-agent-submission-prepare",let text=command["text"] as? String else {throw Invalid()}
                return projection(await prepareSubmission(scope:scope,access:a,request:r,text:text,validate:validate))
            }catch{return projection(NativeAttachmentSubmission.Reply("unknown"))}
        }
        if action.hasPrefix("native-agent-attachment-") {
            do {
                try validate()
                if action=="native-agent-attachment-state" {_ = try object(command,fields:["action","origin"]);return projection(await attachmentState(scope:scope,origin:try origin(command["origin"]),validate:validate))}
                guard ["native-agent-attachment-reserve","native-agent-attachment-remove","native-agent-attachment-query"].contains(action) else {throw Invalid()}
                _ = try object(command,fields:["action","access","request"]);let raw=try object(command["request"],fields:["requestID","operation","attachmentID"]),request=try decode(NativeAgentAttachments.Request.self,raw),a=try access(command["access"])
                guard request.valid else {throw Invalid()}
                if action=="native-agent-attachment-query" {return projection(await queryAttachment(scope:scope,access:a,request:request,validate:validate))}
                if action=="native-agent-attachment-reserve" {return projection(await reserveAttachment(scope:scope,access:a,request:request,validate:validate))}
                return projection(await removeAttachment(scope:scope,access:a,request:request,validate:validate))
            }catch{return projection(NativeAgentAttachments.Reply("unknown"))}
        }
        if action.hasPrefix("native-agent-stop-") {
            do {
                try validate();guard scope.valid,let data=try? JSONSerialization.data(withJSONObject:command),data.count<=16384 else {throw Invalid()}
                if action=="native-agent-stop-state" {_ = try object(command,fields:["action","origin"]);return projection(stopState(scope:scope,origin:try origin(command["origin"]),validate:validate))}
                guard ["native-agent-stop-execute","native-agent-stop-query"].contains(action) else {throw Invalid()}
                _ = try object(command,fields:["action","access","request"])
                let raw=try object(command["request"],fields:["requestID","basis"])
                _ = try object(raw["basis"],fields:["epoch","turnSequence","ongoingSequence","busy","ongoing"])
                let r=try decode(NativeAgentStop.Request.self,raw),a=try access(command["access"]);guard r.valid else {throw Invalid()}
                return projection(action=="native-agent-stop-execute" ? await executeStop(scope:scope,access:a,request:r,validate:validate):await queryStop(scope:scope,access:a,request:r,validate:validate))
            }catch{return projection(NativeAgentStop.Reply("unknown"))}
        }
        if action.hasPrefix("native-agent-question-") {
            do {
                try validate();guard scope.valid,let data=try? JSONSerialization.data(withJSONObject:command),data.count<=131072 else {throw Invalid()}
                if action=="native-agent-question-state" {_ = try object(command,fields:["action","origin"]);return projection(questionState(scope:scope,origin:try origin(command["origin"]),validate:validate))}
                guard ["native-agent-question-execute","native-agent-question-query"].contains(action) else {throw Invalid()}
                _ = try object(command,fields:["action","access","request"])
                let raw=try object(command["request"],fields:["requestID","questionID","sequence","epoch","answers"]),request=try decode(NativeAgentQuestion.Request.self,raw)
                guard request.valid else {throw Invalid()};let a=try access(command["access"])
                return projection(action=="native-agent-question-execute" ? await executeQuestion(scope:scope,access:a,request:request,validate:validate):await queryQuestion(scope:scope,access:a,request:request,validate:validate))
            }catch{return projection(NativeAgentQuestion.Reply("unknown"))}
        }
        if action.hasPrefix("native-agent-approval-") {
            do {
                try validate()
                if action=="native-agent-approval-state" {_ = try object(command,fields:["action","origin"]);return projection(approvalState(scope:scope,origin:try origin(command["origin"]),validate:validate))}
                guard ["native-agent-approval-execute","native-agent-approval-query"].contains(action) else {throw Invalid()}
                _ = try object(command,fields:["action","access","request"])
                let raw=try object(command["request"],fields:["requestID","approvalID","sequence","epoch","decision"]),request=try decode(NativeAgentApproval.Request.self,raw)
                guard request.valid else {throw Invalid()};let a=try access(command["access"])
                return projection(action=="native-agent-approval-execute" ? await executeApproval(scope:scope,access:a,request:request,validate:validate):await queryApproval(scope:scope,access:a,request:request,validate:validate))
            }catch{return projection(NativeAgentApproval.Reply("unknown"))}
        }
        do {
            try validate();guard scope.valid,let data=try? JSONSerialization.data(withJSONObject:command,options:.withoutEscapingSlashes),data.count<=131072 else {throw Invalid()}
            if action=="native-agent-unobserve" {_ = try object(command,fields:["action","origin"]);return projection(unobserve(scope:scope,origin:try origin(command["origin"]),validate:validate))}
            if action=="native-agent-observe" {
                _ = try object(command,fields:["action","origin","cursor"]);let origin=try origin(command["origin"]),cursor:NativeAgentLiveRelay.Cursor?
                if command["cursor"] is NSNull {cursor=nil}else {
                    let raw=try object(command["cursor"],fields:["epoch","sequence"]),decoded=try decode(NativeAgentLiveRelay.Cursor.self,raw)
                    guard UUID(uuidString:decoded.epoch) != nil,decimal(decoded.sequence) else {throw Invalid()};cursor=decoded
                }
                return projection(observe(scope:scope,origin:origin,cursor:cursor,validate:validate))
            }
            if action=="native-agent-control-read" {_ = try object(command,fields:["action","origin"]);return projection(await controlRead(scope:scope,origin:try origin(command["origin"]),validate:validate))}
            if ["native-agent-acquire","native-agent-describe","native-agent-read"].contains(action) {
                _ = try object(command,fields:["action","origin"]);let origin=try origin(command["origin"])
                if action=="native-agent-describe" {return projection(NativeAgentConnection.Reply(describe(scope:scope,origin:origin,validate:validate)))}
                return projection(action=="native-agent-acquire" ? await acquire(scope:scope,origin:origin,validate:validate):await read(scope:scope,origin:origin,validate:validate))
            }
            if ["native-agent-prepare","native-agent-prepare-steer","native-agent-prepare-query","native-agent-edit-set","native-agent-edit-query","native-agent-edit-ack"].contains(action) {
                let fields:Set<String>=action=="native-agent-prepare-steer" ? ["action","access","text","basis"]:["native-agent-prepare","native-agent-edit-set"].contains(action) ? ["action","access","text"]:action=="native-agent-edit-ack" ? ["action","access","receiptDigest"]:["action","access"]
                _ = try object(command,fields:fields);let access=try access(command["access"])
                if action=="native-agent-prepare-query" {return projection(preparationQuery(scope:scope,access:access,validate:validate))}
                if action=="native-agent-edit-query" {return projection(editQuery(scope:scope,access:access,validate:validate))}
                if action=="native-agent-edit-ack" {guard let digest=command["receiptDigest"] as? String,hex(digest) else {throw Invalid()};return projection(editAck(scope:scope,access:access,digest:digest,validate:validate))}
                guard let text=command["text"] as? String,text.utf8.count<=65536 else {throw Invalid()}
                if action=="native-agent-prepare-steer" {
                    let raw=try object(command["basis"],fields:["epoch","sessionSequence","turnSequence"]),basis=try decode(NativeAgentConnection.SteerBasis.self,raw)
                    guard basis.valid else {throw Invalid()};return projection(await prepare(scope:scope,access:access,text:text,steer:basis,validate:validate))
                }
                if action=="native-agent-prepare" {return projection(await prepare(scope:scope,access:access,text:text,validate:validate))}
                return projection(await edit(scope:scope,access:access,text:text,validate:validate))
            }
            guard ["native-agent-execute","native-agent-query","native-agent-clear","native-agent-ack"].contains(action) else {throw Invalid()}
            _ = try object(command,fields:action=="native-agent-ack" ? ["action","ticket","receiptDigest"]:["action","ticket"])
            let ticket=try ticket(command["ticket"])
            switch action {
            case "native-agent-execute":return projection(await executePrepared(scope:scope,ticket:ticket,validate:validate))
            case "native-agent-query":return projection(await query(scope:scope,ticket:ticket,validate:validate))
            case "native-agent-clear":return projection(await clear(scope:scope,ticket:ticket,validate:validate))
            default:guard let digest=command["receiptDigest"] as? String,hex(digest) else {throw Invalid()};return projection(ack(scope:scope,ticket:ticket,digest:digest,validate:validate))
            }
        }catch{if ["native-agent-observe","native-agent-unobserve"].contains(action) {return projection(ObserveReply.unavailable("invalid"))};return editing ? projection(NativeAgentConnection.EditReply("unknown")):projection(NativeAgentConnection.Reply(["native-agent-acquire","native-agent-describe","native-agent-read"].contains(action) ? "unavailable":"unknown"))}
    }
}
