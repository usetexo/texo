import AppKit
import TexoCore
import CryptoKit
import Darwin
import Foundation

/// Process lifetime only; all business state remains in WorkspaceModel and its
/// existing Vault/SyncCoordinator. Constructed before either writable singleton.
@MainActor final class NativeBusinessHost {
    private final class StartupGate:@unchecked Sendable {
        private let lock=NSLock()
        private var ready=false
        func started(){lock.lock();ready=true;lock.unlock()}
        func hasStarted()->Bool {lock.lock();defer{lock.unlock()};return ready}
    }
    /// Keeps the original ownership failure visible; a stale socket left by a
    /// reboot otherwise reduces every startup error to the handoff's error.
    struct StartupFailure:Error,CustomStringConvertible {
        let initial:Error
        let handoff:Error?
        var description:String {
            "Primary host startup failed: \(Self.describe(initial)); handoff: \(handoff.map(Self.describe) ?? "not confirmed by primary host")"
        }
        private static func describe(_ error:Error)->String {
            let value=error as NSError
            return "\(value.domain) Code=\(value.code) \(value.localizedDescription)"
        }
    }
    static private(set) var current:NativeBusinessHost?
    static var isHeadless:Bool {ProcessInfo.processInfo.arguments.contains("--business-host-stdio")}
    let headless:Bool
    let owner:WorkspaceCommandLease
    let layout:WorkspaceCommandLease
    let account:WorkspaceCommandLease
    let profileJarAdmission:BrowserProfileJarAdmission
    let epoch=UUID().uuidString.lowercased()
    private let binarySHA256:String
    private var server:WorkspaceCommandServer?
    private weak var model:WorkspaceModel?
    private var agentSettings:NativeAgentSettings?
    private let agentToolPreferences = NativeAgentToolPreferences()
    private let telemetryCollection = WebTelemetryCollection()
    private var agentConfiguration:[String:String]?
    private let draining=NativeBusinessDrain()
    private var releasePublished = false
    private var phase:String {draining.phase.rawValue}
    private var inFlight=0
    private var clients:[String:Date]=[:]
    private var parentEnded=false
    private var hadClient=false
    private var modelClaimed=false

    func claimModelLease()->WorkspaceCommandServer.OwnerLease? {
        guard !modelClaimed else {return nil}
        modelClaimed=true
        return layout
    }

