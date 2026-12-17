import TexoCore
import CoreFoundation
import CryptoKit
import Foundation

/// Per-document form state around the same editor used by Native Settings.
/// The agent remains the only owner of its private configuration and keys.
@MainActor final class NativeAgentSettings {
    private final class Form {
        let client: String, window: String, document: String
        let id = UUID().uuidString.lowercased()
        let editor: CtxAgentSettingsEditor
        var revision = 0
        var closed = false
        struct Operation { let fingerprint: String; var outcome: String }
        var operations: [String: Operation] = [:]
        init(client: String, window: String, document: String, editor: CtxAgentSettingsEditor) {
            self.client=client; self.window=window; self.document=document; self.editor=editor
        }
    }
    private var forms: [String: Form] = [:]
    private let makeEditor: @MainActor () -> CtxAgentSettingsEditor
    private let saved: @MainActor (String) -> Void
    init(makeEditor: @escaping @MainActor () -> CtxAgentSettingsEditor = { CtxAgentSettingsEditor() }, saved: @escaping @MainActor (String) -> Void) {
        self.makeEditor=makeEditor; self.saved=saved
    }
    private func invalid() -> CocoaError { CocoaError(.coderInvalidValue) }
    private func object<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }
    private func keys(_ value: [String: Any], _ expected: Set<String>) throws {
        guard Set(value.keys)==expected else { throw invalid() }
    }
    private func string(_ value: Any?, max: Int = 16_384, empty: Bool = true) throws -> String {
        guard let text=value as? String, text.utf8.count<=max, !text.contains("\0"), empty || !text.isEmpty else { throw invalid() }
        return text
    }
    private func uuid(_ value: Any?) throws -> String {
        let value=try string(value,max:36,empty:false)
        guard UUID(uuidString:value) != nil else { throw invalid() }; return value.lowercased()
    }
    private func revision(_ value: Any?, of form: Form) throws {
        guard let n=value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue==Double(form.revision) else { throw invalid() }
    }
    private func scrub(_ value: String, secret: String) -> String {
        String((secret.isEmpty ? value : value.replacingOccurrences(of:secret,with:"[Hidden]")).prefix(4096))
    }
    private func projection(_ form: Form, secret: String = "", operation: String? = nil) throws -> [String: Any] {
        let e=form.editor
        var value: [String: Any] = [
            "format":1,"editor":form.id,"revision":form.revision,"closed":form.closed,
            "provider":e.provider,"baseURL":e.baseURL,"model":e.model,"models":e.models,"currentMainModel":e.draft.model,"supportsGlobalReview":true,
            "manual":e.manual,"loaded":e.loaded,"busy":e.busy,
            "canKeepKey":e.canKeepKey,"canFetch":e.canFetch,"canSave":e.canSave,"usesGoPreset":e.usesGoPreset,
            "status":scrub(e.status,secret:secret.isEmpty ? e.apiKey : secret),
            "catalogStatus":scrub(e.catalogStatus,secret:secret.isEmpty ? e.apiKey : secret),
            "permissionReview":try object(e.permissionReview),"globalPermissionReview":try object(e.globalPermissionReview),
            "reviewGroups":e.reviewGroups.map { ["id":$0.id,"provider":$0.provider,"baseURL":$0.baseURL,"title":$0.title,"models":$0.models,"preferredModel":$0.preferredModel] as [String:Any] },
            "review":try review(e.permissionReview,global:false,editor:e),
            "globalReview":try review(e.globalPermissionReview,global:true,editor:e)
        ]
        if let operation { value["operation"]=["requestID":operation,"outcome":form.operations[operation]?.outcome ?? "unknown"] }
        // apiKey is deliberately absent, including read/query/error responses.
        return value
    }
    private func review(_ settings: CtxAgentReviewSettings, global: Bool, editor: CtxAgentSettingsEditor) throws -> [String: Any] {
        ["valid":global ? settings.validGlobal:settings.valid,
         "hasModelOverride":settings.hasModelOverride,"hasCustomParameters":settings.hasCustomParameters,
         "modelLabel":settings.modelLabel(currentProvider:editor.provider,groups:editor.reviewGroups) as Any? ?? NSNull(),
         "validationMessage":settings.validationMessage(global:global) as Any? ?? NSNull()]
    }
    func retire(client: String) {
        for form in forms.values where form.client==client { form.closed=true; form.editor.apiKey="" }
        forms=forms.filter { !$0.value.closed || $0.value.editor.busy }
    }
    func handle(client: String, window: String, document: String, command: [String: Any]) async throws -> [String: Any] {
        _=try uuid(client); _=try uuid(document); _=try string(window,max:160,empty:false)
        let action=try string(command["action"],max:16,empty:false)
        if action=="open" {
            try keys(command,["action"])
            // Re-reading the same document must not spawn a second show process.
            if let form=forms.values.first(where: { (!$0.closed || $0.editor.busy) && $0.client==client && $0.window==window && $0.document==document }) {
                return try projection(form,operation:form.operations.first(where:{$0.value.outcome=="pending"})?.key)
            }
            guard forms.count<128 else { throw invalid() }
            let form=Form(client:client,window:window,document:document,editor:makeEditor()); forms[form.id]=form
            await form.editor.load(); form.revision+=1
            return try projection(form)
        }
        let id=try uuid(command["editor"])
        guard let form=forms[id], form.client==client,form.window==window,form.document==document else { throw invalid() }
        let e=form.editor
        switch action {
        case "read":
            try keys(command,["action","editor"]); return try projection(form)
        case "query":
            try keys(command,["action","editor","requestID"])
            return try projection(form,operation:uuid(command["requestID"]))
        case "close":
            try keys(command,["action","editor"])
            form.closed=true; e.apiKey=""; form.revision+=1
            return try projection(form)
        case "reload":
            try keys(command,["action","editor","revision"]);try revision(command["revision"],of:form)
            guard !form.closed,!e.busy,!e.loaded else { throw invalid() }
            await e.load();form.revision+=1;return try projection(form)
        case "provider":
            try keys(command,["action","editor","revision","provider"]);try revision(command["revision"],of:form)
            guard !form.closed,!e.busy,e.loaded else { throw invalid() }
            let provider=try string(command["provider"],max:64,empty:false)
            guard ["opencode-go","opencode-zen","qianfan-token-plan","kimi-code","openai-responses","openai","anthropic"].contains(provider) else { throw invalid() }
            e.changeProvider(provider);form.revision+=1;return try projection(form)
        case "edit":
            try keys(command,["action","editor","revision","field","value"]);try revision(command["revision"],of:form)
            guard !form.closed,!e.busy,e.loaded else { throw invalid() }
            switch try string(command["field"],max:64,empty:false) {
            case "baseURL": e.baseURL=try string(command["value"],max:4096);e.invalidateCatalog()
            case "model":e.model=try string(command["value"],max:1024)
            case "apiKey":e.apiKey=try string(command["value"]);e.invalidateCatalog()
            case "manual":
                guard let n=command["value"] as? NSNumber,CFGetTypeID(n)==CFBooleanGetTypeID() else {throw invalid()};e.manual=n.boolValue
            case "permissionReview","globalPermissionReview":
                guard let value=command["value"] as? [String:Any],Set(value.keys).isSubset(of:["model","provider","base_url","filter_effort","review_effort","filter_tokens","review_tokens","timeout_seconds","temperature"]),JSONSerialization.isValidJSONObject(value) else {throw invalid()}
                let review=try JSONDecoder().decode(CtxAgentReviewSettings.self,from:JSONSerialization.data(withJSONObject:value))
                if command["field"] as? String=="permissionReview" {e.permissionReview=review} else {e.globalPermissionReview=review}
            default:throw invalid()
            }
            form.revision+=1;return try projection(form)
        case "review":
            try keys(command,["action","editor","revision","scope","change"]);try revision(command["revision"],of:form)
            guard !form.closed,!e.busy,e.loaded,let change=command["change"] as? [String:Any],let scope=command["scope"] as? String,["global","supplier"].contains(scope) else {throw invalid()}
            var settings=scope=="global" ? e.globalPermissionReview:e.permissionReview
            switch try string(change["kind"],max:32,empty:false) {
            case "auto":try keys(change,["kind"]);settings = .init()
            case "currentMainModel":
                try keys(change,["kind"]);guard scope=="supplier",!e.draft.model.isEmpty else {throw invalid()}
                settings.provider=nil;settings.baseURL=nil;settings.model=e.draft.model
            case "groupModel":
                try keys(change,["kind","group","model"])
                let id=try string(change["group"],max:8192),model=try string(change["model"],max:1024)
                guard let group=e.reviewGroups.first(where:{$0.id==id}),group.models.contains(model) else {throw invalid()}
                group.select(model,in:&settings)
            case "provider":
                try keys(change,["kind","group"])
                if change["group"] is NSNull {settings.provider=nil;settings.baseURL=nil;settings.model=nil}
                else {
                    let id=try string(change["group"],max:8192)
                    guard let group=e.reviewGroups.first(where:{$0.id==id}) else {throw invalid()}
                    if settings.provider != group.provider || settings.baseURL != group.baseURL {group.select(group.preferredModel,in:&settings)}
                }
            case "model":
                try keys(change,["kind","value"])
                let value=try string(change["value"],max:1024).trimmingCharacters(in:.whitespacesAndNewlines)
                settings.model=value.isEmpty ? nil:value
            case "effort":
                try keys(change,["kind","field","value"])
                let field=try string(change["field"],max:32)
                guard ["filterEffort","reviewEffort"].contains(field) else {throw invalid()}
                let value=change["value"] is NSNull ? nil:try string(change["value"],max:16)
                guard value==nil || ["default","none","minimal","low","medium","high","xhigh","max"].contains(value!) else {throw invalid()}
                if field=="filterEffort" {settings.filterEffort=value} else {settings.reviewEffort=value=="default" ? nil:value}
            case "number":
                try keys(change,["kind","field","value"])
                guard let n=change["value"] as? NSNumber,CFGetTypeID(n) != CFBooleanGetTypeID(),n.doubleValue.isFinite else {throw invalid()}
                let field=try string(change["field"],max:32)
                if field=="temperature" {settings.temperature=n.doubleValue}
                else {
                    guard n.doubleValue.rounded()==n.doubleValue,abs(n.doubleValue)<=1_000_000 else {throw invalid()}
                    switch field {case "filterTokens":settings.filterTokens=n.intValue;case "reviewTokens":settings.reviewTokens=n.intValue;case "timeoutSeconds":settings.timeoutSeconds=n.intValue;default:throw invalid()}
                }
            case "temperature":
                try keys(change,["kind","enabled"])
                guard let n=change["enabled"] as? NSNumber,CFGetTypeID(n)==CFBooleanGetTypeID() else {throw invalid()}
                settings.temperature=n.boolValue ? 0:nil
            case "resetParameters":try keys(change,["kind"]);settings.resetParameters()
            default:throw invalid()
            }
            if scope=="global" {e.globalPermissionReview=settings} else {e.permissionReview=settings}
            form.revision+=1;return try projection(form)
        case "fetch","save":
            try keys(command,["action","editor","revision","requestID"])
            let request=try uuid(command["requestID"])
            let fingerprint=SHA256.hash(data:try JSONSerialization.data(withJSONObject:command,options:.sortedKeys)).map{String(format:"%02x",$0)}.joined()
            if let existing=form.operations[request] {
                guard existing.fingerprint==fingerprint else {throw invalid()}
                return try projection(form,operation:request)
            }
            try revision(command["revision"],of:form)
            guard !form.closed,form.operations.count<128,action=="fetch" ? e.canFetch:e.canSave else {throw invalid()}
            form.operations[request] = .init(fingerprint:fingerprint,outcome:"pending")
            let secret=e.apiKey
            let success:Bool
            if action=="fetch" {success=await e.fetch()}
            else if let path=await e.save() {saved(path);success=true}
            else {success=false}
            e.status=scrub(e.status,secret:secret);e.catalogStatus=scrub(e.catalogStatus,secret:secret)
            // A failed CLI reply cannot prove a settings write did not happen.
            form.operations[request]?.outcome=success ? "completed":(action=="save" ? "unknown":"rejected");form.revision+=1
            if form.closed {e.apiKey=""}
            return try projection(form,secret:secret,operation:request)
        default:throw invalid()
        }
    }
}
