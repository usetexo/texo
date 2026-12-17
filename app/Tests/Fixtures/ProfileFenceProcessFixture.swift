import Foundation
@testable import TexoCore

/// Private Core process fixture only. It never invokes an engine clear or a
/// Model/Vault mutation. saved-pending models the ledger phase while the actual
/// external engine callback is still unacknowledged.
@main @MainActor struct ProfileFenceProcessFixture {
    static func main() throws {
        let args=CommandLine.arguments
        func stage(_ value:String){FileHandle.standardError.write(Data(("private-profile-fixture:"+value+"\n").utf8))}
        stage("start")
        guard args.count==4,["saved-pending","inspect"].contains(args[1]),
              args[2].hasPrefix(FileManager.default.temporaryDirectory.path),
              URL(fileURLWithPath:args[2]).lastPathComponent.hasPrefix("profile-jar-") else {throw CocoaError(.fileReadNoPermission)}
        let admission=try BrowserProfileJarAdmission(root:args[2]),journal=admission.journal
        let owner:WorkspaceCommandLease?
        if args[1]=="saved-pending" {owner=try WorkspaceCommandLease(root:args[2],name:"business-host")}
        else {owner=try? WorkspaceCommandLease(root:args[2],name:"business-host")}
        if let owner {try admission.bindOwnerValidation {try owner.check()}}
        stage("journal")
        let prepared=try JSONSerialization.jsonObject(with:Data(contentsOf:URL(fileURLWithPath:args[3]))) as! [String:Any]
        let (intent,json,signature)=try journal.intent(prepared)
        stage("original-intent")
        if args[1]=="saved-pending" {
            try journal.beginProfileCleanup(intent,json:json,signature:signature,owner:.init(ownerEpoch:UUID().uuidString,ownerResource:"private-process-owner",mode:"headless"))
            try journal.finish(intent.requestID,outcome:"saved")
            stage("saved-pending")
            FileHandle.standardOutput.write(Data("saved-pending\n".utf8))
            _=FileHandle.standardInput.readDataToEndOfFile()
        } else {
            var reply=try journal.cleanupQuery(intent,json:json,signature:signature)
            reply["allowsJar"]=admission.allowsJar(intent.cleanupProfile)
            reply["ownerBound"]=owner != nil
            let bytes=try JSONSerialization.data(withJSONObject:reply,options:[.sortedKeys])
            stage("reply-bytes-\(bytes.count)")
            FileHandle.standardOutput.write(bytes)
            stage("inspected")
        }
    }
}
