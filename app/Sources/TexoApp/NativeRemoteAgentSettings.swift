import TexoCore
import CoreFoundation
import CryptoKit
import Foundation

/// Presentation adapter for the ORIGINAL remote configuration ViewModel and
/// live stream. No file/CLI/SSH/store authority is available here.
@MainActor final class NativeRemoteAgentSettings {
    typealias Scope = NativeAgentConnection.Scope
    struct Target {
        let id, recovery, machine, session, cwd: String
        let created: UInt64
        let remote: Bool
        let runtimeEpoch: String?
        let supportsReceipts: Bool
        let receipt: @MainActor (String) -> CtxAgentConfigurationReceipt?
        let query: @MainActor (String) -> Void
        let configuration: CtxAgentConfigurationInfo?
        let models: [String]
        let connected, canSave, canFetch, loading: Bool
        let source: @MainActor (RuntimeDraftRead.Origin?) async throws -> String
        let apply: @MainActor (CtxAgentConfigurationViewModel, String?) -> Bool
        let refresh: @MainActor () -> Void
    }
    @MainActor private final class Form {
        let id = UUID().uuidString.lowercased()
        let scope: Scope, target: String, source: String
        let pinned: Target
        let model: CtxAgentConfigurationViewModel
        var revision = 0, closed = false
        var operation: String?
        init(scope: Scope, target: Target, source: String) {
            self.scope=scope;self.target=target.id;self.source=source;self.pinned=target
            model=CtxAgentConfigurationViewModel(configuration:target.configuration,availableModels:target.models)
        }
    }
    private struct Operation { let target, fingerprint: String; var outcome: String; let runtime: String?; let started: Date }
    private let targets: @MainActor (Scope) throws -> [Target]
    private var forms: [String: Form] = [:]
    // Only public UUID/fingerprint/outcome, Native-process lifetime. Closing a
    // document never clears an accepted or uncertain original operation.
    private var operations: [String: Operation] = [:]
    init(targets: @escaping @MainActor (Scope) throws -> [Target]) { self.targets=targets }
    static func sourcePin(_ snapshot:RuntimeDraftRead.Snapshot,session:String,created:UInt64,expected:RuntimeDraftRead.Origin?=nil) throws -> String {
        if let expected {guard expected.valid,expected.kind=="agent_stream",expected.source==snapshot.source,expected.session==session,expected.created==created else {throw CocoaError(.fileReadUnknown)}}
        let rows=snapshot.sessions.filter{$0.session==session}
        guard snapshot.source.valid,rows.count==1,let row=rows.first,row.created==created,!row.archived,row.kind=="agent_stream",
              let admission=row.host,RuntimeDraftRead.token(admission) else {throw CocoaError(.fileReadUnknown)}
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
        return RuntimeDraftRead.hash(try encoder.encode(snapshot.source)+Data((String(admission.utf8.count)+":"+admission).utf8))
    }
    private func invalid() -> CocoaError { CocoaError(.coderInvalidValue) }
    private func keys(_ v:[String:Any],_ expected:Set<String>) throws {guard Set(v.keys)==expected else {throw invalid()}}
    private func text(_ v:Any?,max:Int=4096) throws -> String {guard let s=v as? String,s.utf8.count<=max,!s.contains("\0") else {throw invalid()};return s}
    private func uuid(_ v:Any?) throws -> String {let s=try text(v,max:36);guard UUID(uuidString:s) != nil else {throw invalid()};return s.lowercased()}
    private func object<T:Encodable>(_ v:T) throws -> Any {try JSONSerialization.jsonObject(with:JSONEncoder().encode(v))}
    private func current(_ f:Form) throws -> Target {guard let t=try targets(f.scope).first(where:{$0.id==f.target}) else {throw invalid()};return t}
    private func unresolved(_ target:String) -> String? {operations.first(where:{$0.value.target==target && ["pending","unknown"].contains($0.value.outcome)})?.key}
    private func review(_ v:CtxAgentReviewSettings,global:Bool,model:CtxAgentConfigurationViewModel) -> [String:Any] {
        ["valid":global ? v.validGlobal:v.valid,"hasModelOverride":v.hasModelOverride,"hasCustomParameters":v.hasCustomParameters,
         "modelLabel":v.modelLabel(currentProvider:model.provider,groups:model.reviewGroups) as Any? ?? NSNull(),
         "validationMessage":v.validationMessage(global:global) as Any? ?? NSNull()]
    }
    private func projection(_ f:Form,_ target:Target?) throws -> [String:Any] {
        let m=f.model
        if let target {m.configuration=target.configuration;m.availableModels=target.models}
        let request=f.operation ?? unresolved(f.pinned.recovery)
        if let request,let operation=operations[request],operation.outcome=="pending",Date().timeIntervalSince(operation.started)>20 {operations[request]?.outcome="unknown"}
        if let request,let receipt=target?.receipt(request),let old=operations[request],receipt.runtimeEpoch==old.runtime,receipt.sessionID==f.pinned.session,
           !["completed","rejected"].contains(old.outcome) {
            operations[request]?.outcome=receipt.outcome=="applied" ? "completed":receipt.outcome
        }
        let usable=target != nil && !f.closed
        let pending=request.flatMap{operations[$0]?.outcome} == "pending"
        let outcome=request.flatMap{operations[$0]?.outcome}
        let unresolved=outcome=="pending" || outcome=="unknown"
        let status=outcome=="completed" ? L10n.tr("Saved and applied on the execution machine."):outcome=="rejected" ? L10n.tr("The original request did not run. Check before saving again."):unresolved ? (f.pinned.supportsReceipts ? L10n.tr("Checking the original save request. After disconnection, only the original request ID is checked."):L10n.tr("Save status is unknown. This remote has no separate request receipts. Check the configuration on the execution machine.")):(usable ? "":L10n.tr("The original session or source has changed. Close this window and select it again."))
        let fallback=m.modelID.isEmpty && m.provider.hasPrefix("opencode-") ? CtxAgentConfigurationInfo.defaultModel(m.provider):m.modelID.trimmingCharacters(in:.whitespacesAndNewlines)
        var p:[String:Any] = ["format":1,"editor":f.id,"revision":f.revision,"closed":f.closed,
            "provider":m.provider,"baseURL":m.baseURL,"model":m.modelID,"currentMainModel":fallback,
            "models":target?.models ?? m.availableModels,"manual":true,"loaded":m.configuration != nil,"busy":pending,
            "canKeepKey":m.canKeepKey,"canSave":usable && target?.canSave == true && m.valid && !unresolved,
            "canFetch":usable && target?.canFetch == true && !unresolved,
            "usesGoPreset":m.provider.hasPrefix("opencode-") && m.baseURL == CtxAgentConfigurationInfo.defaultURL(m.provider),
            "supportsGlobalReview":m.configuration?.supportsGlobalPermissionReview == true,"status":status,
            "catalogStatus":target?.loading == true ? "Fetching available models from the machine…":L10n.tr("Refresh the saved provider catalog for the original session. You can enter a model ID manually for an unsaved provider."),
            "permissionReview":try object(m.permissionReview),"globalPermissionReview":try object(m.globalPermissionReview),
            "review":review(m.permissionReview,global:false,model:m),"globalReview":review(m.globalPermissionReview,global:true,model:m),
            "reviewGroups":m.reviewGroups.map{["id":$0.id,"provider":$0.provider,"baseURL":$0.baseURL,"title":$0.title,"models":$0.models,"preferredModel":$0.preferredModel] as [String:Any]}]
        if let request {p["operation"]=["requestID":request,"outcome":operations[request]?.outcome ?? "unknown"]}
        return ["target":f.target,"supportsReceipts":f.pinned.supportsReceipts,"projection":p]
    }
    private func reply(_ scope:Scope,form:Form?=nil) throws -> [String:Any] {
        let all=try targets(scope)
        var value:[String:Any] = ["format":1,"targets":all.filter{$0.remote || $0.id==form?.target}.map{["id":$0.id,"machine":$0.machine,"session":$0.session,"cwd":$0.cwd,"available":$0.connected && $0.configuration != nil && ($0.canSave || unresolved($0.recovery) != nil),"supportsReceipts":$0.supportsReceipts] as [String:Any]}]
        if let form {value["form"]=try projection(form,all.first(where:{$0.id==form.target}))}
        return value
    }
    func retire(client:String) {for f in forms.values where f.scope.client==client {f.closed=true;f.model.apiKey=""}}
    func handle(_ scope:Scope,command:[String:Any],validate:@escaping @MainActor () throws -> Void) async throws -> [String:Any] {
        try validate();guard scope.valid else {throw invalid()}
        let action=try text(command["action"],max:16)
        if action=="list" {try keys(command,["action"]);return try reply(scope)}
        if action=="open" || action=="open-origin" {
            let expected:RuntimeDraftRead.Origin?,target:Target
            let all=try targets(scope)
            if action=="open" {
                try keys(command,["action","target"]);let id=try text(command["target"],max:64)
                guard let found=all.first(where:{$0.id==id && $0.remote}) else {throw invalid()};target=found;expected=nil
            } else {
                try keys(command,["action","origin","runtimeEpoch"])
                guard let raw=command["origin"] as? [String:Any],Set(raw.keys)==["protocol","machine","source","session","created","kind"],
                      let source=raw["source"] as? [String:Any],Set(source.keys)==["protocol","resource","root","incarnation"] else {throw invalid()}
                let origin=try JSONDecoder().decode(RuntimeDraftRead.Origin.self,from:JSONSerialization.data(withJSONObject:raw))
                guard origin.valid,origin.kind=="agent_stream",origin.created<=9_007_199_254_740_991 else {throw invalid()}
                let runtime=command["runtimeEpoch"] is NSNull ? nil:try text(command["runtimeEpoch"],max:256)
                let matches=all.filter{$0.machine==origin.machine && $0.session==origin.session && $0.created==origin.created && $0.runtimeEpoch==runtime}
                guard matches.count==1,let found=matches.first else {throw invalid()};target=found;expected=origin
            }
            forms=forms.filter{!$0.value.closed || unresolved($0.value.pinned.recovery) != nil}
            guard forms.count<256,target.connected,(target.canSave || unresolved(target.recovery) != nil),target.configuration != nil else {throw invalid()}
            // Exact original Core/source is checked after explicit acquisition;
            // listing and initial collapsed chat UI never prepare a connection.
            let source=try await target.source(expected);try validate()
            guard try targets(scope).contains(where:{$0.id==target.id && $0.connected && ($0.canSave || unresolved($0.recovery) != nil)}) else {throw invalid()}
            let form=Form(scope:scope,target:target,source:source);forms[form.id]=form
            return try reply(scope,form:form)
        }
        let id=try uuid(command["editor"])
        guard let f=forms[id],f.scope==scope else {throw invalid()}
        if action=="close" {try keys(command,["action","editor"]);f.closed=true;f.model.apiKey="";f.revision+=1;return try reply(scope,form:f)}
        if action=="read" {try keys(command,["action","editor"]);return try reply(scope,form:f)}
        if action=="query" {
            try keys(command,["action","editor","requestID"])
            let request=try uuid(command["requestID"])
            guard operations[request]?.target==f.pinned.recovery else {throw invalid()}
            // Neither a configuration value nor an uncorrelated applied event
            // proves an old request completed. There is no replay here.
            f.operation=request
            if let target=try targets(scope).first(where:{$0.recovery==f.pinned.recovery}),target.connected,target.supportsReceipts {
                let source=try await target.source(nil);try validate()
                guard source==f.source,try targets(scope).contains(where:{$0.id==target.id}) else {throw invalid()}
                target.query(request)
                // This only asks the original runtime. A later read observes
                // the exact runtime/UUID receipt, including after reconnect.
                if let receipt=target.receipt(request),receipt.runtimeEpoch==operations[request]?.runtime,receipt.sessionID==f.pinned.session,
                   !["completed","rejected"].contains(operations[request]?.outcome ?? "") {
                    operations[request]?.outcome=receipt.outcome=="applied" ? "completed":receipt.outcome
                }
            }
            return try reply(scope,form:f)
        }
        if action=="save",let request=command["requestID"] as? String,let existing=operations[request] {
            let fingerprint=SHA256.hash(data:try JSONSerialization.data(withJSONObject:command,options:.sortedKeys)).map{String(format:"%02x",$0)}.joined()
            guard existing.target==f.pinned.recovery,existing.fingerprint==fingerprint else {throw invalid()}
            f.operation=request;return try reply(scope,form:f)
        }
        let target=try current(f)
        // Reconcile an original completed receipt before admitting a new intent.
        _=try projection(f,target)
        guard !f.closed,unresolved(f.pinned.recovery)==nil,let n=command["revision"] as? NSNumber,CFGetTypeID(n) != CFBooleanGetTypeID(),n.doubleValue==Double(f.revision) else {throw invalid()}
        let m=f.model
        switch action {
        case "provider":
            try keys(command,["action","editor","revision","provider"])
            let provider=try text(command["provider"],max:64)
            guard ["opencode-go","opencode-zen","qianfan-token-plan","kimi-code","openai-responses","openai","anthropic"].contains(provider) else {throw invalid()};m.provider=provider
        case "edit":
            try keys(command,["action","editor","revision","field","value"])
            switch try text(command["field"],max:32) {case "baseURL":m.baseURL=try text(command["value"]);case "model":m.modelID=try text(command["value"],max:1024);case "apiKey":m.apiKey=try text(command["value"],max:16384);case "manual":break;default:throw invalid()}
        case "review":
            try keys(command,["action","editor","revision","scope","change"])
            guard let change=command["change"] as? [String:Any],let reviewScope=command["scope"] as? String,["global","supplier"].contains(reviewScope),reviewScope != "global" || m.configuration?.supportsGlobalPermissionReview==true else {throw invalid()}
            var value=reviewScope=="global" ? m.globalPermissionReview:m.permissionReview
            try editReview(&value,change:change,model:m,global:reviewScope=="global")
            if reviewScope=="global" {m.globalPermissionReview=value} else {m.permissionReview=value}
        case "fetch":
            try keys(command,["action","editor","revision","requestID"]);_=try uuid(command["requestID"])
            guard target.canFetch else {throw invalid()}
            let source=try await target.source(nil);try validate()
            guard source==f.source,try current(f).canFetch,!f.closed,unresolved(f.pinned.recovery)==nil else {throw invalid()}
            target.refresh()
        case "save":
            try keys(command,["action","editor","revision","requestID"])
            let request=try uuid(command["requestID"]),fingerprint=SHA256.hash(data:try JSONSerialization.data(withJSONObject:command,options:.sortedKeys)).map{String(format:"%02x",$0)}.joined()
            guard operations[request]==nil,operations.count<256,target.canSave,m.valid else {throw invalid()}
            operations[request] = .init(target:f.pinned.recovery,fingerprint:fingerprint,outcome:"pending",runtime:target.runtimeEpoch,started:Date());f.operation=request
            do {
                let source=try await target.source(nil);try validate()
                guard source==f.source,try current(f).canSave,!f.closed else {throw invalid()}
                // Last scope/connection check and original send are synchronous
                // on MainActor. Accepted only means dispatch was attempted.
                let accepted=target.apply(m,target.supportsReceipts ? request:nil)
                operations[request]?.outcome=accepted && target.supportsReceipts ? "pending":"unknown"
            } catch {operations[request]?.outcome="rejected"}
            m.apiKey=""
        default:throw invalid()
        }
        f.revision+=1;return try reply(scope,form:f)
    }
    private func editReview(_ v:inout CtxAgentReviewSettings,change:[String:Any],model m:CtxAgentConfigurationViewModel,global:Bool) throws {
        switch try text(change["kind"],max:32) {
        case "auto":try keys(change,["kind"]);v = .init()
        case "currentMainModel":try keys(change,["kind"]);guard !global,!m.modelID.isEmpty else {throw invalid()};v.provider=nil;v.baseURL=nil;v.model=m.modelID
        case "resetParameters":try keys(change,["kind"]);v.resetParameters()
        case "groupModel":
            try keys(change,["kind","group","model"]);let id=try text(change["group"],max:8192),model=try text(change["model"],max:1024)
            guard let group=m.reviewGroups.first(where:{$0.id==id}),group.models.contains(model) else {throw invalid()};group.select(model,in:&v)
        case "provider":
            try keys(change,["kind","group"])
            if change["group"] is NSNull {v.provider=nil;v.baseURL=nil;v.model=nil}
            else {let id=try text(change["group"],max:8192);guard let group=m.reviewGroups.first(where:{$0.id==id}) else {throw invalid()};if v.provider != group.provider || v.baseURL != group.baseURL {group.select(group.preferredModel,in:&v)}}
        case "model":try keys(change,["kind","value"]);let model=try text(change["value"],max:1024).trimmingCharacters(in:.whitespacesAndNewlines);v.model=model.isEmpty ? nil:model
        case "effort":
            try keys(change,["kind","field","value"]);let field=try text(change["field"],max:32),value=change["value"] is NSNull ? nil:try text(change["value"],max:16)
            guard ["filterEffort","reviewEffort"].contains(field),value==nil || ["default","none","minimal","low","medium","high","xhigh","max"].contains(value!) else {throw invalid()}
            if field=="filterEffort" {v.filterEffort=value} else {v.reviewEffort=value=="default" ? nil:value}
        case "number":
            try keys(change,["kind","field","value"]);guard let n=change["value"] as? NSNumber,CFGetTypeID(n) != CFBooleanGetTypeID(),n.doubleValue.isFinite else {throw invalid()}
            let field=try text(change["field"],max:32)
            if field=="temperature" {v.temperature=n.doubleValue} else {guard n.doubleValue.rounded()==n.doubleValue,abs(n.doubleValue)<=1_000_000 else {throw invalid()};switch field {case "filterTokens":v.filterTokens=n.intValue;case "reviewTokens":v.reviewTokens=n.intValue;case "timeoutSeconds":v.timeoutSeconds=n.intValue;default:throw invalid()}}
        case "temperature":try keys(change,["kind","enabled"]);guard let n=change["enabled"] as? NSNumber,CFGetTypeID(n)==CFBooleanGetTypeID() else {throw invalid()};v.temperature=n.boolValue ? 0:nil
        default:throw invalid()
        }
    }
}
