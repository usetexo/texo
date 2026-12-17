import TexoCore
import Combine
import CryptoKit
import Foundation

/// Borrows the original Store and ViewModel. Only process-bound transport
/// capabilities and request receipts live here; no second environment catalog.
@MainActor final class WebBrowserEnvironments {
    typealias Scope = WebSavedPrompts.Binding
    private static let headlessEngine = "electron"
    struct AccountIdentity:Equatable {let epoch:UInt64,account:String?,browserAuthority:BrowserAuthority?}
    private unowned let model: WorkspaceModel
    private var observedAccount:AccountIdentity
    private var views: [String: BrowserEnvironmentViewModel] = [:]
    private struct Receipt { let scope: Scope, target: [String:Any], digest: String; var result: [String:Any] }
    private var receipts: [String:Receipt] = [:]
    final class Executor {
        let scope: Scope, session: String, created: UInt64, profile: String?, tab: String, instance:String,account:AccountIdentity
        var expires = Date().addingTimeInterval(20)
        init(scope:Scope, session:Session,instance:String,account:AccountIdentity) {
            self.scope=scope; self.session=session.id; created=session.createdAt; profile=session.webProfile;self.instance=instance;self.account=account
            tab=UUID().uuidString.lowercased()
        }
    }
    @MainActor private final class Job {
        let id=UUID().uuidString.lowercased(), executor:Executor, request:[String:Any], expires:Double
        let validate:@MainActor ()throws->Void
        var claimed=false
        var continuation:CheckedContinuation<Data,Never>?
        init(executor:Executor,request:[String:Any],expires:Double,continuation:CheckedContinuation<Data,Never>,validate:@escaping @MainActor ()throws->Void) {
            self.executor=executor;self.request=request;self.expires=expires;self.continuation=continuation;self.validate=validate
        }
        func finish(_ value:[String:Any]) {let continuation=continuation;self.continuation=nil;continuation?.resume(returning:(try? JSONSerialization.data(withJSONObject:value)) ?? Data("{}".utf8))}
    }
    private var executors:[String:Executor] = [:]
    private var jobs:[String:Job] = [:]
    private var pollers:[String:CheckedContinuation<Void,Never>] = [:]
    private var pollerTokens:[String:String] = [:]
    private func wake(_ tab:String){pollerTokens.removeValue(forKey:tab);pollers.removeValue(forKey:tab)?.resume()}
    private var observations:[AnyCancellable]=[]
    private var reconcileScheduled=false
    init(model:WorkspaceModel){
        self.model=model;observedAccount=model.browserEnvironmentAccountIdentity
        let invalidate:()->Void = {[weak self] in MainActor.assumeIsolated{self?.scheduleReconcile()}}
        model.compositionChanges.sink{_ in invalidate()}.store(in:&observations)
        model.browserEnvironments.objectWillChange.sink{_ in invalidate()}.store(in:&observations)
    }
    /// The existing SyncCoordinator epoch advances even across A → B → A.
    /// This direct scalar gate runs at admission and every execution check;
    /// coalesced presentation invalidations do not decide lease validity.
    private func synchronizeAccount(){
        let current=model.browserEnvironmentAccountIdentity
        guard current != observedAccount else{return};observedAccount=current
        model.browserEnvironments.revokeAll()
        for executor in Array(executors.values){retire(executor)}
    }
    private func scheduleReconcile(){
        guard !reconcileScheduled else{return};reconcileScheduled=true
        DispatchQueue.main.async{[weak self] in
            guard let self else{return};self.reconcileScheduled=false;self.synchronizeAccount()
            for executor in Array(self.executors.values) {
                guard let session=self.model.session(withID:executor.session),self.executor(for:session)===executor else{self.retire(executor);continue}
            }
            for(id,job)in self.jobs {
                do{try job.validate()}catch{self.jobs.removeValue(forKey:id);job.finish(BrowserSessionAutomation.error("execution_unknown","原任务、网页或环境授权已退役；原请求未确认，没有重放"))}
            }
        }
    }
    private func invalid()->CocoaError {CocoaError(.coderInvalidValue)}
    private func fields(_ value:[String:Any],_ keys:Set<String>)throws {guard Set(value.keys)==keys else{throw invalid()}}
    private func same(_ a:Scope,_ b:Scope)->Bool {NSDictionary(dictionary:a.json).isEqual(to:b.json)}
    private func uuid(_ value:Any?)throws->String {guard let s=value as? String,UUID(uuidString:s)?.uuidString.lowercased()==s else{throw invalid()};return s}
    private func object(_ value:some Encodable)throws->Any {try JSONSerialization.jsonObject(with:JSONEncoder().encode(value))}
    private func view(_ session:Session)->BrowserEnvironmentViewModel {
        if let value=views[session.id]{value.refresh();return value}
        if views.count>=128,let first=views.keys.first{views.removeValue(forKey:first)}
        let value=BrowserEnvironmentViewModel(sessionID:session.id,model:model);views[session.id]=value;return value
    }
    private func projection(_ session:Session)throws->[String:Any] {
        let vm=view(session),s=vm.snapshot
        return ["source":try s.source.map{try object($0)} as Any? ?? NSNull(),"bound":try s.bound.map{try object($0)} as Any? ?? NSNull(),
                "environments":try object(s.environments),"sourceName":s.sourceName,"isWeb":s.isWeb,"canRegister":s.canRegister,
                "paused":s.paused,"leaseActor":s.leaseActor as Any? ?? NSNull(),"leaseExpires":s.leaseExpires as Any? ?? NSNull(),
                "loadError":s.loadError as Any? ?? NSNull(),"persistenceError":s.persistenceError as Any? ?? NSNull(),
                "instructions":vm.instructions as Any? ?? NSNull()]
    }
    private func source(_ environment:BrowserEnvironmentStore.Environment,scope:Scope)throws->[String:Any] {
        guard let session=model.session(withID:environment.sessionID),!session.archived,case .web=session.kind,!session.usesRemoteBrowser,
              session.createdAt==environment.created,environment.sourceAuthority==scope.source,environment.browserAuthority != nil,environment.browserAuthority==model.browserAccountAuthority,session.webProfile==environment.profile,environment.engine==Self.headlessEngine,
              let workspace=model.workspaces.owner(of:session.id) else {
            throw BrowserEnvironmentStore.Failure("identity_changed","原环境不属于此 Chromium 浏览身份；请在原客户端打开，不会创建替代身份")
        }
        return ["nativeID":session.id,"key":session.origin.map{$0.name+"/"+session.rawID} ?? "local/"+session.rawID,"created":session.createdAt,"workspace":workspace]
    }
    func handle(_ scope:Scope,command:[String:Any],validate:()throws->Void)async throws->[String:Any] {
        try validate();synchronizeAccount()
        guard let action=command["action"] as? String else{throw invalid()}
        if action.hasPrefix("runtime-"){return try await runtime(scope,command:command,validate:validate)}
        guard let target=command["target"] as? [String:Any] else{throw invalid()}
        let session=try model.webBrowserEnvironmentSession(scope,target:target)
        var receipt:[String:Any]?
        if action=="read" {try fields(command,["action","target"])}
        else if action=="query" {
            try fields(command,["action","target","requestID","originalEpoch"])
            let request=try uuid(command["requestID"]),epoch=try uuid(command["originalEpoch"])
            if let old=receipts[request] {
                guard old.scope.nativeEpoch==epoch,old.scope.client==scope.client,old.scope.window==scope.window,
                      old.scope.source==scope.source,old.scope.workspace==scope.workspace,NSDictionary(dictionary:old.target).isEqual(to:target) else{throw invalid()}
                receipt=old.result
            }
        } else if action=="execute" {
            try fields(command,["action","target","requestID","scope","operation"])
            guard let supplied=command["scope"] as? [String:Any],NSDictionary(dictionary:supplied).isEqual(to:scope.json),
                  let operation=command["operation"] as? [String:Any],let kind=operation["kind"] as? String,
                  ["bind","unbind","register","resume","remove","takeover"].contains(kind) else{throw invalid()}
            let request=try uuid(command["requestID"]),data=try JSONSerialization.data(withJSONObject:command,options:.sortedKeys)
            let digest=SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
            if let old=receipts[request] {guard same(old.scope,scope),old.digest==digest else{throw invalid()};receipt=old.result}
            else {
                guard receipts.count<4096 else{throw CocoaError(.fileWriteOutOfSpace)}
                let vm=view(session)
                var value:[String:Any]=["requestID":request,"originalEpoch":scope.nativeEpoch,"originalScope":scope.json,"kind":kind,"outcome":"pending","message":NSNull(),"source":NSNull()]
                // Reserve before touching the original Store. Unknown never
                // falls through to a second bind/register/takeover attempt.
                receipts[request]=Receipt(scope:scope,target:target,digest:digest,result:value)
                do {
                    try validate()
                    switch kind {
                    case "bind":try fields(operation,["kind","environment"]);guard session.isAgentSession,let id=operation["environment"] as? String,vm.snapshot.environments.contains(where:{$0.id==id}) else{throw invalid()}
                    case "unbind":
                        try fields(operation,["kind","environment"])
                        guard session.isAgentSession,let environment=vm.snapshot.bound,
                              operation["environment"] as? String==environment.id,
                              model.browserEnvironments.catalog.bindingCreated?[session.id]==session.createdAt else{throw invalid()}
                    case "register":
                        try fields(operation,["kind","name","environment"])
                        guard vm.snapshot.isWeb,let name=operation["name"] as? String,name.utf8.count<=480 else{throw invalid()}
                        if let environment=vm.snapshot.source {
                            guard operation["environment"] as? String==environment.id else{throw invalid()}
                            _ = try source(environment,scope:scope)
                        }else{guard operation["environment"] is NSNull else{throw invalid()}}
                    case "resume","remove":
                        try fields(operation,["kind","environment"])
                        guard let environment=vm.snapshot.source,operation["environment"] as? String==environment.id else{throw invalid()}
                        _ = try source(environment,scope:scope)
                    case "takeover":
                        try fields(operation,["kind","environment"])
                        guard let environment=vm.snapshot.source ?? vm.snapshot.bound,operation["environment"] as? String==environment.id,
                              vm.snapshot.isWeb || model.browserEnvironments.catalog.bindingCreated?[session.id]==session.createdAt else{throw invalid()}
                        _ = try source(environment,scope:scope)
                    default:throw invalid()
                    }
                    switch kind {
                    case "bind":vm.bind(operation["environment"] as! String)
                    case "unbind":vm.unbind()
                    case "register":vm.register(name:operation["name"] as! String)
                    case "resume":vm.resume()
                    case "remove":vm.remove()
                    case "takeover":
                        let environment=vm.snapshot.source ?? vm.snapshot.bound!
                        let original=try source(environment,scope:scope)
                        try model.browserEnvironments.setPaused(true,environment:environment.id)
                        if !vm.snapshot.isWeb {value["source"]=original}
                    default:break
                    }
                    if kind != "takeover",let message=vm.message {throw BrowserEnvironmentStore.Failure("environment_failed",message)}
                    value["outcome"]="applied"
                } catch {value["outcome"]="rejected";value["message"]=error.localizedDescription}
                receipts[request]?.result=value;receipt=value
            }
        } else{throw invalid()}
        return ["scope":scope.json,"target":target,"projection":try projection(session),"operation":receipt as Any? ?? NSNull()]
    }
    func executor(for session:Session)->Executor? {
        synchronizeAccount()
        guard let value=executors[session.id],value.expires>Date(),session.createdAt==value.created,!session.archived,
              value.account==model.browserEnvironmentAccountIdentity,
              session.origin==nil,session.webProfile==value.profile,
              let current=model.session(withID:session.id),current.createdAt==value.created,!current.archived,
              current.origin==nil,case .web=current.kind,!current.usesRemoteBrowser,current.webProfile==value.profile else{return nil}
        guard (try? model.webBrowserEnvironmentSession(value.scope,target:["nativeID":value.session,"created":value.created])) != nil else{return nil}
        return value
    }
    func matches(_ environment:BrowserEnvironmentStore.Environment,_ executor:Executor)->Bool {
        environment.sessionID==executor.session && environment.created==executor.created && environment.sourceAuthority==executor.scope.source && environment.browserAuthority==executor.account.browserAuthority && environment.profile==executor.profile && environment.engine==Self.headlessEngine
    }
    private func runtime(_ scope:Scope,command:[String:Any],validate:()throws->Void)async throws->[String:Any] {
        guard NativeBusinessHost.isHeadless,let action=command["action"] as? String else{throw invalid()}
        if action=="runtime-enroll" {
            try fields(command,["action","target","instance","browserAuthority"])
            let instance=try uuid(command["instance"])
            guard let supplied=command["browserAuthority"] as? [String:String],Set(supplied.keys)==["account","resource"],
                  let expected=model.browserAccountAuthority,
                  supplied==["account":expected.account,"resource":expected.resource] else{throw BrowserEnvironmentStore.Failure("identity_changed","原 Chromium 页面所属账号身份已变化，没有借用另一份数据")}
            guard let target=command["target"] as? [String:Any] else{throw invalid()}
            let session=try model.webBrowserEnvironmentSession(scope,target:target)
            guard session.origin==nil,case .web=session.kind,!session.usesRemoteBrowser else{throw invalid()}
            if let existing=executor(for:session),same(existing.scope,scope),existing.instance==instance{return ["tab":existing.tab]}
            if let existing=executors[session.id]{retire(existing)}
            guard executors.count<128 else{throw CocoaError(.fileWriteOutOfSpace)}
            let value=Executor(scope:scope,session:session,instance:instance,account:model.browserEnvironmentAccountIdentity);executors[session.id]=value
            return ["tab":value.tab]
        }
        guard let tab=command["tab"] as? String,let executor=executors.values.first(where:{$0.tab==tab}),same(executor.scope,scope),
              let session=model.session(withID:executor.session),self.executor(for:session)===executor else{throw invalid()}
        try validate()
        if action=="runtime-poll" {
            try fields(command,["action","tab"]);executor.expires=Date().addingTimeInterval(20)
            if !jobs.values.contains(where:{$0.executor===executor && !$0.claimed}) {
                guard pollers[tab]==nil else{throw invalid()}
                await withCheckedContinuation {continuation in
                    let token=UUID().uuidString;pollers[tab]=continuation;pollerTokens[tab]=token
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for:.seconds(10));if self?.pollerTokens[tab]==token{self?.wake(tab)}
                    }
                }
            }
            try validate()
            guard self.executor(for:session)===executor else{throw invalid()}
            let now=Date().timeIntervalSince1970*1000
            guard let job=jobs.values.first(where:{$0.executor===executor && !$0.claimed && $0.expires>now}) else{return ["job":NSNull()]}
            do{try job.validate()}catch{jobs.removeValue(forKey:job.id);job.finish(BrowserSessionAutomation.error("lease_expired_or_revoked","原环境授权已撤销"));return ["job":NSNull()]}
            job.claimed=true
            var arguments=job.request;arguments.removeValue(forKey:"target");arguments["expires_ms"]=min(job.expires,now+5000)
            let bytes=try JSONSerialization.data(withJSONObject:arguments,options:.sortedKeys)
            return ["job":["id":job.id,"tab":tab,"requestID":job.request["request_id"] as Any,"expires":job.expires,
                            "expression":"JSON.stringify((\(BrowserDocument.script))(\(String(decoding:bytes,as:UTF8.self))))"]]
        }
        if action=="runtime-authorize" {
            try fields(command,["action","tab","job"])
            guard let id=command["job"] as? String,let job=jobs[id],job.executor===executor,job.claimed,
                  job.expires>Date().timeIntervalSince1970*1000 else{throw invalid()}
            try job.validate();return ["ok":true]
        }
        if action=="runtime-complete" {
            try fields(command,["action","tab","job","value"])
            guard let id=command["job"] as? String,let job=jobs[id],job.executor===executor,job.claimed,
                  let value=command["value"] as? [String:Any],JSONSerialization.isValidJSONObject(value),
                  try JSONSerialization.data(withJSONObject:value).count<=524288 else{throw invalid()}
            jobs.removeValue(forKey:id)
            do{try job.validate();job.finish(value)}catch{job.finish(BrowserSessionAutomation.error("execution_unknown","原授权已改变，原页面动作结果未确认；不会重放"))}
            return ["ok":true]
        }
        if action=="runtime-pause" {try fields(command,["action","tab"]);if let environment=model.browserEnvironments.environment(forSession:session.id){try model.browserEnvironments.setPaused(true,environment:environment.id)};return ["ok":true]}
        if action=="runtime-retire" {try fields(command,["action","tab"]);retire(executor);return ["ok":true]}
        throw invalid()
    }
    private func retire(_ executor:Executor) {
        if executors[executor.session]===executor{executors.removeValue(forKey:executor.session)}
        wake(executor.tab)
        for (id,job) in jobs where job.executor===executor {jobs.removeValue(forKey:id);job.finish(BrowserSessionAutomation.error("execution_unknown","原 Chromium 页面执行端已退役；原请求结果未确认，请核对原请求"))}
    }
    func retire(client:String){for executor in Array(executors.values) where executor.scope.client==client{retire(executor)}}
    func quiesce(){for executor in Array(executors.values){retire(executor)}}
    private func evaluate(_ request:[String:Any],executor:Executor,deadline:Double,validate:@escaping @MainActor ()throws->Void)async->[String:Any] {
        do {try validate()}catch{return BrowserSessionAutomation.error("lease_expired_or_revoked","原环境授权已撤销")}
        guard let session=model.session(withID:executor.session),self.executor(for:session)===executor,deadline>Date().timeIntervalSince1970*1000 else{return BrowserSessionAutomation.error("disconnected","原 Chromium 页面已断开或请求已过期")}
        let bytes:Data = await withCheckedContinuation {continuation in
            let job=Job(executor:executor,request:request,expires:deadline,continuation:continuation,validate:validate);jobs[job.id]=job
            wake(executor.tab)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for:.milliseconds(max(1,min(5000,deadline-Date().timeIntervalSince1970*1000))))
                guard let self,self.jobs[job.id]===job else{return};self.jobs.removeValue(forKey:job.id)
                job.finish(BrowserSessionAutomation.error("execution_unknown","原请求未确认；不会重新执行，请核对原页面"))
            }
        }
        return (try? JSONSerialization.jsonObject(with:bytes)) as? [String:Any] ?? BrowserSessionAutomation.error("invalid_result","原网页回执未能解析")
    }
    func perform(_ request:[String:Any],executor:Executor,validate:@escaping @MainActor ()throws->Void)async->[String:Any] {
        guard let expires=request["expires_ms"] as? Double else{return BrowserSessionAutomation.error("invalid_request","请求缺少过期时间")}
        var arguments=request
        if request["action"] as? String=="wait" {
            guard let timeout=request["timeout_ms"] as? Int,(1...20000).contains(timeout),let selector=request["selector"] as? String,!selector.isEmpty else{return BrowserSessionAutomation.error("invalid_request","wait 需要有界 selector 与 timeout")}
            let end=min(expires,Date().timeIntervalSince1970*1000+Double(timeout))
            while true {
                let value=await evaluate(arguments,executor:executor,deadline:end,validate:validate)
                if value["ok"] as? Bool != true{return value};if value["ready"] as? Bool==true{break}
                guard Date().timeIntervalSince1970*1000<end else{return BrowserSessionAutomation.error("timeout","等待原页面超时，没有重放动作")}
                try? await Task.sleep(for:.milliseconds(50))
            }
            arguments["action"]="observe"
        }
        let value=await evaluate(arguments,executor:executor,deadline:expires,validate:validate)
        return value.merging(["session_id":executor.session,"tab_id":executor.tab,"host":Self.headlessEngine]){_,new in new}
    }
    private struct BrowserReceipt {
        let fingerprint:String,authority:[String:String],actorCreated:UInt64?,sourceID:String?,sourceCreated:UInt64?,sourceAuthority:String?,workspace:String?
        let account:AccountIdentity
        var result:[String:Any]
    }
    private var browserReceipts:[String:BrowserReceipt] = [:]
    private func browserAuthority(_ request:[String:Any])->[String:String] {
        let target=request["target"] as? [String:Any] ?? request
        return ["environment","actor","session"].reduce(into:[:]){if let value=target[$1] as? String{$0[$1]=value}}
    }
    private func browserRecord(_ request:[String:Any],fingerprint:String)->BrowserReceipt {
        let authority=browserAuthority(request),actor=authority["actor"].flatMap{model.session(withID:$0)}
        let environment=authority["environment"].flatMap{try? model.browserEnvironments.environment($0)} ?? (authority["environment"]==nil ? actor.flatMap{model.browserEnvironments.bound(to:$0.id,created:$0.createdAt)}:nil)
        let sourceID=environment?.sessionID ?? authority["session"],source=sourceID.flatMap{model.session(withID:$0)}
        return BrowserReceipt(fingerprint:fingerprint,authority:authority,actorCreated:actor?.createdAt,sourceID:sourceID,sourceCreated:source?.createdAt,
            sourceAuthority:environment?.sourceAuthority ?? source.flatMap{executor(for:$0)?.scope.source},workspace:source.flatMap{model.workspaces.owner(of:$0.id)},account:model.browserEnvironmentAccountIdentity,
            result:BrowserSessionAutomation.error("request_pending","原请求尚未返回；请仅查询原请求，不重复执行"))
    }
    private func browserQuery(_ original:String,authority:[String:String])->[String:Any] {
        guard let record=browserReceipts[original] else{return BrowserSessionAutomation.error("request_unknown","原运行代没有此请求回执；不会重放")}
        guard record.authority==authority,
              record.actorCreated==nil || authority["actor"].flatMap({model.session(withID:$0)?.createdAt})==record.actorCreated,
              record.sourceCreated==nil || record.sourceID.flatMap({model.session(withID:$0)?.createdAt})==record.sourceCreated else {
            return BrowserSessionAutomation.error("request_scope_changed","原请求的任务、环境或网页创建身份不匹配；没有重放")
        }
        if let source=record.sourceAuthority,let workspace=record.workspace,
           (try? model.validateBrowserEnvironmentSource(source:source,workspace:workspace))==nil {
            return BrowserSessionAutomation.error("request_scope_changed","原请求账号来源已变化；不能借另一个浏览身份查询或执行")
        }
        return record.result.merging(["request_id":original,"account_epoch":String(record.account.epoch),"authority_current":record.account==model.browserEnvironmentAccountIdentity]){_,new in new}
    }
    private func browserFingerprint(_ request:[String:Any])->String? {
        var payload=request;payload.removeValue(forKey:"expires_ms");payload.removeValue(forKey:"request_id")
        guard let data=try? JSONSerialization.data(withJSONObject:payload,options:.sortedKeys) else{return nil}
        return SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
    }
    /// A process receipt is checked before the Model's outer duplicate fence.
    /// Fingerprint and original actor/source/birth checks are identical to query.
    /// Missing receipts never permit another admission or another execution.
    func receivedBrowserRequest(_ request:[String:Any])->[String:Any]? {
        synchronizeAccount()
        guard let id=request["request_id"] as? String,let old=browserReceipts[id] else{return nil}
        guard browserFingerprint(request)==old.fingerprint else{return BrowserSessionAutomation.error("request_conflict","原 request_id 已对应另一条请求；没有执行")}
        return browserQuery(id,authority:browserAuthority(request))
    }
    func browser(_ request:[String:Any])async->[String:Any] {
        synchronizeAccount()
        let action=request["action"] as? String ?? "",requestID=request["request_id"] as? String ?? ""
        if action=="environment_query",let original=request["original_request"] as? String {
            guard Set(request.keys).isSubset(of:["op","action","request_id","expires_ms","original_request","authority"]),
                  !original.isEmpty,original.utf8.count<=128,let authority=request["authority"] as? [String:String],
                  Set(authority.keys).isSubset(of:["environment","actor","session"]),
                  authority.values.allSatisfy({!$0.isEmpty && $0.utf8.count<=512 && !$0.contains("\0")}) else{return BrowserSessionAutomation.error("invalid_request","需要原 request_id 与原任务/环境或网页权威")}
            return browserQuery(original,authority:authority)
        }
        guard !requestID.isEmpty,requestID.utf8.count<=128 else{return BrowserSessionAutomation.error("invalid_request","需要原 request_id")}
        guard let fingerprint=browserFingerprint(request) else{return BrowserSessionAutomation.error("invalid_request","原请求无法编码")}
        if let received=receivedBrowserRequest(request){return received}
        guard browserReceipts.count<4096 else{return BrowserSessionAutomation.error("capacity","原请求回执已满；没有执行")}
        browserReceipts[requestID]=browserRecord(request,fingerprint:fingerprint)
        let result=await browserOperation(request,action:action)
        browserReceipts[requestID]?.result=result
        return browserQuery(requestID,authority:browserAuthority(request))
    }
    private func browserOperation(_ request:[String:Any],action:String)async->[String:Any] {
        if action.hasPrefix("environment_"){return model.handleBrowserEnvironmentCommand(request)}
        guard ["observe","wait","act","navigate"].contains(action),let target=request["target"] as? [String:Any],
              let id=target["environment"] as? String,let actor=target["actor"] as? String,let token=target["lease"] as? String else {
            return BrowserSessionAutomation.error("environment_required","Web 页面仅通过原环境、绑定任务和租约执行；读取不会打开页面")
        }
        do {
            let store=model.browserEnvironments,environment=try store.environment(id),source=try model.environmentSource(environment)
            try model.requireBrowserEnvironmentActor(actor)
            guard let actorSession=model.session(withID:actor) else{throw CocoaError(.fileReadUnknown)}
            guard let executor=executor(for:source),matches(environment,executor) else{throw BrowserEnvironmentStore.Failure("not_ready","原 Chromium 执行端未就绪，没有准备替代网页")}
            if let tab=target["tab"] as? String {guard tab==executor.tab else{throw BrowserEnvironmentStore.Failure("stale_tab","原 tab 已退役，请查询并观察")}}
            else if action != "observe" {throw BrowserEnvironmentStore.Failure("tab_required","动作需要原精确 tab ID")}
            try store.begin(id,actor:actor,token:token,now:Date().timeIntervalSince1970*1000,actorCreated:actorSession.createdAt)
            defer{store.finish(id)}
            return await perform(request,executor:executor,validate:{[weak self,weak executor] in
                guard let self,let executor,let current=self.model.session(withID:source.id),self.executor(for:current)===executor,
                      current.createdAt==source.createdAt,self.model.session(withID:actor)?.createdAt==actorSession.createdAt,self.matches(environment,executor) else{throw CocoaError(.fileReadUnknown)}
                try self.model.requireBrowserEnvironmentActor(actor)
                try store.validate(id,actor:actor,token:token,now:Date().timeIntervalSince1970*1000,actorCreated:actorSession.createdAt)
            })
        }catch{return model.browserEnvironmentFailure(error)}
    }
}
