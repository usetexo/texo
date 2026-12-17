import CryptoKit
import Foundation
@testable import TexoCore

/// Fresh Native journal A exits after a genuine Core save but before receiving
/// that receipt. B must query only the persisted submitted ID, never the next
/// child or any Native cleanup. These processes instantiate no App/Model/Vault.
@MainActor enum ProfileReferencePlanProcessFixture {
    struct Frame:Codable {let intentJSON:String;let signature:String;let scope:BrowserProfileReferenceScope}
    static func require(_ value:Bool,_ message:String) throws {if !value {throw NSError(domain:"PrivateReferencePlan",code:1,userInfo:[NSLocalizedDescriptionKey:message])}}
    static func run(_ mode:String,home:String,kind:String,socket:String) async throws {
        let task=ProcessInfo.processInfo.environment["TEXO_PROFILE_REFERENCE_TASK_ROOT"] ?? ""
        try require(task.contains("/.work/") && home.hasPrefix(task+"/diagnostics/") && home.hasSuffix("/private/home") && ["partial","full"].contains(kind),"owned child scope required")
        let root=home+"/core"
        let leases=try ["business-host","layout","browser-account"].map{try WorkspaceCommandLease(root:root,name:$0)}
        let admission=try BrowserProfileJarAdmission(root:root)
        try admission.bindOwnerValidation{for lease in leases {try lease.check()}}
        let journal=admission.journal
        let c=try await BrokerClient.connect(toRemote:socket)
        defer{c.close()}
        func snapshot() async throws -> BrowserProfileReferenceSnapshot {
            guard case let .webProfileReferences(value)=try await c.request(.webProfileReferenceSnapshot) else {throw CocoaError(.fileReadUnknown)}
            return value
        }
        let file=URL(fileURLWithPath:home+"/plan-frame-"+kind+".json")
        let frame:Frame
        if mode=="a" {
            let input=try JSONSerialization.jsonObject(with:Data(contentsOf:URL(fileURLWithPath:home+"/plan-input-"+kind+".json"))) as! [String:Any]
            let profile=input["profile"] as! String
            let i=BrowserOperationIntent(requestID:UUID().uuidString,authority:.init(account:"private-plan-"+kind,resource:journal.resource),base:.init(epoch:UUID().uuidString,generation:"private|0:0:0"),operation:"profile_delete",targetDigest:Data(repeating:1,count:32).base64EncodedString(),fingerprint:Data(repeating:2,count:32).base64EncodedString(),origin:"actual-private-plan",cleanupProfile:profile)
            let json=String(decoding:try JSONEncoder().encode(i),as:UTF8.self),key=SymmetricKey(data:try Data(contentsOf:URL(fileURLWithPath:root+"/browser-commands/key")))
            let signature=Data(HMAC<SHA256>.authenticationCode(for:Data(("intent\n"+json).utf8),using:key)).base64EncodedString()
            let owner=BrowserProfileCleanupBinding(ownerEpoch:UUID().uuidString,ownerResource:leases[0].resource,mode:"headless")
            let scope=try journal.prepareReferenceScope(i,owner:owner)
            let plan=try BrowserProfileReferencePlan(scope:scope,sources:[.init(route:"owned-local",snapshot:try await snapshot())])
            try require(plan.targets.count==(kind=="partial" ? 2:1),"wrong original target set")
            try journal.beginProfileCleanup(i,json:json,signature:signature,owner:owner,references:plan)
            frame=Frame(intentJSON:json,signature:signature,scope:scope)
            try JSONEncoder().encode(frame).write(to:file,options:.atomic)
        } else {frame=try JSONDecoder().decode(Frame.self,from:Data(contentsOf:file))}
        var commands:[String]=[],queries:[String]=[]
        let executor=try BrowserProfileReferenceExecution(journal:journal,scope:frame.scope,validate:{scope,operation in
            try admission.check();for lease in leases {try lease.check()}
            try require(scope.root==root && scope.rootResource==journal.resource && scope.authority.account=="private-plan-"+kind,"original Native scope changed")
            if mode=="b",case .submit=operation {throw CocoaError(.fileLocking)}
        },transact:{target,operation in
            let before=try await snapshot()
            try admission.check();for lease in leases {try lease.check()}
            try require(target.route=="owned-local" && before.resource==target.intent.resource,"original Core resource changed before IO")
            let response:BrokerResponse
            switch operation {
            case .submit:commands.append(target.intent.requestID);response=try await c.request(.clearWebProfileReference(target.intent))
            case .query:queries.append(target.intent.requestID);response=try await c.request(.queryWebProfileReference(target.intent))
            }
            guard case let .webProfileReferenceReceipt(receipt)=response else {throw CocoaError(.fileReadUnknown)}
            try admission.check();for lease in leases {try lease.check()}
            let after=try await snapshot()
            try admission.check();for lease in leases {try lease.check()}
            try require(after.resource==target.intent.resource && receipt.intent==target.intent,"original Core scope changed after IO")
            if mode=="a",case .submit=operation {
                try require(receipt.outcome == .saved,"actual original Core mutation was not saved")
                let stored=try journal.referenceProgress(frame.scope)
                try require(stored.submitted[target.intent.requestID]==true && stored.receipts[target.intent.requestID]==nil && !stored.nativeCleanupStarted,"journal did not precede actual Core IO")
                let proof:[String:Any]=["pid":getpid(),"kind":kind,"submittedOriginalIDs":commands,"originalCoreSaved":true,"NativeReceiptPersisted":false,"NativeCleanupStarted":false]
                try JSONSerialization.data(withJSONObject:proof,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:home+"/plan-a-"+kind+".json"))
                exit(0) // Deliberate loss of the Native receive path, not a backend drain proof.
            }
            return receipt
        })
        let progress=try await executor.runOriginal()
        try require(mode=="b" && commands.isEmpty,"restored Native owner submitted another body")
        let submitted=progress.plan.targets.filter{progress.submitted[$0.intent.requestID]==true}.map(\.intent.requestID)
        try require(queries==submitted && submitted.count==1,"recovery queried an unsent or replacement ID")
        try require(progress.allSaved == (kind=="full"),"partial recovery became a complete ref migration")
        var nativeDenied=false,finishDenied=false
        do {try journal.beginNativeReferenceCleanup(frame.scope,owner:frame.scope.owner)}catch{nativeDenied=true}
        let nativeIntent=try JSONDecoder().decode(BrowserOperationIntent.self,from:Data(frame.intentJSON.utf8))
        do {try journal.finish(nativeIntent.requestID,outcome:"saved")}catch{finishDenied=true}
        try require(nativeDenied && finishDenied && !journal.allowsProfileJar(frame.scope.profile),"A exit or Core receipts reopened Native cleanup/jar")
        let proof:[String:Any]=["pid":getpid(),"kind":kind,"commands":commands,"queriedOriginalSubmittedIDs":queries,"unsubmittedCount":progress.plan.targets.count-submitted.count,"allRefsSaved":progress.allSaved,"NativeCleanupRestartDenied":nativeDenied,"NativeSavedDenied":finishDenied,"NativeJarHeld":true,"NativeModelExecuted":false,"NativeStoreCleared":false]
        try JSONSerialization.data(withJSONObject:proof,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:home+"/plan-b-"+kind+".json"))
    }
    static func cases(home:URL,socket:String,client:BrokerClient) async throws -> [[String:Any]] {
        var proofs:[[String:Any]]=[]
        for kind in ["partial","full"] {
            let profile=UUID().uuidString,count=kind=="partial" ? 2:1
            for n in 0..<count {_=try await client.request(.createWebSession(url:"http://127.0.0.1/",title:"private-plan-\(kind)-\(n)",parent:nil,profile:profile))}
            try JSONSerialization.data(withJSONObject:["profile":profile]).write(to:home.appendingPathComponent("plan-input-"+kind+".json"))
            var pids:[Int32]=[]
            for mode in ["a","b"] {
                let log=home.appendingPathComponent("plan-\(mode)-\(kind).log");FileManager.default.createFile(atPath:log.path,contents:Data())
                let output=try FileHandle(forWritingTo:log);defer{try? output.close()}
                let child=Process();child.executableURL=URL(fileURLWithPath:CommandLine.arguments[0]);child.arguments=["--plan-native-"+mode,home.path,kind,socket];child.environment=ProcessInfo.processInfo.environment;child.standardOutput=output;child.standardError=output
                try child.run();pids.append(child.processIdentifier);child.waitUntilExit()
                try require(child.terminationStatus==0,"owned Native plan child failed; see its retained log")
            }
            let a=try JSONSerialization.jsonObject(with:Data(contentsOf:home.appendingPathComponent("plan-a-"+kind+".json"))) as! [String:Any]
            let b=try JSONSerialization.jsonObject(with:Data(contentsOf:home.appendingPathComponent("plan-b-"+kind+".json"))) as! [String:Any]
            proofs.append(["kind":kind,"nativePIDs":pids,"allExited":true,"a":a,"b":b])
        }
        return proofs
    }
}
