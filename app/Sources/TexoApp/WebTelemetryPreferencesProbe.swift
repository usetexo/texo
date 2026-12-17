import AppKit
import TexoCore
import Darwin
import Foundation

private final class TelemetryModelProbeTransport:URLProtocol,@unchecked Sendable {
    nonisolated(unsafe) static var attempts=0
    override class func canInit(with request:URLRequest)->Bool{true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest{request}
    override func startLoading(){Self.attempts+=1;client?.urlProtocol(self,didFailWithError:URLError(.notConnectedToInternet))}
    override func stopLoading(){}
}
private final class TelemetryModelProbePreferences:UserDefaults {
    private var values:[String:Any]=[:]
    init(){super.init(suiteName:"texo-private-telemetry-model-"+UUID().uuidString)!}
    override func dictionary(forKey key:String)->[String:Any]?{values[key] as? [String:Any]}
    override func object(forKey key:String)->Any?{values[key]}
    override func set(_ value:Any?,forKey key:String){values[key]=value}
}

/// Same-binary opt-in integration probe. No replacement Model, settings writer,
/// telemetry actor or fake completion. Root runs this only after the joint build.
@MainActor enum WebTelemetryPreferencesProbe {
    /// Prime the SAME Model's original layout transaction authority, as the
    /// normal Main does before admitting any settings document. A new journal
    /// on disk alone cannot establish LayoutTransactionService's in-memory pin.
    private static func layoutIdentity(root:String) async throws -> [String:String] {
        let data=try await Task.detached(priority:.utility) {
            let path=root+"/run/layout.sock"
            guard Paths.check(socketPath:path)==nil else{throw CocoaError(.fileReadUnknown)}
            let fd=socket(AF_UNIX,SOCK_STREAM,0);guard fd>=0 else{throw CocoaError(.fileReadUnknown)}
            defer{Darwin.close(fd)}
            var timeout=timeval(tv_sec:5,tv_usec:0),noPipe:Int32=1
            setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&noPipe,socklen_t(MemoryLayout<Int32>.size))
            var address=sockaddr_un();address.sun_family=sa_family_t(AF_UNIX);address.sun_len=UInt8(MemoryLayout<sockaddr_un>.size)
            withUnsafeMutableBytes(of:&address.sun_path){$0.initializeMemory(as:UInt8.self,repeating:0);$0.copyBytes(from:Array(path.utf8))}
            let connected=withUnsafePointer(to:&address){$0.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.connect(fd,$0,socklen_t(MemoryLayout<sockaddr_un>.size))}}
            guard connected==0 else{throw CocoaError(.fileReadUnknown)}
            let request=Data("{\"op\":\"layout_transaction\",\"action\":\"capabilities\"}\n".utf8)
            try request.withUnsafeBytes {raw in
                var sent=0
                while sent<raw.count {let n=Darwin.write(fd,raw.baseAddress!.advanced(by:sent),raw.count-sent);guard n>0 else{throw CocoaError(.fileWriteUnknown)};sent+=n}
            }
            var result=Data(),buffer=[UInt8](repeating:0,count:8192)
            while result.count<=1_048_576 {
                let n=Darwin.read(fd,&buffer,buffer.count);guard n>0 else{throw CocoaError(.fileReadUnknown)}
                result.append(contentsOf:buffer.prefix(n))
                if let end=result.firstIndex(of:10){return Data(result[..<end])}
            }
            throw CocoaError(.fileReadTooLarge)
        }.value
        guard let reply=try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let value=reply["value"] as? [String:Any],value["outcome"] as? String=="saved",
              let authority=value["authority"] as? [String:Any],let identity=authority["identity"] as? [String:String],
              Set(identity.keys)==["account","resource","target"] else{throw CocoaError(.fileReadUnknown)}
        return identity
    }
    static func run()->Never {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in exit(await execute() ? 0:1) }
        RunLoop.main.run();exit(2)
    }
    private static func execute()async->Bool {
        let env=ProcessInfo.processInfo.environment
        guard let home=env["TEXO_HOME"],let output=env["TEXO_TELEMETRY_MODEL_PROBE_OUTPUT"],Paths.root()==home,
              env["TEXO_TELEMETRY_DISABLED"]=="1",home.range(of:#"^/(?:private/)?tmp/\.texo-probe-telemetry-model-[^/]+$"#,options:.regularExpression) != nil,
              (try? String(contentsOfFile:home+"/.telemetry-model-probe",encoding:.utf8))=="synthetic-v1\n" else{return false}
        let root=URL(fileURLWithPath:home),url=root.appendingPathComponent("settings.json"),queue=root.appendingPathComponent("telemetry.json"),fm=FileManager.default
        var checks=[[String:Any]](),configurationCalls=0
        func check(_ name:String,_ value:Bool){checks.append(["name":name,"passed":value]);print("\(value ? "PASS":"FAIL") \(name)")}
        func operation(_ value:[String:Any])throws->[String:Any]{guard let m=value["operation"] as? [String:Any] else{throw CocoaError(.coderInvalidValue)};return m}
        do {
            try BrowserVaultOwnership.checkPaths(root:home,children:[".telemetry-model-probe"])
            var seed=Workspaces();let second=seed.add(name:"第二个私有工作区",id:"telemetry-probe-second")
            try PrivateModelProbeSeed.prepare(root:home,initial:seed)
            let initial=try SettingsTransactions.read(url)
            _=try SettingsTransactions.execute(SettingsTransactions.intent(patch:["syncServer":"","telemetryEnabled":true],base:initial.authority),url:url)
            let config=URLSessionConfiguration.ephemeral;config.protocolClasses=[TelemetryModelProbeTransport.self]
            let client=TelemetryClient(file:queue,endpoint:URL(string:"https://private-telemetry-model.invalid/events")!,version:"synthetic",os:"private",arch:"test",session:URLSession(configuration:config))
            check("original injected client seeds private queue without transport",await client.setEnabled(true))
            await client.feature(.web)
            try ProductTelemetry.shared.preparePrivateModelProbe(client:client,root:root,observed:{_ in configurationCalls+=1})
            let preferences=TelemetryModelProbePreferences(),tools=AgentTools(ctx:root.appendingPathComponent("never-run-ctx"),preferences:preferences)
            let model=WorkspaceModel(agentTools:{_ in tools})
            model.startWorkspaceCommandServer()
            let attrs=try fm.attributesOfItem(atPath:home),resource="\((attrs[.systemNumber] as! NSNumber).uint64Value):\((attrs[.systemFileNumber] as! NSNumber).uint64Value)"
            let epoch=UUID().uuidString.lowercased(),clientID=UUID().uuidString.lowercased()
            func binding(_ workspace:String,_ window:String="first")async throws->WebTelemetryPreferences.Binding {
                let identity=try await layoutIdentity(root:home)
                let source=String(decoding:try JSONSerialization.data(withJSONObject:[identity["account"]!,identity["resource"]!,identity["target"]!]),as:UTF8.self)
                return .init(nativeEpoch:epoch,resource:resource,client:clientID,window:window,document:UUID().uuidString.lowercased(),source:source,workspace:workspace)
            }
            func call(_ b:WebTelemetryPreferences.Binding,_ c:[String:Any])async throws->[String:Any]{try await model.webTelemetryPreferences(b,command:c,validating:{})}
            func off(_ b:WebTelemetryPreferences.Binding)async throws->([String:Any],[String:Any]) {
                let read=try await call(b,["action":"read"]),c:[String:Any]=["action":"execute","requestID":UUID().uuidString.lowercased(),"scope":read["scope"]!,"enabled":false]
                return (c,try await call(b,c))
            }
            let b=try await binding(model.workspaces.currentID),before=configurationCalls
            let (first,done)=try await off(b),m=try operation(done)
            check("actual Model receipt adoption invokes original configure exactly once",configurationCalls==before+1)
            check("actual Model and original Store publish off under original UUID",model.settings.telemetryEnabled==false && AppSettingsStore.load(from:url).telemetryEnabled==false && m["requestID"] as? String==first["requestID"] as? String)
            check("actual actor completion clears private queue before saved",m["outcome"] as? String=="saved" && m["collectionOutcome"] as? String=="confirmed" && !fm.fileExists(atPath:queue.path))
            try fm.createDirectory(at:queue,withIntermediateDirectories:false)
            let beforeFail=configurationCalls,(failed,partial)=try await off(b),failure=try operation(partial)
            check("actual cleanup failure retains saved settings and original request",failure["settingsOutcome"] as? String=="saved" && failure["collectionOutcome"] as? String=="failed" && configurationCalls==beforeFail+1)
            // Original offline settings changes exercise source/authority A-B-A
            // without any login or network. Authenticated account ABA stays in
            // the isolated adapter tests, not claimed by this Model probe.
            for value in [" ",""] {
                model.settings.syncServer=value
                let drained=await Task.detached{SettingsPersistence.waitForPendingIO(timeout:5)}.value
                check("ordinary private Native settings writer drains",drained)
                let until=Date().addingTimeInterval(5)
                while model.settings.storageVersion != (try SettingsTransactions.read(url).authority),Date()<until {try await Task.sleep(for:.milliseconds(10))}
            }
            let current=try await binding(second,"second"),visible=try await call(current,["action":"query","requestID":failed["requestID"]!,"originalEpoch":epoch])
            check("global failure remains queryable after source ABA workspace and window change",try operation(visible)["collectionOutcome"] as? String=="failed")
            try fm.removeItem(at:queue);check("private original queue can be reseeded",await client.setEnabled(true))
            let resume:[String:Any]=["action":"resume-clear","requestID":failed["requestID"]!,"originalEpoch":epoch,"scope":visible["scope"]!,"cleanupRevision":0],beforeResume=configurationCalls,settingsBeforeResume=try Data(contentsOf:url)
            let recovered=try await call(current,resume),recovery=try operation(recovered),settingsAfterResume=try Data(contentsOf:url)
            check("same UUID retry performs one real clear without settings mutation",recovery["requestID"] as? String==failed["requestID"] as? String && recovery["cleanupRevision"] as? Int==1 && recovery["outcome"] as? String=="saved" && configurationCalls==beforeResume+1 && settingsAfterResume==settingsBeforeResume && !fm.fileExists(atPath:queue.path))
            _=try await call(current,resume)
            check("duplicate retry revision cannot clear or configure twice",configurationCalls==beforeResume+1)
            try fm.createDirectory(at:queue,withIntermediateDirectories:false)
            let (old,_)=try await off(current);try fm.removeItem(at:queue)
            let read=try await call(current,["action":"read"]),newID=UUID().uuidString.lowercased(),replace:[String:Any]=["action":"replace-clear","requestID":newID,"scope":read["scope"]!,"replaces":[["requestID":old["requestID"]!,"originalEpoch":epoch]]],beforeReplace=configurationCalls
            let replacement=try await call(current,replace),original=try await call(current,["action":"query","requestID":old["requestID"]!,"originalEpoch":epoch])
            check("new explicit global off has its own transaction and actor receipt",try operation(replacement)["outcome"] as? String=="saved" && configurationCalls==beforeReplace+1)
            check("old failed phase remains evidence under exact replacement UUID",try operation(original)["outcome"] as? String=="superseded" && operation(original)["supersededBy"] as? String==newID && operation(original)["collectionOutcome"] as? String=="failed")
            check("original GUI eligibility is unchanged and all transport stays intercepted",!ProductTelemetry.eligible && TelemetryModelProbeTransport.attempts==0)
            check("probe creates no visible key main or active window",!NSApp.isActive && NSApp.windows.allSatisfy{!$0.isVisible && !$0.isKeyWindow && !$0.isMainWindow})
            check("actual Model private writes finish before stop",await model.flushBusinessWrites())
            model.stop()
        }catch{check("unexpected error: \(error)",false)}
        let passed=checks.allSatisfy{$0["passed"] as? Bool==true},receipt:[String:Any]=["ok":passed,"checks":checks,"configurationCalls":configurationCalls,"transportAttempts":TelemetryModelProbeTransport.attempts,"root":home,"scope":"Actual same-binary WorkspaceModel receipt adoption, original SettingsTransactions, ProductTelemetry.shared and injected original TelemetryClient/URLProtocol. No start(), Core, auth, real prefs, HTTP, crash reports, visible UI or physical input. Authenticated account ABA and real process-death recovery remain separate."]
        if let data=try? JSONSerialization.data(withJSONObject:receipt,options:[.prettyPrinted,.sortedKeys]){try? data.write(to:URL(fileURLWithPath:output).appendingPathComponent("receipt.json"))}
        return passed
    }
}
