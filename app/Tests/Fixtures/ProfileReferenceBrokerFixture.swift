import Foundation
import TexoCore

/// Actual typed Swift -> private fixed Core, without Native Model/App/Vault.
@main @MainActor struct ProfileReferenceBrokerFixture {
    static func require(_ value:Bool,_ message:String) throws {if !value {throw NSError(domain:"PrivateReferenceCore",code:1,userInfo:[NSLocalizedDescriptionKey:message])}}
    static func main() async {
        do {
            let args=CommandLine.arguments
            if args.count==5,args[1].hasPrefix("--plan-native-") {
                try await ProfileReferencePlanProcessFixture.run(args[1]=="--plan-native-a" ? "a":"b",home:args[2],kind:args[3],socket:args[4])
            } else {try await run()}
            exit(0)
        } catch {FileHandle.standardError.write(Data("Reference Core fixture failed: \(error)\n".utf8));exit(1)}
    }
    static func run() async throws {
        let args=CommandLine.arguments
        try require(args.count==3,"private root and binary required")
        let home=URL(fileURLWithPath:args[1]),binary=args[2]
        let task=ProcessInfo.processInfo.environment["TEXO_PROFILE_REFERENCE_TASK_ROOT"] ?? ""
        try require(task.contains("/.work/") && home.path.hasPrefix(task+"/diagnostics/") && home.path.hasSuffix("/private/home") && binary.hasPrefix(task+"/.build-cache/"),"self-owned paths required")
        let core=home.appendingPathComponent("core")
        try FileManager.default.createDirectory(at:core,withIntermediateDirectories:true)
        // Core's Unix socket path is bounded. This random short alias points
        // only into the physical task root; all mutable data remains there.
        let alias=URL(fileURLWithPath:"/private/tmp/prf-"+UUID().uuidString.prefix(12))
        try FileManager.default.createSymbolicLink(at:alias,withDestinationURL:core)
        defer {try? FileManager.default.removeItem(at:alias)}
        let socket=alias.appendingPathComponent("run/broker.sock").path
        let log=home.appendingPathComponent("core.log")
        FileManager.default.createFile(atPath:log.path,contents:Data())
        let handle=try FileHandle(forWritingTo:log)
        defer {try? handle.close()}
        var process:Process?,client:BrokerClient?,pids:[Int32]=[]
        defer {
            client?.close()
            if let process,process.isRunning {process.terminate();process.waitUntilExit()}
        }
        func start() async throws -> BrokerClient {
            if let previous=process {
                try require(!previous.isRunning,"old owning Core still live")
                if FileManager.default.fileExists(atPath:socket) {try FileManager.default.removeItem(atPath:socket)}
            }
            let p=Process();p.executableURL=URL(fileURLWithPath:binary)
            var env=ProcessInfo.processInfo.environment
            env["TEXO_HOME"]=alias.path;env["HOME"]=home.path;env["CFFIXED_USER_HOME"]=home.path
            p.environment=env;p.standardOutput=handle;p.standardError=handle
            try p.run();process=p;pids.append(p.processIdentifier)
            try JSONSerialization.data(withJSONObject:["pids":pids,"physicalRoot":core.path,"socketAlias":alias.path],options:[.prettyPrinted]).write(to:home.appendingPathComponent("owned-core-processes.json"))
            let end=Date().addingTimeInterval(15)
            while !FileManager.default.fileExists(atPath:socket) {
                try require(p.isRunning && Date()<end,"own Core did not bind its socket")
                try await Task.sleep(for:.milliseconds(10))
            }
            let c=try await BrokerClient.connect(toRemote:socket)
            let hello=try await c.request(.hello)
            guard case let .hello(_,pid,_,features)=hello else {throw CocoaError(.fileReadUnknown)}
            try require(pid==UInt32(p.processIdentifier) && features.contains("web_sessions") && features.contains("web_session_command"),"wrong owning Core or unsupported metadata protocol")
            client=c;return c
        }
        func snapshot(_ c:BrokerClient) async throws -> BrowserProfileReferenceSnapshot {
            guard case let .webProfileReferences(value)=try await c.request(.webProfileReferenceSnapshot) else {throw CocoaError(.fileReadUnknown)}
            return value
        }
        func receipt(_ response:BrokerResponse) throws -> BrowserProfileReferenceReceipt {
            guard case let .webProfileReferenceReceipt(value)=response else {throw CocoaError(.fileReadUnknown)}
            return value
        }
        let c=try await start(),profile=UUID().uuidString,other=UUID().uuidString
        guard case let .session(created)=try await c.request(.createWebSession(url:"http://127.0.0.1/",title:"private-reference",parent:nil,profile:profile)) else {throw CocoaError(.fileWriteUnknown)}
        let first=try await snapshot(c),intent=try first.clearIntent(sessionID:created.id,originalProfile:profile,requestID:UUID().uuidString)
        try require(intent.created==created.createdAt,"original creation not preserved")
        let saved=try receipt(await c.request(.clearWebProfileReference(intent)))
        try require(saved.intent==intent && saved.outcome == .saved,"actual original transition not saved")
        let after=try await snapshot(c)
        try require(after.resource==first.resource && after.sessions.first(where:{$0.id==created.id})?.webProfile == nil,"actual Core reference not cleared")
        let replay=try receipt(await c.request(.clearWebProfileReference(intent)))
        let replaySnapshot=try await snapshot(c)
        try require(replay==saved && replaySnapshot==after,"same UUID replay changed the actual source again")
        var conflictingJSON=try JSONSerialization.jsonObject(with:JSONEncoder().encode(intent)) as! [String:Any]
        conflictingJSON["resource"]="different-original-resource"
        let conflicting=try JSONDecoder().decode(BrowserProfileReferenceIntent.self,from:JSONSerialization.data(withJSONObject:conflictingJSON))
        var conflictRejected=false
        do {_=try await c.request(.queryWebProfileReference(conflicting))}
        catch BrokerClient.ClientError.failed(_) {conflictRejected=true}
        try require(conflictRejected,"same UUID with a different original resource was accepted")
        let afterConflict=try receipt(await c.request(.queryWebProfileReference(intent)))
        try require(afterConflict==saved,"conflicting query changed original receipt")
        _=try await c.request(.setSessionWebProfile(session:created.id,profile:profile))
        let beforeABA=try await snapshot(c),stale=try beforeABA.clearIntent(sessionID:created.id,originalProfile:profile,requestID:UUID().uuidString)
        _=try await c.request(.setSessionWebProfile(session:created.id,profile:other));_=try await c.request(.setSessionWebProfile(session:created.id,profile:profile))
        let rejected=try receipt(await c.request(.clearWebProfileReference(stale)))
        try require(rejected.intent==stale && rejected.outcome == .rejected,"unobserved actual profile ABA was overwritten")
        let current=try await snapshot(c),absent=try current.clearIntent(sessionID:created.id,originalProfile:profile,requestID:UUID().uuidString)
        let sealed=try receipt(await c.request(.queryWebProfileReference(absent)))
        let cannotReplay=try receipt(await c.request(.clearWebProfileReference(absent)))
        try require(sealed.outcome == .rejected && sealed==cannotReplay,"query did not seal original absent request")
        let archiveIntent=try (await snapshot(c)).clearIntent(sessionID:created.id,originalProfile:profile,requestID:UUID().uuidString)
        _=try await c.request(.setSessionArchived(session:created.id,archived:true))
        let archived=try receipt(await c.request(.clearWebProfileReference(archiveIntent)))
        try require(archived.outcome == .rejected,"actual archived reference was mutated")
        // The old pre-archive intent must remain rejected: archive increments
        // its binding/revision. A supporting owner requires a fresh exact CAS.
        let archivedSnapshot=try await snapshot(c)
        var currentArchivedSaved:BrowserProfileReferenceReceipt?
        if archivedSnapshot.canClearArchivedProfileReferences {
            let currentArchived=try archivedSnapshot.clearIntent(sessionID:created.id,originalProfile:profile,requestID:UUID().uuidString)
            let cleared=try receipt(await c.request(.clearWebProfileReference(currentArchived)))
            try require(cleared.outcome == .saved && cleared.intent==currentArchived,"current archived nil transition failed")
            let after=try await snapshot(c)
            try require(after.sessions.first(where:{$0.id==created.id})?.archived==true && after.sessions.first(where:{$0.id==created.id})?.webProfile==nil,"archived clear restored or retained the old profile")
            currentArchivedSaved=cleared
        }
        let planProof=try await ProfileReferencePlanProcessFixture.cases(home:home,socket:socket,client:c)
        try JSONSerialization.data(withJSONObject:planProof,options:[.prettyPrinted,.sortedKeys]).write(to:home.appendingPathComponent("native-plan-proof.json"))
        _=try await c.request(.shutdown);c.close();process!.waitUntilExit()
        try require(process!.terminationStatus==0,"own first Core did not exit cleanly")
        let restarted=try await start()
        let restored=try receipt(await restarted.request(.queryWebProfileReference(intent)))
        let restoredABA=try receipt(await restarted.request(.queryWebProfileReference(stale)))
        try require(restored==saved && restoredABA==rejected,"original receipts changed after actual owner-process replacement")
        if let currentArchivedSaved {
            let recovered=try receipt(await restarted.request(.queryWebProfileReference(currentArchivedSaved.intent)))
            try require(recovered==currentArchivedSaved,"archived original receipt changed after owner replacement")
        }
        _=try await restarted.request(.shutdown);restarted.close();process!.waitUntilExit()
        try require(process!.terminationStatus==0,"own second Core did not exit cleanly")
        let proof:[String:Any]=["ok":true,"fixturePID":getpid(),"ownedCorePIDs":pids,"allExited":true,"savedOriginalRequest":true,"sameUUIDDidNotMutateAgain":true,"sameUUIDResourceConflictRejected":conflictRejected,"ABARejected":true,"absentQuerySealed":true,"archivedRejected":true,"archivedCurrentProfileCleared":currentArchivedSaved != nil,"originalReceiptsSurvivedProcessRestart":true,"NativeBook4ProcessRecovery":planProof,"physicalMutableRoot":core.path,"shortSocketAlias":alias.path,"ModelExecuted":false,"NativeJarCleared":false,"canMainDeleteProfile":false]
        try JSONSerialization.data(withJSONObject:proof,options:[.prettyPrinted,.sortedKeys]).write(to:home.appendingPathComponent("proof.json"))
    }
}