    private init(headless:Bool) throws {
        self.headless=headless
        let root=Paths.root()
        owner=try WorkspaceCommandLease(root:root,name:"business-host")
        layout=try WorkspaceCommandLease(root:root,name:"layout")
        account=try WorkspaceCommandLease(root:root,name:"browser-account")
        try Self.validateRelease(root:root,resource:owner.resource)
        let rootOwner=owner,layoutOwner=layout,accountOwner=account
        try WebCredentialVault.reserveSharedOwnership(root:root,allowLegacyMigration:!headless,validation:{
            try rootOwner.check();try layoutOwner.check();try accountOwner.check()
        })
        _ = try LayoutTransactionJournal(root:root).identity(account:"startup-validation")
        profileJarAdmission=try NativeProfileJarLifecycle.prepare(root:root)
        // No Model migration/settings/layout writer is constructed over an
        // unreadable or ephemeral account Vault.
        guard !WebCredentialVault.shared.isEphemeral,WebCredentialVault.shared.flushNow() else {throw CocoaError(.fileReadCorruptFile)}
        guard let executable=Bundle.main.executableURL else {throw CocoaError(.fileReadUnknown)}
        binarySHA256=SHA256.hash(data:try Data(contentsOf:executable,options:.mappedIfSafe)).map{String(format:"%02x",$0)}.joined()
    }
    static func prepare(headless requested:Bool? = nil) throws {
        guard current == nil else {return}
        let headless=requested ?? isHeadless
        do {current=try NativeBusinessHost(headless:headless)}
        catch {
            // A GUI can request a protocol-checked, ordered handoff. No signals,
            // stale socket removal, old-host fallback or takeover after timeout.
            guard !headless else {throw error}
            let handedOff:Bool
            do {handedOff=try requestGUIHandoff()}
            catch let handoff {throw StartupFailure(initial:error,handoff:handoff)}
            guard handedOff else {throw StartupFailure(initial:error,handoff:nil)}
        }
        guard let owner=current else {throw CocoaError(.fileLocking)}
        try owner.profileJarAdmission.bindOwnerValidation { [weak owner] in
            guard let owner,current === owner,[.starting,.ready].contains(owner.draining.phase) else {throw CocoaError(.fileLocking)}
            try owner.check()
        }
    }
    private static func validateRelease(root:String,resource:String) throws {
        try BrowserVaultOwnership.checkPaths(root:root,children:["run/business-host-release.json"])
        try NativeBusinessRelease.validate(root:root,resource:resource)
    }
    func check() throws {try owner.check();try layout.check();try account.check()}
    func profileCleanupBinding(for candidate:WorkspaceModel)->BrowserProfileCleanupBinding? {
        guard model === candidate,draining.acceptsOperations,(try? check()) != nil else {return nil}
        return .init(ownerEpoch:epoch,ownerResource:owner.resource,mode:headless ? "headless":"gui")
    }
    func downloadSourceIdentity(profile:String?,engine:WebEngine)->WebDownloads.SourceIdentity? {
        guard draining.acceptsOperations,(try? check()) != nil,let authority=model?.browserAccountAuthority,
              profileJarAdmission.allowsJar(profile) else {return nil}
        return .init(profile:profile?.lowercased() ?? "",authority:authority,ownerEpoch:epoch,ownerResource:owner.resource,engine:engine.rawValue)
    }
    func perform(_ operation:@MainActor () async -> Data) async -> Data {
        do {
            try check()
            for token in clients.filter({$0.value<=Date()}).map(\.key) {
                clients.removeValue(forKey:token);agentSettings?.retire(client:token);model?.retireNativeAgentObservations(client:token);model?.retireRemoteAgentSettings(client:token);model?.retireWebPeek(client:token);model?.retireWebSyncSettings(client:token);model?.retireWebBrowserEnvironments(client:token);await telemetryCollection.retire(client:token)
            }
            guard draining.acceptsOperations else {throw CocoaError(.fileLocking)}
            inFlight+=1;defer{inFlight-=1}
            let output=await operation()
            try check()
            return output
        } catch {return Data(#"{"version":1,"outcome":"unknown","error":"Business source or host is changing; the original request is unconfirmed and the recovery record has been preserved."}"#.utf8)}
    }
    func start(model:WorkspaceModel) throws {
        guard server == nil else {return}
        self.model=model
        agentSettings=NativeAgentSettings(saved:{[weak model] path in model?.refreshCtxAgentConfiguration(path:path)})
        server=try WorkspaceCommandServer(root:owner.root,name:"business-host",ownerLease:owner) { [weak self] input in
            guard let self else {return Data("{}".utf8)}
            return await self.control(input)
        }
        draining.ready()
    }
    func configurationSaved(path:String) {
        guard path.hasPrefix("/"),path.utf8.count<=4096,!path.contains("\0"),(try? check()) != nil else {return}
        agentConfiguration=["id":UUID().uuidString.lowercased(),"path":path]
    }
    private func status()->[String:Any] {
        var value:[String:Any] = ["protocol":1,"runtime":"texo-native-business","mode":headless ? "headless":"gui",
         "phase":phase,"epoch":epoch,"resource":owner.resource,"pid":getpid(),
         "nativeSHA256":binarySHA256,"buildSHA":Build.sha,"coreBuildSHA":Build.coreSHA,
         "inputSHA256":Bundle.main.object(forInfoDictionaryKey:"TexoNativeBusinessInputSHA") as? String ?? "unknown",
         "activationPolicy":NSApp.activationPolicy().rawValue,"active":NSApp.isActive,"visibleWindows":NSApp.windows.filter(\.isVisible).count,"windows":NSApp.windows.count,
         "capabilities":["layout-transactions-v1","browser-account-v2","client-leases-v1","ordered-handoff-v1","quiesced-release-v1","attention-projection-v1","agent-settings-v1","remote-agent-settings-v1","web-peek-v1","agent-tool-preferences-v1","archives-owner-v1","sidebar-presentation-v1","offline-history-local-v1","offline-reconnect-intents-v1","offline-draft-text-v1","agent-draft-handoff-v1","agent-draft-online-edit-v1","agent-draft-prepare-query-v1","native-agent-connection-v1","native-agent-control-access-v1","native-agent-attachments-v1","native-agent-attachment-submission-v1","native-agent-command-submission-v1","native-agent-prepared-steer-v1","native-agent-approval-control-v1","native-agent-question-control-v1","native-agent-stop-control-v1","native-agent-selection-control-v1","sync-settings-v1","saved-prompts-v1","remote-settings-v1","telemetry-preferences-v1","telemetry-recovery-v1","browser-environments-v1"],
         "sidebarPresentation":model?.sidebarPresentationMarker ?? ["state":"uninitialized","revision":"0"],
         "profileCleanup":model?.browserProfileCleanupMarker ?? ["version":1,"state":"uninitialized","jarAdmissionProvider":false,"canMainDeleteProfile":false],
         "archiveScope":model?.archiveCommands.sourceEpoch ?? "unavailable",
         "leaseSeconds":30]
        value["capabilities"]=(value["capabilities"] as! [String])+["telemetry-collection-v1"]
        if let agentConfiguration {value["agentConfiguration"]=agentConfiguration}
        return value
    }
    private func control(_ data:Data) async -> Data {
        var result:[String:Any]
        var drainReply=false
        var sidebarRead=false
        defer {if drainReply,draining.endControlReply() {scheduleExit()}}
        do {
            try check()
            for token in clients.filter({$0.value<=Date()}).map(\.key) {
                clients.removeValue(forKey:token);agentSettings?.retire(client:token);model?.retireNativeAgentObservations(client:token);model?.retireRemoteAgentSettings(client:token);model?.retireWebPeek(client:token);model?.retireWebSyncSettings(client:token);model?.retireWebBrowserEnvironments(client:token);await telemetryCollection.retire(client:token)
            }
            guard let command=try JSONSerialization.jsonObject(with:data) as? [String:Any],let action=command["action"] as? String else {throw CocoaError(.coderInvalidValue)}
            if action=="hello",Set(command.keys)==["action"] {result=status()}
            else {
                guard command["epoch"] as? String==epoch,command["resource"] as? String==owner.resource else {throw CocoaError(.fileReadUnknown)}
                if action=="sidebar-presentation",Set(command.keys)==["action","epoch","resource","client","workspace","source"],
                   let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                   let workspace=command["workspace"] as? String,let source=command["source"] as? String,
                   draining.acceptsOperations,let model {
                    sidebarRead=true
                    let value=try model.webSidebarPresentation(workspace:workspace,source:source)
                    try check();result=status();result["value"]=value;result["outcome"]="read"
                } else if action=="browser-environments",Set(command.keys)==["action","epoch","resource","client","window","document","source","workspace","command"],
                          let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                          let window=command["window"] as? String,!window.isEmpty,window.utf8.count<=128,
                          let document=command["document"] as? String,UUID(uuidString:document) != nil,
                          let source=command["source"] as? String,let workspace=command["workspace"] as? String,
                          let input=command["command"] as? [String:Any],draining.acceptsOperations,let model {
                    sidebarRead=true;inFlight+=1;defer{inFlight-=1}
                    let scope=WebBrowserEnvironments.Scope(nativeEpoch:epoch,resource:owner.resource,client:token,window:window,document:document,source:source,workspace:workspace)
                    let value=try await model.webBrowserEnvironmentCommand(scope,command:input,validate:{[self] in
                        try check();guard clients[token].map({$0 > Date()}) == true,draining.acceptsOperations else{throw CocoaError(.fileLocking)}
                    })
                    try check();result=status();result["value"]=value;result["outcome"]="read"
                } else if action=="saved-prompts",Set(command.keys)==["action","epoch","resource","client","window","document","source","workspace","command"],
                          let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                          let window=command["window"] as? String,!window.isEmpty,window.utf8.count<=128,
                          let document=command["document"] as? String,UUID(uuidString:document) != nil,
                          let source=command["source"] as? String,let workspace=command["workspace"] as? String,
                          let input=command["command"] as? [String:Any],draining.acceptsOperations,let model {
                    sidebarRead=true;inFlight+=1;defer{inFlight-=1}
                    let binding=WebSavedPrompts.Binding(nativeEpoch:epoch,resource:owner.resource,client:token,window:window,document:document,source:source,workspace:workspace)
                    let value=try model.webSavedPrompts(binding,command:input)
                    try check();result=status();result["value"]=value;result["outcome"]="read"
                } else if action=="remote-settings",Set(command.keys)==["action","epoch","resource","client","window","document","source","workspace","command"],
                          let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                          let window=command["window"] as? String,!window.isEmpty,window.utf8.count<=128,
                          let document=command["document"] as? String,UUID(uuidString:document) != nil,
                          let source=command["source"] as? String,let workspace=command["workspace"] as? String,
                          let input=command["command"] as? [String:Any],draining.acceptsOperations,let model {
                    sidebarRead=true;inFlight+=1;defer{inFlight-=1}
                    let binding=WebRemoteSettings.Binding(nativeEpoch:epoch,resource:owner.resource,client:token,window:window,document:document,source:source,workspace:workspace)
                    let value=try await model.webRemoteSettings(binding,command:input,validating:{[self] in
                        try check();guard clients[token].map({$0 > Date()}) == true,draining.acceptsOperations else{throw CocoaError(.fileLocking)}
                    })
                    try check();result=status();result["value"]=value;result["outcome"]="read"
                } else if action=="telemetry-collection",Set(command.keys)==["action","epoch","resource","client","window","document","source","workspace"],
                          let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                          let window=command["window"] as? String,let document=command["document"] as? String,
                          let source=command["source"] as? String,let workspace=command["workspace"] as? String,
                          headless,draining.acceptsOperations,let model {
                    inFlight+=1;defer{inFlight-=1}
                    let binding=WebTelemetryCollection.Binding(nativeEpoch:epoch,resource:owner.resource,client:token,window:window,document:document,source:source,workspace:workspace)
                    let collectionGeneration=telemetryCollection.generation
                    let value=try await model.webTelemetryCollection(binding,service:telemetryCollection,validating:{[self] in
                        try check();guard telemetryCollection.generation==collectionGeneration,!parentEnded,clients[token].map({$0 > Date()}) == true,draining.acceptsOperations else{throw CocoaError(.fileLocking)}
                    })
                    try check();result=status();result["value"]=value;result["outcome"]="read"
                } else if action=="telemetry-collection-retire",Set(command.keys)==["action","epoch","resource","client"],
                          let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true {
                    await telemetryCollection.retire(client:token);result=status()
                } else if action=="telemetry-preferences",Set(command.keys)==["action","epoch","resource","client","window","document","source","workspace","command"],
                          let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                          let window=command["window"] as? String,!window.isEmpty,window.utf8.count<=128,
                          let document=command["document"] as? String,UUID(uuidString:document) != nil,
                          let source=command["source"] as? String,let workspace=command["workspace"] as? String,
                          let input=command["command"] as? [String:Any],draining.acceptsOperations,let model {
                    inFlight+=1;defer{inFlight-=1}
                    let binding=WebTelemetryPreferences.Binding(nativeEpoch:epoch,resource:owner.resource,client:token,window:window,document:document,source:source,workspace:workspace)
                    let value=try await model.webTelemetryPreferences(binding,command:input,validating:{[self] in
                        try check();guard clients[token].map({$0 > Date()}) == true,draining.acceptsOperations else{throw CocoaError(.fileLocking)}
                    })
                    try check();result=status();result["value"]=value;result["outcome"]="read"
                } else if action=="sync-settings",Set(command.keys)==["action","epoch","resource","client","window","document","source","workspace","command"],
                          let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                          let window=command["window"] as? String,!window.isEmpty,window.utf8.count<=128,
                          let document=command["document"] as? String,UUID(uuidString:document) != nil,
                          let source=command["source"] as? String,let workspace=command["workspace"] as? String,
                          let input=command["command"] as? [String:Any],draining.acceptsOperations,let model {
                    sidebarRead=true;inFlight+=1;defer{inFlight-=1}
                    let binding=WebSyncSettings.Binding(epoch:epoch,resource:owner.resource,client:token,window:window,document:document,source:source,workspace:workspace)
                    let value=try await model.webSyncSettings(binding,command:input,validating:{[self] in
                        try check();guard clients[token].map({$0 > Date()}) == true,draining.acceptsOperations else{throw CocoaError(.fileLocking)}
                    })
                    try check();result=status();result["value"]=value;result["outcome"]="read"
                } else if action=="native-attachment-picker",Set(command.keys)==["action","epoch","resource","client","window","document","source","workspace","command"],
                          let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                          let window=command["window"] as? String,!window.isEmpty,window.utf8.count<=128,
                          let document=command["document"] as? String,UUID(uuidString:document) != nil,
                          let source=command["source"] as? String,let workspace=command["workspace"] as? String,
                          let input=command["command"] as? [String:Any],draining.acceptsOperations,let model {
                    sidebarRead=true;inFlight+=1;defer{inFlight-=1}
                    let scope=AgentDraftHandoff.Scope(nativeEpoch:epoch,resource:owner.resource,client:token,window:window,document:document,source:source,workspace:workspace)
                    let value=await model.webNativeAttachmentPicker(scope:scope,command:input,validate:{[self] in try check();guard clients[token].map({$0 > Date()}) == true,draining.acceptsOperations else {throw CocoaError(.fileLocking)}})
                    try check();result=status();result["value"]=value;result["outcome"]="read"
                } else if action=="native-agent",Set(command.keys)==["action","epoch","resource","client","window","document","source","workspace","command"],
                          let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                          let window=command["window"] as? String,!window.isEmpty,window.utf8.count<=128,
                          let document=command["document"] as? String,UUID(uuidString:document) != nil,
                          let source=command["source"] as? String,let workspace=command["workspace"] as? String,
                          let input=command["command"] as? [String:Any],draining.acceptsOperations,let model {
                    sidebarRead=true;inFlight+=1;defer{inFlight-=1}
                    let scope=NativeAgentConnection.Scope(nativeEpoch:epoch,resource:owner.resource,client:token,window:window,document:document,source:source,workspace:workspace)
                    let value=try await model.webNativeAgentCommand(scope:scope,command:input,validate:{[self] in
                        try check()
                        guard clients[token].map({$0 > Date()}) == true,draining.acceptsOperations else {throw CocoaError(.fileLocking)}
                    })
                    try check();result=status();result["value"]=value;result["outcome"]="read"
                } else if action=="online-draft",Set(command.keys)==["action","epoch","resource","client","window","document","source","workspace","command"],
                          let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                          let window=command["window"] as? String,!window.isEmpty,window.utf8.count<=128,
                          let document=command["document"] as? String,UUID(uuidString:document) != nil,
                          let source=command["source"] as? String,let workspace=command["workspace"] as? String,
                          let input=command["command"] as? [String:Any],draining.acceptsOperations,let model {
                    sidebarRead=true;inFlight+=1;defer{inFlight-=1}
                    let scope=AgentDraftHandoff.Scope(nativeEpoch:epoch,resource:owner.resource,client:token,window:window,document:document,source:source,workspace:workspace)
                    let value=try await model.webOnlineDraftCommand(scope:scope,command:input,validate:{[self] in
                        try check()
                        guard clients[token].map({$0 > Date()}) == true,draining.acceptsOperations else {throw CocoaError(.fileLocking)}
                    })
                    try check();result=status();result["value"]=value;result["outcome"]="read"
                } else if action=="offline-session",Set(command.keys)==["action","epoch","resource","client","window","document","source","workspace","command"],
                          let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                          let window=command["window"] as? String,!window.isEmpty,window.utf8.count<=128,
                          let document=command["document"] as? String,!document.isEmpty,document.utf8.count<=256,
                          let source=command["source"] as? String,let workspace=command["workspace"] as? String,
                          let input=command["command"] as? [String:Any],draining.acceptsOperations,let model {
                    sidebarRead=true;inFlight+=1;defer{inFlight-=1}
                    let scope=OfflineSessionCommandService.Scope(epoch:epoch,resource:owner.resource,client:token,window:window,document:document,source:source,workspace:workspace)
                    let value=try await model.webOfflineSessionCommand(scope:scope,command:input,validate:{ [self] in
                        try check()
                        guard clients[token].map({$0 > Date()}) == true,draining.acceptsOperations else {throw CocoaError(.fileLocking)}
                    })
                    try check();result=status();result["value"]=value;result["outcome"]="read"
                } else if action=="attention",(Set(command.keys)==["action","epoch","resource","client","workspace","source"] || Set(command.keys)==["action","epoch","resource","client","workspace","source","seen"]),
                   let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                   let workspace=command["workspace"] as? String,let source=command["source"] as? String,
                   draining.acceptsOperations,let model {
                    result=status()
                    if command["seen"] != nil && !(command["seen"] is [String:Any]) {throw CocoaError(.coderInvalidValue)}
                    result["value"]=try model.webAttentionSnapshot(workspace:workspace,source:source,seen:command["seen"] as? [String:Any])
                    try check()
                    result["outcome"]="read"
                } else if action=="archives",Set(command.keys)==["action","epoch","resource","client","window","document","source","scope","command"],
                          let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                          let window=command["window"] as? String,!window.isEmpty,window.utf8.count<=128,
                          let document=command["document"] as? String,!document.isEmpty,document.utf8.count<=256,
                          let source=command["source"] as? String,let input=command["command"] as? [String:Any],
                          draining.acceptsOperations,let model,command["scope"] as? String==model.archiveCommands.sourceEpoch {
                    inFlight+=1;defer{inFlight-=1}
                    let value=try await model.webArchiveCommand(source:source,command:input)
                    try check();result=status();result["value"]=value;result["outcome"]="read"
                } else if action=="web-peek",Set(command.keys)==["action","epoch","resource","client","window","document","source","workspace","command"],
                          let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                          let window=command["window"] as? String,let document=command["document"] as? String,
                          let source=command["source"] as? String,let workspace=command["workspace"] as? String,
                          let input=command["command"] as? [String:Any],draining.acceptsOperations,let model {
                    inFlight+=1;defer{inFlight-=1}
                    let scope=NativeWebPeek.Scope(nativeEpoch:epoch,resource:owner.resource,client:token,window:window,document:document,source:source,workspace:workspace)
                    let value=try await model.webPeekCommand(scope,command:input,validate:{[self] in
                        try check();guard clients[token].map({$0 > Date()}) == true,draining.acceptsOperations else {throw CocoaError(.fileLocking)}
                    })
                    try check();result=status();result["value"]=value;result["outcome"]="read"
                } else if action=="remote-agent-settings",Set(command.keys)==["action","epoch","resource","client","window","document","source","workspace","command"],
                          let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                          let window=command["window"] as? String,let document=command["document"] as? String,
                          let source=command["source"] as? String,let workspace=command["workspace"] as? String,
                          let input=command["command"] as? [String:Any],draining.acceptsOperations,let model {
                    inFlight+=1;defer{inFlight-=1}
                    let scope=NativeRemoteAgentSettings.Scope(nativeEpoch:epoch,resource:owner.resource,client:token,window:window,document:document,source:source,workspace:workspace)
                    let value=try await model.webRemoteAgentSettings(scope,command:input,validate:{[self] in
                        try check();guard clients[token].map({$0 > Date()}) == true,draining.acceptsOperations else {throw CocoaError(.fileLocking)}
                    })
                    try check();result=status();result["value"]=value;result["outcome"]="read"
                } else if action=="agent-settings",Set(command.keys)==["action","epoch","resource","client","window","document","command"],
                          let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                          let window=command["window"] as? String,let document=command["document"] as? String,
                          let input=command["command"] as? [String:Any],draining.acceptsOperations,let agentSettings {
                    inFlight+=1;defer{inFlight-=1}
                    let value=try await agentSettings.handle(client:token,window:window,document:document,command:input)
                    try check();result=status();result["value"]=value;result["outcome"]="read"
                } else if action=="agent-tool-preferences",Set(command.keys)==["action","epoch","resource","client","window","document","command"],
                          let token=command["client"] as? String,clients[token].map({$0 > Date()}) == true,
                          let window=command["window"] as? String,let document=command["document"] as? String,
                          let input=command["command"] as? [String:Any],draining.acceptsOperations {
                    inFlight+=1;defer{inFlight-=1}
                    let value=try agentToolPreferences.handle(client:token,window:window,document:document,command:input)
                    try check();result=status();result["value"]=value;result["outcome"]="read"
                } else if ["attach","heartbeat","detach"].contains(action),let token=command["client"] as? String,UUID(uuidString:token) != nil,
                   Set(command.keys)==["action","epoch","resource","client"] {
                    if action=="detach" {clients.removeValue(forKey:token);agentSettings?.retire(client:token);model?.retireNativeAgentObservations(client:token);model?.retireRemoteAgentSettings(client:token);model?.retireWebPeek(client:token);model?.retireWebSyncSettings(client:token);model?.retireWebBrowserEnvironments(client:token);await telemetryCollection.retire(client:token)}
                    else {
                        guard phase=="ready",action=="attach" || clients[token] != nil else {throw CocoaError(.fileLocking)}
                        clients[token]=Date().addingTimeInterval(30);hadClient=true
                    }
                    if action=="detach",headless,clients.isEmpty {
                        draining.beginControlReply();drainReply=true
                        guard await drain(reason:.lastClient) else {throw CocoaError(.fileWriteUnknown)}
                        requestExit()
                    }
                    result=status()
                } else if action=="handoff",headless,Set(command.keys)==["action","epoch","resource","nativeSHA256"],
                          command["nativeSHA256"] as? String==binarySHA256 {
                    draining.beginControlReply();drainReply=true
                    guard await drain(reason:.guiHandoff,retryBlocked:true) else {throw CocoaError(.fileWriteUnknown)}
                    result=status();result["outcome"]="released"
                    requestExit()
                } else {throw CocoaError(.featureUnsupported)}
            }
        }catch {result=status();result["outcome"]="blocked";result["message"]="Business host is not yet confirmed; writes were halted and original records were preserved."}
        guard let output=try? JSONSerialization.data(withJSONObject:result,options:.sortedKeys) else { return Data("{}".utf8) }
        if sidebarRead && output.count > 8*1024*1024 {
            var limited=status();limited["outcome"]="blocked";limited["message"]="Sidebar projection exceeded the single-read limit; truncated data was not returned."
            return (try? JSONSerialization.data(withJSONObject:limited,options:.sortedKeys)) ?? Data("{}".utf8)
        }
        return output
    }
    var quitFailureMessage: String {
        switch draining.blockedStage {
        case .inFlight: return L10n.tr("Background operations are still finishing. Retry installation.")
        case .sync: return L10n.tr("Sync is still stopping. Retry installation.")
        case .writes: return L10n.tr("Workspace or settings changes could not be saved. Retry installation.")
        case .vault: return L10n.tr("The local vault could not be saved. Retry installation.")
        default: return L10n.tr("The app could not finish quitting. Retry installation.")
        }
    }

    func prepareGUIShutdown(model:WorkspaceModel) async -> Bool {
        self.model=model
        if await drain(reason:.guiShutdown,retryBlocked:true) { return true }
        // AppKit keeps the windows alive on failure. Only the verified GUI
        // owner can resume, and never once a release proof may be visible.
        if !headless, !releasePublished, (try? check()) != nil, draining.cancelGUIShutdown() {
            model.sync.resumeAfterCancelledShutdown()
        }
        return false
    }
    private func saveRelease(reason:String) throws {
        try check()
        let root=owner.root,directory=URL(fileURLWithPath:root+"/run")
        try BrowserVaultOwnership.checkPaths(root:root,children:["run/business-host-release.json"])
        let temporary=directory.appendingPathComponent(".business-release-"+UUID().uuidString)
        let final=directory.appendingPathComponent("business-host-release.json")
        var result=status();result["outcome"]="quiesced";result["reason"]=reason;result["phase"]="released"
        let bytes=try JSONSerialization.data(withJSONObject:result,options:.sortedKeys)
        let fd=open(temporary.path,O_CREAT|O_EXCL|O_WRONLY|O_NOFOLLOW|O_CLOEXEC,0o600)
        guard fd>=0 else {throw CocoaError(.fileWriteUnknown)}
        defer{close(fd);unlink(temporary.path)}
        try bytes.withUnsafeBytes {raw in
            var at=0
            while at<raw.count {let n=Darwin.write(fd,raw.baseAddress!.advanced(by:at),raw.count-at);guard n>0 else {throw CocoaError(.fileWriteUnknown)};at+=n}
        }
        guard fsync(fd)==0,rename(temporary.path,final.path)==0 else {throw CocoaError(.fileWriteUnknown)}
        releasePublished = true
        let dir=open(directory.path,O_RDONLY|O_DIRECTORY|O_CLOEXEC);guard dir>=0 else {throw CocoaError(.fileWriteUnknown)}
        defer{close(dir)}
        guard fsync(dir)==0 else {throw CocoaError(.fileWriteUnknown)}
        try check()
    }
    private func drain(reason:NativeBusinessDrain.Reason,retryBlocked:Bool=false) async -> Bool {
        await draining.run(reason:reason,retryBlocked:retryBlocked) { [self] stage,firstReason in
            do {
                try check()
                guard let model else {return false}
                switch stage {
                case .inFlight:
                    // A long page poll is presentation transport, not pending
                    // business IO. Retire it and settle claimed jobs before
                    // waiting for original Model/Vault handoff barriers.
                    model.quiesceWebBrowserEnvironments()
                    let until=Date().addingTimeInterval(8)
                    while inFlight>0,Date()<until {try? await Task.sleep(for:.milliseconds(20))}
                    return inFlight==0
                case .sync:return await model.sync.stopForBusinessHost()
                case .writes:return await model.flushBusinessWrites()
                case .vault:return WebCredentialVault.shared.flushNow()
                case .release:
                    guard headless || model.sync.pendingCard == nil else { return false }
                    try saveRelease(reason:firstReason.rawValue)
                    return true
                case .stop:model.stop();return true
                }
            }catch {return false}
        }
    }
    private func requestExit() {if draining.requestExit() {scheduleExit()}}
    private func scheduleExit() {
        // Handlers have generated replies, not confirmed delivery. Preserve the
        // existing grace and quiesced proof recovery if the reply is lost.
        Task {try? await Task.sleep(for:.milliseconds(100));exit(0)}
    }
    /// No scene has been constructed at this point. The actual native Model and
    /// main run loop are retained, without starting any native panel subsystem.
    static func runHeadless() -> Never {
        NSApplication.shared.setActivationPolicy(.prohibited)
        umask(0o077)
        let gate=StartupGate()
        Task.detached {
            _ = FileHandle.standardInput.readDataToEndOfFile()
            // Before readiness no client can have admitted a business request.
            // An unavailable Core must not orphan a hidden startup process.
            guard gate.hasStarted() else {exit(70)}
            await MainActor.run {NativeBusinessHost.current?.parentEnded=true}
        }
        Task { @MainActor in
            do {
                // Exercise the actual GUI ownership/handoff path before any
                // Scene in a private, prohibited lifecycle check. No fake Model.
                let guiCheck=ProcessInfo.processInfo.arguments.contains("--business-host-gui-lifecycle-check")
                if guiCheck {
                    guard Paths.root().hasPrefix("/tmp/.texo-probe-business-"),FileManager.default.fileExists(atPath:Paths.root()+"/.business-host-probe") else {throw CocoaError(.fileReadNoPermission)}
                }
                try prepare(headless:guiCheck ? false:nil)
                guard let host=current else {exit(70)}
                let model=WorkspaceModel()
                try await model.startBusinessHost()
                try host.start(model:model)
                gate.started()
                while true {
                    try await Task.sleep(for:.milliseconds(250))
                    try host.check()
                    await host.telemetryCollection.expire()
                    guard NSApp.activationPolicy() == .prohibited,!NSApp.isActive,NSApp.windows.allSatisfy({!$0.isVisible}) else {throw CocoaError(.featureUnsupported)}
                    for token in host.clients.filter({$0.value<=Date()}).map(\.key) {
                        host.clients.removeValue(forKey:token);host.agentSettings?.retire(client:token);host.model?.retireRemoteAgentSettings(client:token);host.model?.retireWebPeek(client:token);host.model?.retireWebSyncSettings(client:token);host.model?.retireWebBrowserEnvironments(client:token);await host.telemetryCollection.retire(client:token)
                    }
                    // A control request owns its drain/reply/exit arrangement.
                    // Blocked hosts retain their leases until explicit recovery.
                    guard host.draining.phase == .ready else {continue}
                    if guiCheck && host.parentEnded {
                        if await host.prepareGUIShutdown(model:model) {host.requestExit()}
                        host.parentEnded=false
                    }
                    if host.clients.isEmpty && (host.parentEnded || (!guiCheck && host.hadClient)) {
                        if await host.drain(reason:guiCheck ? .guiShutdown:.parentEOF) {host.requestExit()}
                        // A failed drain keeps the original owner and records.
                        // Only an explicit handoff request may retry it.
                        host.parentEnded=false;host.hadClient=false
                    }
                    _ = model
                }
            }catch {
                FileHandle.standardError.write(Data("native business host blocked: \(error)\n".utf8))
                // No replacement service or automatic retry is started.
                exit(70)
            }
        }
        while true {RunLoop.current.run(until:Date().addingTimeInterval(0.05))}
    }
    private static func exchange(_ command:[String:Any]) throws -> [String:Any] {
        let path=Paths.root()+"/run/business-host.sock"
        guard Paths.check(socketPath:path)==nil else {throw CocoaError(.fileReadUnknown)}
        let fd=socket(AF_UNIX,SOCK_STREAM,0);guard fd>=0 else {throw CocoaError(.fileReadUnknown)}
        defer{close(fd)}
        var timeout=timeval(tv_sec:20,tv_usec:0),noPipe:Int32=1
        setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&noPipe,socklen_t(MemoryLayout<Int32>.size))
        var address=sockaddr_un();address.sun_family=sa_family_t(AF_UNIX);address.sun_len=UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of:&address.sun_path){$0.initializeMemory(as:UInt8.self,repeating:0);$0.copyBytes(from:Array(path.utf8))}
        let connected=withUnsafePointer(to:&address){$0.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.connect(fd,$0,socklen_t(MemoryLayout<sockaddr_un>.size))}}
        guard connected==0 else {throw CocoaError(.fileReadUnknown)}
        var uid:uid_t=0,gid:gid_t=0;guard getpeereid(fd,&uid,&gid)==0,uid==getuid() else {throw CocoaError(.fileReadNoPermission)}
        let bytes=try JSONSerialization.data(withJSONObject:command)+Data([10])
        try bytes.withUnsafeBytes {raw in
            var at=0
            while at<raw.count {let n=Darwin.write(fd,raw.baseAddress!.advanced(by:at),raw.count-at);guard n>0 else {throw CocoaError(.fileWriteUnknown)};at+=n}
        }
        var output=Data(),buffer=[UInt8](repeating:0,count:8192)
        while output.count<65536 {
            let n=Darwin.read(fd,&buffer,buffer.count);guard n>0 else {throw CocoaError(.fileReadUnknown)}
            output.append(contentsOf:buffer.prefix(n))
            if let end=output.firstIndex(of:10),let result=try JSONSerialization.jsonObject(with:output[..<end]) as? [String:Any] {return result}
        }
        throw CocoaError(.fileReadUnknown)
    }
    private static func requestGUIHandoff() throws -> Bool {
        let hello=try exchange(["action":"hello"])
        guard hello["protocol"] as? Int==1,hello["runtime"] as? String=="texo-native-business",hello["mode"] as? String=="headless",
              Build.sha != "unknown",Build.coreSHA != "unknown",
              let input=Bundle.main.object(forInfoDictionaryKey:"TexoNativeBusinessInputSHA") as? String,input.count==64,hello["inputSHA256"] as? String==input,
              hello["buildSHA"] as? String==Build.sha,hello["coreBuildSHA"] as? String==Build.coreSHA,
              let binary=hello["nativeSHA256"] as? String,binary.count==64,binary.allSatisfy({$0.isHexDigit}),
              let epoch=hello["epoch"] as? String,let resource=hello["resource"] as? String else {return false}
        let reply=try exchange(["action":"handoff","epoch":epoch,"resource":resource,"nativeSHA256":hello["nativeSHA256"]!])
        guard reply["outcome"] as? String=="released",reply["epoch"] as? String==epoch else {return false}
        let until=Date().addingTimeInterval(2)
        while Date()<until {
            // Reserve all channels atomically with respect to new unified hosts.
            do {current=try NativeBusinessHost(headless:false);return true}
            catch {Thread.sleep(forTimeInterval:0.02)}
        }
        return false
    }
}
