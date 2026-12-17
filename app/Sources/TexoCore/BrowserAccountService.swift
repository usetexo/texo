import Foundation

/// The existing account Vault remains the sole credential/profile authority.
/// Mutations carry a signed frozen intent and a real Vault generation CAS.
@MainActor public final class BrowserAccountService {
    public typealias Authenticate=@MainActor (String) async -> Bool
    public typealias Cleanup=@MainActor (String,@MainActor ()->Bool) async throws -> Void
    public typealias CleanupReadiness=@MainActor (String)->Bool
    public typealias DeferredProvider=@MainActor (String,@escaping @MainActor ()->Bool) throws -> BrowserProfileDeferredParticipant
    private let vault:WebCredentialVault
    private let navigation:BrowserNavigationResolver
    private let journal:BrowserOperationJournal
    private let profileAdmission:BrowserProfileJarAdmission
    private let prepareCleanup:CleanupReadiness?
    private let acknowledgeCleanup:CleanupReadiness?
    private let authenticate:Authenticate
    private let cleanup:Cleanup
    private let copy:@MainActor (String)->Void
    private let changed:@MainActor ()->Void
    private let accountScope:@MainActor ()->String
    private let syncIssue:@MainActor ()->String?
    private let now:@MainActor ()->Date
    private let deletionRequested:Bool
    private let deferredProvider:DeferredProvider?
    private var canDeleteDefinition:Bool {deferredProvider != nil && profileAdmission.hasOwnerBinding && cleanupBinding?()?.valid==true && prepareCleanup != nil}
    private let cleanupBinding:(@MainActor () -> BrowserProfileCleanupBinding?)?
    private var canDeleteProfile:Bool {deletionRequested && profileAdmission.hasOwnerBinding && (cleanupBinding == nil || (cleanupBinding?()?.valid == true && prepareCleanup != nil))}
    private let epoch=UUID().uuidString
    private var contextGeneration:UInt64=0
    private var observedAccount:String?
    private struct Lease {let scope:String;var until:Date}
    private var leases:[String:Lease]=[:]
    private var asking=Set<String>()
    private var writing=false
    private struct Context:Equatable {let authority:BrowserAuthority;let base:BrowserBase;let authScope:String}
    private func capturedContext()->Context {
        let snapshot=vault.readSnapshot,stamp=snapshot.changeStamp
        let authority=BrowserAuthority(account:journal.account(accountScope(),marker:snapshot.browserAccountIdentity ?? "unavailable"),resource:journal.resource)
        if let old=observedAccount,old != authority.account {contextGeneration &+= 1;leases.removeAll();navigation.invalidate()}
        observedAccount=authority.account
        return Context(authority:authority,base:BrowserBase(epoch:epoch,generation:"\(contextGeneration)|\(stamp.key):\(stamp.credentials):\(stamp.profiles)"),authScope:"\(authority.account)\n\(authority.resource)\n\(epoch)\n\(contextGeneration)\n\(stamp.key)")
    }
    public var authority:BrowserAuthority {capturedContext().authority}
    public var base:BrowserBase {capturedContext().base}
    /// Compatibility projection; all new writes use the full authority + base.
    public var resource:String {journal.resource}
    private var authScope:String {capturedContext().authScope}
    public func invalidateAccountScope(){contextGeneration &+= 1;leases.removeAll();navigation.invalidate()}
    public init(vault:WebCredentialVault,root:String,authenticate:@escaping Authenticate,cleanup:@escaping Cleanup,
                copy:@escaping @MainActor (String)->Void,changed:@escaping @MainActor ()->Void = {},canDeleteProfile:Bool=false,
                cleanupBinding:(@MainActor () -> BrowserProfileCleanupBinding?)?=nil,
                profileAdmission:BrowserProfileJarAdmission?=nil,
                prepareCleanup:CleanupReadiness?=nil,acknowledgeCleanup:CleanupReadiness?=nil,deferredProvider:DeferredProvider?=nil,
                accountScope:@escaping @MainActor ()->String = {"local"},syncIssue:@escaping @MainActor ()->String? = {nil},now:@escaping @MainActor ()->Date=Date.init,homePage:(@MainActor () throws -> String)?=nil) throws {
        self.vault=vault;self.authenticate=authenticate;self.cleanup=cleanup;self.copy=copy;self.changed=changed
        self.accountScope=accountScope;self.syncIssue=syncIssue;self.now=now;self.deletionRequested=canDeleteProfile;self.cleanupBinding=cleanupBinding
        self.prepareCleanup=prepareCleanup;self.acknowledgeCleanup=acknowledgeCleanup;self.deferredProvider=deferredProvider
        let admission=try profileAdmission ?? BrowserProfileJarAdmission(root:root)
        self.profileAdmission=admission;journal=admission.journal
        try admission.check()
        navigation=BrowserNavigationResolver(root:root,homePage:homePage)
    }
    public func handle(_ data:Data) async -> Data {
        let value:[String:Any]
        do {try profileAdmission.check();value=try await command(data)}
        catch {value=["outcome":"rejected","matched":false,"message":"操作未完成，原记录已保留；请核对账号来源与操作账本。"]}
        return (try? JSONSerialization.data(withJSONObject:value,options:[.sortedKeys])) ?? Data("{}".utf8)
    }
    private func context(_ source:Context)->[String:Any] {
        ["protocol":2,"features":["browser_navigation","browser_navigation_sequence_v1","browser_file_navigation_grant_v1","browser_file_navigation_mint_recovery_v1","browser_profile_observation_v1","browser_profile_cleanup_binding_v1"]+(canDeleteDefinition ? ["profile-definition-delete-chromium-v1"]:[]),"authority":object(source.authority),"base":object(source.base),"resource":source.authority.resource]
    }
    private func cleanupMarker(_ binding:BrowserProfileCleanupBinding?)->[String:Any] {
        var result:[String:Any] = ["version":1,"state":binding?.valid == true ? "bound":"unavailable","nativeCleanup":canDeleteProfile && binding?.valid == true,"referenceScope":"model-loaded-routable-v1","jarAdmissionProvider":false,"crossOwnerRecovery":false,"canMainDeleteProfile":false]
        if let binding,binding.valid {result["ownerEpoch"]=binding.ownerEpoch;result["ownerResource"]=binding.ownerResource;result["mode"]=binding.mode}
        return result
    }
    public var profileCleanupMarker:[String:Any] {cleanupMarker(cleanupBinding?())}
    private func object<T:Encodable>(_ value:T)->Any {try! JSONSerialization.jsonObject(with:JSONEncoder().encode(value))}
    private func reply(_ fields:[String:Any],source:Context?=nil)->[String:Any] {context(source ?? capturedContext()).merging(fields,uniquingKeysWith:{$1})}
    private func validProfile(_ token:String)->Bool {token.isEmpty || vault.syncedProfiles().contains{$0.token==token}}
    private func site(_ value:Any?) throws -> WebFormSite {
        guard let v=value as? [String:Any],Set(v.keys)==["profile","scheme","host","port"],
              let profile=v["profile"] as? String,validProfile(profile),profileAdmission.allowsJar(profile),let scheme=v["scheme"] as? String,["http","https"].contains(scheme),
              let host=v["host"] as? String,!host.isEmpty,host.count<=255,!host.contains(where:{$0.isWhitespace || $0=="/" || $0=="@" || $0=="\0"}),
              let port=v["port"] as? Int,(1...65535).contains(port) else {throw Failure.invalid}
        return .init(profile:profile,scheme:scheme,host:host,port:port)
    }
    private func object(_ s:WebFormSite)->[String:Any] {["profile":s.profile,"scheme":s.scheme,"host":s.host,"port":s.port]}
    private enum Login {case form(WebFormKey),auth(WebCredentialKey)}
    private func login(_ v:[String:Any]) throws -> Login {
        let s=try site(v["site"])
        guard let kind=v["kind"] as? String,let user=v["user"] as? String,user.count<=4096 else {throw Failure.invalid}
        if kind=="form",!user.isEmpty {return .form(.init(site:s,user:user))}
        if kind=="auth",let realm=v["realm"] as? String,realm.count<=4096,!realm.contains(where:{$0=="\n" || $0=="\r"}) {return .auth(.init(profile:s.profile,scheme:s.scheme,host:s.host,port:s.port,realm:realm))}
        throw Failure.invalid
    }
    private func credential(_ key:Login)->WebCredential? {switch key {case .form(let k):vault.formCredential(for:k);case .auth(let k):vault.credential(for:k)}}
    private func metadata()->[String:Any] {
        let source=capturedContext()
        var rows:[[String:Any]]=vault.savedFormKeys().map{["kind":"form","site":object($0.site),"user":$0.user,"realm":""]}
        rows += vault.savedKeys().map{k in ["kind":"auth","site":object(.init(profile:k.profile,scheme:k.scheme,host:k.host,port:k.port)),"user":vault.credential(for:k)?.user ?? "","realm":k.realm]}
        func order(_ r:[String:Any])->String {let s=r["site"] as! [String:Any];return [s["host"] as! String,r["user"] as! String,r["kind"] as! String,r["realm"] as! String,s["profile"] as! String,s["scheme"] as! String,String(s["port"] as! Int)].joined(separator:"\0")}
        rows.sort{order($0)<order($1)}
        let fields:[String:Any]=["outcome":"read","profiles":vault.syncedProfiles().map{["token":$0.token,"name":$0.name,"color":$0.paletteIndex]},"logins":rows,"blocked":vault.blockedFormSites().map(object),"ephemeral":vault.isEphemeral,"canDeleteProfile":canDeleteProfile,"canDeleteDefinitionDeferred":false,"canDeleteDefinitionChromium":canDeleteDefinition,"profileCleanup":profileCleanupMarker,"syncIssue":syncIssue() as Any? ?? NSNull()]
        guard capturedContext()==source else {return ["outcome":"cancelled"]}
        return reply(fields,source:source)
    }
    private func requireAuthority(_ value:Any?) throws -> Context {
        let source=capturedContext()
        guard let v=value,let a=try? JSONDecoder().decode(BrowserAuthority.self,from:JSONSerialization.data(withJSONObject:v)),a==source.authority else {throw Failure.invalid}
        return source
    }
    private func authorized(_ lease:String,_ reason:String) async -> Bool {
        let scope=authScope
        guard let value=leases[lease],value.scope==scope else {return false}
        if now()<value.until {return true}
        guard !asking.contains(lease) else {return false};asking.insert(lease)
        let ok=await authenticate(reason);asking.remove(lease)
        guard ok,authScope==scope,leases[lease]?.scope==scope else {return false}
        leases[lease]=Lease(scope:scope,until:now().addingTimeInterval(BrowserSystemAuthentication.unlockWindow));return true
    }
    private func command(_ data:Data) async throws -> [String:Any] {
        guard data.count<=262144,let c=try JSONSerialization.jsonObject(with:data) as? [String:Any],let action=c["action"] as? String else {throw Failure.invalid}
        let schemas:[String:Set<String>]=["hello":[],"list":[],"profile_context":["authority","base","profile"],"profile_definition_query":["intentJSON","signature"],"profile_definition_ack":["intentJSON","signature","ackJSON","ackSignature"],"profile_cleanup_query":["intentJSON","signature"],"profile_cleanup_ack":["intentJSON","signature","ackJSON","ackSignature"],"open":["authority"],"lock":["lease"],"begin_edit":["lease","login"],"reveal":["lease","login"],"copy":["lease","login"],"execute":["intentJSON","signature","commandJSON","lease"],"query":["intentJSON","signature","sealAbsent"],"form_candidates":["authority","site","user"],"form_get":["authority","site","user"],"auth_get":["authority","site","realm","navigationID","navigationSequence"],"resolve_navigation":["authority","base","raw","profile","navigationID","sequence","fileGrantVersion"],"release_navigation":["authority","base","navigationID","sequence"],"file_navigation_current":["authority","base","grant"],"file_navigation_release":["authority","base","grant"],"file_navigation_mint_query":["authority","base","navigationID","sequence","profile"],"file_navigation_mint_abandon":["authority","base","navigationID","sequence","profile"]]
        guard let schema=schemas[action],Set(c.keys).subtracting(["action"]).isSubset(of:schema) else {throw Failure.invalid}
        navigation.retain(scope:capturedContext().authScope)
        switch action {
        case "hello":return reply(["outcome":"read","canDeleteProfile":canDeleteProfile,"canDeleteDefinitionDeferred":false,"canDeleteDefinitionChromium":canDeleteDefinition,"profileCleanup":profileCleanupMarker])
        case "list":return metadata()
        case "profile_definition_query","profile_definition_ack":
            let (intent,json,signature)=try journal.intent(c)
            if action=="profile_definition_query" {return try journal.deferredQuery(intent,json:json,signature:signature)}
            // Legacy dual-engine records remain readable with their original
            // proof. This owner never accepts new work or ACKs in that mode.
            guard intent.operation==BrowserOperationJournal.chromiumDefinitionOperation else {throw Failure.invalid}
            guard let profile=intent.cleanupProfile,let ack=c["ackJSON"] as? String,let proof=c["ackSignature"] as? String else {throw Failure.invalid}
            return try journal.acknowledgeDeferredDefinition(intent,json:json,signature:signature,ackJSON:ack,ackSignature:proof,canCommit:profileAdmission.hasOwnerBinding && acknowledgeCleanup?(profile)==true)
        case "profile_cleanup_query","profile_cleanup_ack":
            let (intent,json,signature)=try journal.intent(c)
            if action=="profile_cleanup_query" {return try journal.cleanupQuery(intent,json:json,signature:signature)}
            guard let profile=intent.cleanupProfile,let ack=c["ackJSON"] as? String,let proof=c["ackSignature"] as? String else {throw Failure.invalid}
            let ready=profileAdmission.hasOwnerBinding && acknowledgeCleanup?(profile)==true
            return try journal.acknowledgeProfileCleanup(intent,json:json,signature:signature,ackJSON:ack,ackSignature:proof,canCommit:ready)
        case "profile_context":
            let source=try requireAuthority(c["authority"]),binding=cleanupBinding?()
            guard let raw=c["base"],let expected=try? JSONDecoder().decode(BrowserBase.self,from:JSONSerialization.data(withJSONObject:raw)),expected==source.base,
                  let token=c["profile"] as? String,let id=UUID(uuidString:token),id.uuidString != "00000000-0000-0000-0000-000000000000" else {throw Failure.invalid}
            let observed=vault.readSnapshot.profileObservation(token)
            try journal.checkRoot()
            guard capturedContext()==source,vault.readSnapshot.profileObservation(token)==observed,cleanupBinding?()==binding else {return ["outcome":"cancelled"]}
            return reply(["outcome":"read","profile":["token":id.uuidString,"state":observed.state.rawValue,"revision":observed.revision as Any? ?? NSNull()],"profileCleanup":cleanupMarker(binding)],source:source)
        case "open":
            let source=try requireAuthority(c["authority"]),lease=UUID().uuidString;leases[lease]=Lease(scope:source.authScope,until:.distantPast)
            guard capturedContext()==source else {leases.removeValue(forKey:lease);return ["outcome":"cancelled"]}
            return reply(["outcome":"read","lease":lease],source:source)
        case "lock":if let lease=c["lease"] as? String {leases.removeValue(forKey:lease)};return reply(["outcome":"read"])
        case "begin_edit","reveal","copy":
            guard let lease=c["lease"] as? String,await authorized(lease,action=="copy" ? "Copy Saved Password" : action=="reveal" ? "Reveal Saved Password" : "Change Saved Password") else {return ["outcome":"cancelled"]}
            let source=capturedContext(),scope=source.authScope
            guard let v=c["login"] as? [String:Any],let secret=credential(try login(v)),scope==authScope,leases[lease]?.scope==scope,secret.user==v["user"] as? String else {return ["outcome":"cancelled"]}
            let seconds=max(0,leases[lease]!.until.timeIntervalSince(now()))
            guard capturedContext()==source,leases[lease]?.scope==scope else {return ["outcome":"cancelled"]}
            if action=="begin_edit" {return reply(["outcome":"read","seconds":seconds],source:source)}
            if action=="copy" {copy(secret.password);return reply(["outcome":"read"],source:source)}
            return reply(["outcome":"read","seconds":seconds,"password":secret.password],source:source)
        case "resolve_navigation","release_navigation","file_navigation_current","file_navigation_release","file_navigation_mint_query","file_navigation_mint_abandon":
            if action=="file_navigation_mint_query" || action=="file_navigation_mint_abandon" {
                let source=capturedContext()
                if let fields=try navigation.obsoleteFileMint(c,scope:source.authScope,authority:source.authority,base:source.base) {
                    guard capturedContext()==source else {return ["outcome":"cancelled"]};return reply(fields,source:source)
                }
            }
            let source=try requireAuthority(c["authority"])
            guard let rawBase=c["base"],let base=try? JSONDecoder().decode(BrowserBase.self,from:JSONSerialization.data(withJSONObject:rawBase)),base.epoch==source.base.epoch,base.generation.split(whereSeparator:{$0=="|" || $0==":"}).prefix(2)==source.base.generation.split(whereSeparator:{$0=="|" || $0==":"}).prefix(2) else {return ["outcome":"cancelled"]}
            if action=="file_navigation_current" || action=="file_navigation_release" {
                let fields=try navigation.fileNavigation(c,scope:source.authScope,release:action=="file_navigation_release")
                guard capturedContext()==source else {return ["outcome":"cancelled"]};return reply(fields,source:source)
            }
            if action=="file_navigation_mint_query" || action=="file_navigation_mint_abandon" {
                let fields=try navigation.fileMintRecovery(c,scope:source.authScope,abandon:action=="file_navigation_mint_abandon")
                guard capturedContext()==source else {return ["outcome":"cancelled"]};return reply(fields,source:source)
            }
            if action=="release_navigation" {try navigation.close(c,scope:source.authScope);return reply(["outcome":"read"],source:source)}
            guard let profile=c["profile"] as? String,validProfile(profile),profileAdmission.allowsJar(profile) else {throw Failure.invalid}
            let fields=try navigation.resolve(c,scope:source.authScope,profile:profile)
            guard capturedContext()==source else {return ["outcome":"cancelled"]};return reply(fields,source:source)
        case "form_candidates","form_get","auth_get":
            let source=try requireAuthority(c["authority"]),s=try site(c["site"])
            var fields:[String:Any]=["outcome":"read"]
            if action=="form_candidates" {let user=c["user"] as? String ?? "";fields["users"]=vault.formCredentials(for:s).filter{user.isEmpty || $0.user==user}.map(\.user);fields["blocked"]=vault.isFormBlocked(s)}
            else {
                let found:WebCredential?
                if action=="form_get" {guard let user=c["user"] as? String else {throw Failure.invalid};found=vault.formCredential(for:.init(site:s,user:user))}
                else {guard let realm=c["realm"] as? String,!realm.contains(where:{$0=="\n" || $0=="\r"}) else {throw Failure.invalid};found=navigation.takeSeed(c["navigationID"],sequence:c["navigationSequence"],site:s,scope:source.authScope) ?? vault.credential(for:.init(profile:s.profile,scheme:s.scheme,host:s.host,port:s.port,realm:realm))}
                if let found {fields["user"]=found.user;fields["password"]=found.password}
            }
            guard capturedContext()==source else {return ["outcome":"cancelled"]};return reply(fields,source:source)
        case "query","execute":return try await operation(c,execute:action=="execute")
        default:throw Failure.invalid
        }
    }
    private func operation(_ c:[String:Any],execute:Bool) async throws -> [String:Any] {
        let operationLease=c["lease"] as? String
        let (intent,json,signature)=try journal.intent(c)
        guard !execute || intent.operation != BrowserOperationJournal.deferredOperation else {throw Failure.invalid}
        // Authenticate the complete frozen body before looking at current objects.
        let body:[String:Any]?
        if execute {
            guard let command=c["commandJSON"] as? String,journal.verify(command:command,fingerprint:intent.fingerprint),let parsed=try JSONSerialization.jsonObject(with:Data(command.utf8)) as? [String:Any],parsed["operation"] as? String==intent.operation else {throw Failure.invalid}
            body=parsed
        }else {body=nil}
        if let existing=try journal.existing(intent,json:json,signature:signature) {return existing}
        let current=capturedContext()
        if intent.authority != current.authority || intent.base != current.base || (!execute && c["sealAbsent"] as? Bool==true) {
            // This is a durable matching rejection, including a not-yet-admitted
            // old transport. Its late execute can never become eligible again.
            try journal.begin(intent,json:json,signature:signature,outcome:"rejected");return journal.query(intent.requestID)
        }
        guard execute else {return journal.unmatched(intent,json:json,signature:signature)}
        if journal.hasUnknown(intent.authority) || ((intent.operation=="profile_delete" || BrowserOperationJournal.deferredOperations.contains(intent.operation)) && journal.hasUnknownSensitiveProfileWork()) {try journal.begin(intent,json:json,signature:signature,outcome:"rejected");return journal.query(intent.requestID)}
        guard !writing else {return journal.unmatched(intent,json:json,signature:signature)}
        writing=true;defer{writing=false}
        guard let c=body else {throw Failure.invalid}
        if BrowserOperationJournal.deferredOperations.contains(intent.operation) {return try await deleteDefinition(intent,json:json,signature:signature,command:c)}
        let op=intent.operation
        let originalCleanupBinding=cleanupBinding?()
        let target:[String:Any]
        let key:Login?
        let s:WebFormSite?
        let profile:String?
        var candidate:WebProfile?
        do {
        guard let value=c["target"] as? [String:Any],Set(c.keys).isSubset(of:["operation","target","name","password"]) else {throw Failure.invalid}
        target=value
        key=["password_edit","password_delete"].contains(op) ? try login(target) : nil
        if let key,credential(key)?.user != target["user"] as? String {try journal.begin(intent,json:json,signature:signature,outcome:"rejected");return journal.query(intent.requestID)}
        s=["form_save","auth_save","form_never","form_unblock"].contains(op) ? try site(target["site"]) : nil
        profile=target["profile"] as? String
        switch op {
        case "profile_create":
            guard let token=profile,let id=UUID(uuidString:token),id.uuidString==token,token != "00000000-0000-0000-0000-000000000000",!validProfile(token),let name=c["name"] as? String,!name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,name.count<=256 else {throw Failure.invalid}
            var settings=AppSettings();settings.webProfiles=vault.syncedProfiles();candidate=WebProfile(id:id,name:settings.addWebProfile(name:name).name)
        case "profile_rename":
            guard let token=profile,!token.isEmpty,validProfile(token),let id=UUID(uuidString:token),let name=c["name"] as? String,!name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,name.count<=256 else {throw Failure.invalid}
            var settings=AppSettings();settings.webProfiles=vault.syncedProfiles();settings.renameWebProfile(id,to:name);candidate=settings.webProfile(token:token)
        case "profile_delete":guard canDeleteProfile,let profile,!profile.isEmpty,validProfile(profile),profile==intent.cleanupProfile,
                                   asking.isEmpty,prepareCleanup?(profile) ?? (cleanupBinding == nil) else {throw Failure.invalid}
        case "password_edit":
            guard let lease=operationLease,leases[lease]?.scope==authScope,leases[lease].map({now()<$0.until})==true else {throw Failure.invalid}
            guard let password=c["password"] as? String,!password.isEmpty,password.count<=65536 else {throw Failure.invalid}
        case "password_delete","form_never","form_unblock":break
        case "form_save","auth_save":
            guard let user=target["user"] as? String,!user.isEmpty,user.count<=4096,let password=c["password"] as? String,!password.isEmpty,password.count<=65536 else {throw Failure.invalid}
            if op=="auth_save" {guard let realm=target["realm"] as? String,realm.count<=4096,!realm.contains(where:{$0=="\n" || $0=="\r"}) else {throw Failure.invalid}}
        default:throw Failure.invalid
        }
        }catch{try journal.begin(intent,json:json,signature:signature,outcome:"rejected");return journal.query(intent.requestID)}
        if op=="profile_delete" {try journal.beginProfileCleanup(intent,json:json,signature:signature,owner:originalCleanupBinding)}
        else {try journal.begin(intent,json:json,signature:signature)}
        do {
            if op=="profile_delete" {try await cleanup(profile!,{self.canDeleteProfile && self.cleanupBinding?()==originalCleanupBinding && self.authority==intent.authority && self.base==intent.base})}
            guard authority==intent.authority,base==intent.base else {if op != "profile_delete" {try journal.finish(intent.requestID,outcome:"rejected")};return journal.query(intent.requestID)}
            let expected=intent.base.generation.split(separator:"|",maxSplits:1).last.map(String.init) ?? "invalid"
            let result=vault.browserMutation(expectedVersion:expected) {
                switch op {
                case "profile_create","profile_rename":vault.putProfile(candidate!)
                case "profile_delete":vault.forget(profile:profile!);for blocked in vault.blockedFormSites() where blocked.profile==profile! {vault.unblockForm(blocked)};vault.removeProfile(id:profile!)
                case "password_edit":let old=credential(key!)!;let next=WebCredential(user:old.user,password:c["password"] as! String);switch key! {case .form(let k):vault.saveForm(next,for:k.site);case .auth(let k):vault.save(next,for:k)}
                case "password_delete":switch key! {case .form(let k):vault.removeForm(k);case .auth(let k):vault.remove(k)}
                case "form_unblock":vault.unblockForm(s!)
                case "form_never":vault.blockForm(s!)
                case "form_save":vault.saveForm(.init(user:target["user"] as! String,password:c["password"] as! String),for:s!)
                case "auth_save":vault.save(.init(user:target["user"] as! String,password:c["password"] as! String),for:.init(profile:s!.profile,scheme:s!.scheme,host:s!.host,port:s!.port,realm:target["realm"] as? String))
                default:break
                }
            }
            switch result {
            case .saved:try journal.finish(intent.requestID,outcome:"saved");changed()
            case .stale,.unavailable:if op != "profile_delete" {try journal.finish(intent.requestID,outcome:"rejected")}
            case .unknown:break
            }
            return journal.query(intent.requestID)
        }catch{return journal.query(intent.requestID)}
    }
    private func deleteDefinition(_ intent:BrowserOperationIntent,json:String,signature:String,command:[String:Any]) async throws -> [String:Any] {
        guard canDeleteDefinition,let provider=deferredProvider,let binding=cleanupBinding?(),binding.valid,
              Set(command.keys)==["operation","target"],let target=command["target"] as? [String:Any],Set(target.keys)==["profile"],
              let profile=target["profile"] as? String,profile==intent.cleanupProfile,!profile.isEmpty,validProfile(profile),
              asking.isEmpty,prepareCleanup?(profile)==true else {
            try journal.begin(intent,json:json,signature:signature,outcome:"rejected");return journal.query(intent.requestID)
        }
        let source=capturedContext()
        let isCurrent:@MainActor ()->Bool = { [self] in
            (try? profileAdmission.check()) != nil && capturedContext()==source && cleanupBinding?()==binding
        }
        let participant:BrowserProfileDeferredParticipant
        let scope:BrowserProfileReferenceScope
        let originalSources:[String:String]
        do {
            participant=try provider(profile,isCurrent)
            // Read capabilities before durable Native admission. Known old-Core
            // archived refs can be rejected without stranding an unknown jar.
            // These rows are never reused as the held cleanup plan below.
            let preflight=try await participant.snapshot()
            guard isCurrent(),asking.isEmpty,prepareCleanup?(profile)==true,
                  preflight.allSatisfy({source in source.snapshot.canClearArchivedProfileReferences || !source.snapshot.sessions.contains(where:{$0.archived && $0.webProfile?.lowercased()==profile.lowercased()})}) else {throw Failure.invalid}
            originalSources=try BrowserProfileReferencePlan.sourceBindings(preflight.map{.init(route:$0.route,snapshot:$0.snapshot)})
            scope=try journal.prepareReferenceScope(intent,owner:binding)
            // Close new Native jar admission before the held reference snapshot.
            // A crash here keeps an unknown hold; no child plan is invented.
            try journal.beginDeferredPreparation(intent,json:json,signature:signature,scope:scope)
        } catch {
            if try journal.existing(intent,json:json,signature:signature)==nil {try journal.begin(intent,json:json,signature:signature,outcome:"rejected")}
            return journal.query(intent.requestID)
        }
        do {
            guard isCurrent() else {throw Failure.invalid}
            let sources=try await participant.snapshot()
            guard isCurrent() else {throw Failure.invalid}
            guard try BrowserProfileReferencePlan.sourceBindings(sources.map{.init(route:$0.route,snapshot:$0.snapshot)})==originalSources else {throw Failure.invalid}
            let plan=try BrowserProfileReferencePlan(scope:scope,sources:sources.map{.init(route:$0.route,snapshot:$0.snapshot)})
            try journal.installDeferredReferences(plan)
            let executor=try BrowserProfileReferenceExecution(journal:journal,scope:scope,validate:{_,_ in guard isCurrent() else {throw Failure.invalid}},transact:{target,mode in
                try await participant.transact(target.route,target.intent,{if case .submit=mode {return true};return false}())
            })
            guard try await executor.runOriginal().allSaved,isCurrent(),prepareCleanup?(profile)==true else {throw Failure.invalid}
            try executor.beginNativeCleanup()
            // This retires loaded UI/keepers and flushes original local refs. It
            // does not clear or acknowledge the Native CEF storage backend.
            try await participant.retire()
            guard isCurrent() else {throw Failure.invalid}
            let expected=intent.base.generation.split(separator:"|",maxSplits:1).last.map(String.init) ?? "invalid"
            let result=vault.browserMutation(expectedVersion:expected) {
                vault.forget(profile:profile)
                for blocked in vault.blockedFormSites() where blocked.profile==profile {vault.unblockForm(blocked)}
                vault.removeProfile(id:profile)
            }
            guard case .saved=result else {return journal.query(intent.requestID)}
            // The successful Vault write is deliberately not replayed if this
            // receipt write fails or the owner disappears. Unknown stays held.
            try profileAdmission.check()
            guard authority==intent.authority,cleanupBinding?()==binding else {return journal.query(intent.requestID)}
            try journal.finish(intent.requestID,outcome:"saved")
            changed()
        } catch {return journal.query(intent.requestID)}
        return journal.query(intent.requestID)
    }
    private enum Failure:Error {case invalid}
}
