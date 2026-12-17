import AppKit
import TexoCore
import Foundation

/// Executes the production WorkspaceModel observer and real floating browser /
/// mini-player projections. No web panes, accounts, windows or model requests.
@MainActor enum SettingsReceiptProbe {
    static func run() -> Bool {
        let env=ProcessInfo.processInfo.environment
        guard let output=env["TEXO_SETTINGS_RECEIPT_PROBE_OUTPUT"],let home=env["TEXO_HOME"],
              home==output+"/.texo-probe-home",Paths.root()==home,
              FileManager.default.fileExists(atPath:home+"/receipt-probe.marker"),
              let seed=WorkspacesStore.load(from:URL(fileURLWithPath:home+"/workspaces.json")),
              seed.current.members.isEmpty else {print("FAIL private settings probe identity");return false}
        do {try PrivateModelProbeSeed.prepare(root:home)}catch {print("FAIL private settings Model seeds");return false}
        NSApplication.shared.setActivationPolicy(.prohibited)
        let url=URL(fileURLWithPath:home+"/settings.json")
        var checks=[[String:Any]]()
        func check(_ name:String,_ passed:Bool){checks.append(["name":name,"passed":passed]);print("\(passed ? "PASS":"FAIL") \(name)")}
        func wait(_ condition:()->Bool)->Bool {let end=Date().addingTimeInterval(5);while !condition() && Date()<end {RunLoop.main.run(until:Date().addingTimeInterval(0.01))};return condition()}
        do {
            let model=WorkspaceModel(),initial=try SettingsTransactions.read(url)
            check("initial service profiles are empty",model.floatingBrowser.profiles.isEmpty)
            var external=initial.settings
            external.webProfiles=[WebProfile(id:UUID(uuidString:"137b7cf1-f274-4f5b-a100-7b685bcff3bc")!,name:"合成外部身份")]
            external.webAutoPictureInPicture=false
            if let writer=env["TEXO_SETTINGS_RECEIPT_WRITER"] {
                let process=Process(),pipe=Pipe();process.executableURL=URL(fileURLWithPath:writer);process.arguments=[home];process.standardOutput=pipe;try process.run();process.waitUntilExit()
                let data=pipe.fileHandleForReading.readDataToEndOfFile();try data.write(to:URL(fileURLWithPath:output+"/external-writer.json"))
                let result=try JSONSerialization.jsonObject(with:data) as! [String:Any]
                check("distinct native writer process",process.terminationStatus==0 && (result["pid"] as? Int) != Int(ProcessInfo.processInfo.processIdentifier))
            } else {
                _ = try SettingsTransactions.execute(SettingsTransactions.intent(patch:SettingsTransactions.changes(from:initial.settings,to:external),base:initial.authority),url:url)
            }
            // No MainActor suspension before the local edit: this is the stale UI
            // generation, not a watcher refresh that already adopted external data.
            model.settings.homePage="https://example.invalid/retained-local"
            check("stale local edit records conflict",wait{model.settingsSaveError != nil})
            check("local draft retained before reapply",model.settings.homePage=="https://example.invalid/retained-local" && model.settings.webProfiles.isEmpty)
            model.reapplySettingsDraft()
            check("explicit reapply completes",wait{model.settingsSaveError==nil && model.settings.webProfiles==external.webProfiles})
            check("receipt publishes concurrent fields",model.settings.webProfiles==external.webProfiles && !model.settings.webAutoPictureInPicture)
            check("actual FloatingBrowser receives concurrent profiles",model.floatingBrowser.profiles==external.webProfiles)
            let saved=try SettingsTransactions.read(url)
            check("one external write, one conflict receipt, one reapply",saved.authority.generation==initial.authority.generation+3)
            RunLoop.main.run(until:Date().addingTimeInterval(0.2))
            check("receipt application does not enqueue another writer",try SettingsTransactions.read(url).authority==saved.authority)
            model.settings.homePage="https://example.invalid/after-receipt"
            check("ordinary edit still persists after receipt",wait{(try? SettingsTransactions.read(url).settings.homePage)=="https://example.invalid/after-receipt"})
            RunLoop.main.run(until:Date().addingTimeInterval(0.1))
            check("ordinary edit creates exactly one further generation",try SettingsTransactions.read(url).authority.generation==saved.authority.generation+1)
            let unchanged=model.settings;model.settings=unchanged
            RunLoop.main.run(until:Date().addingTimeInterval(0.1))
            check("equal assignment has no further write",try SettingsTransactions.read(url).authority.generation==saved.authority.generation+1)
            check("no visible/key/main/active windows",NSApp.windows.allSatisfy{!$0.isVisible && !$0.isKeyWindow && !$0.isMainWindow} && !NSApp.isActive)
        } catch {check("unexpected error: \(error)",false)}
        let passed=checks.allSatisfy{($0["passed"] as? Bool)==true}
        let receipt:[String:Any]=["checks":checks,"passed":passed,"home":home,"activationPolicy":NSApp.activationPolicy().rawValue,"visibleWindows":NSApp.windows.filter(\.isVisible).count,"active":NSApp.isActive,"scope":"actual WorkspaceModel and FloatingBrowser/MiniPlayer; PIP panes not created"]
        if let data=try? JSONSerialization.data(withJSONObject:receipt,options:[.prettyPrinted,.sortedKeys]){try? data.write(to:URL(fileURLWithPath:output+"/receipt.json"))}
        return passed
    }
}
