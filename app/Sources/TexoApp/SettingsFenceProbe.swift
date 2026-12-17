import AppKit
import TexoCore
import Foundation

/// Opt-in actual Model recovery, with real private-directory permission failure.
/// No visible/key windows, browser panes, identities or external services.
@MainActor enum SettingsFenceProbe {
    static func run() -> Bool {
        let env=ProcessInfo.processInfo.environment
        guard let output=env["TEXO_SETTINGS_RECEIPT_PROBE_OUTPUT"],let home=env["TEXO_HOME"],home==output+"/.texo-probe-home",Paths.root()==home,
              FileManager.default.fileExists(atPath:home+"/receipt-probe.marker"),let seed=WorkspacesStore.load(from:URL(fileURLWithPath:home+"/workspaces.json")),seed.current.members.isEmpty else{return false}
        NSApplication.shared.setActivationPolicy(.prohibited)
        let url=URL(fileURLWithPath:home+"/settings.json"),fm=FileManager.default
        var checks=[[String:Any]]()
        func check(_ name:String,_ passed:Bool){checks.append(["name":name,"passed":passed]);print("\(passed ? "PASS":"FAIL") \(name)")}
        func wait(_ condition:()->Bool)->Bool{let end=Date().addingTimeInterval(5);while !condition() && Date()<end{RunLoop.main.run(until:Date().addingTimeInterval(0.01))};return condition()}
        defer{try? fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:home)}
        do {
            let model=WorkspaceModel(),initial=try SettingsTransactions.read(url),before=try Data(contentsOf:url)
            try fm.setAttributes([.posixPermissions:0o500],ofItemAtPath:home)
            model.settings.homePage="https://example.invalid/fence-draft"
            check("actual disk failure remains unknown and retains draft",wait{model.settingsSaveCanFence && model.settingsSaveError != nil} && model.settings.homePage=="https://example.invalid/fence-draft")
            check("failed write preserves settings bytes",try Data(contentsOf:url)==before)
            model.fenceSettingsRequest();check("failed fence remains blocked",SettingsPersistence.waitForPendingIO(timeout:5))
            RunLoop.main.run(until:Date().addingTimeInterval(0.1))
            check("failed fence preserves original bytes and recovery action",try Data(contentsOf:url)==before && model.settingsSaveCanFence)
            try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:home)
            model.fenceSettingsRequest()
            check("explicit fence reaches real terminal owner receipt",wait{!model.settingsSaveCanFence && model.settingsSaveError?.contains("已封存")==true})
            let sealed=try SettingsTransactions.read(url)
            check("fence changes no preference fields",sealed.settings.homePage==initial.settings.homePage && sealed.authority.generation==initial.authority.generation+1)
            let root=try JSONSerialization.jsonObject(with:Data(contentsOf:url)) as! [String:Any],meta=root["_ctxSettingsTransactions"] as! [String:Any],receipts=meta["receipts"] as! [String:Any]
            let entry=receipts.first!,receipt=entry.value as! [String:Any]
            check("original ID history is retained",receipts.count==1 && receipt["outcome"] as? String=="fenced")
            let old=try SettingsTransactions.intent(patch:["homePage":"https://example.invalid/fence-draft"],base:initial.authority,id:entry.key)
            check("receipt binds original resource base and command hash",receipt["resource"] as? String==old.resource && receipt["commandHash"] as? String==old.commandHash && (receipt["base"] as? NSNumber)?.uint64Value==old.generation)
            model.reapplySettingsDraft()
            let reapplied=wait{model.settingsSaveError==nil},saved=try SettingsTransactions.read(url)
            check("explicit reapply saves retained draft once",reapplied && saved.settings.homePage=="https://example.invalid/fence-draft")
            check("only fence and explicit replacement advanced generation",saved.authority.generation==initial.authority.generation+2)
            var rejected=false;do{_ = try SettingsTransactions.execute(old,url:url)}catch{rejected=true}
            let lateOutcome=try SettingsTransactions.receipt(old,url:url),afterLate=try SettingsTransactions.read(url)
            check("late original remains fenced after replacement",rejected && lateOutcome=="fenced" && afterLate.authority==saved.authority)
            check("no visible key main or active windows",NSApp.windows.allSatisfy{!$0.isVisible && !$0.isKeyWindow && !$0.isMainWindow} && !NSApp.isActive)
        } catch{check("unexpected error: \(error)",false)}
        let passed=checks.allSatisfy{($0["passed"] as? Bool)==true}
        let receipt:[String:Any]=["checks":checks,"passed":passed,"home":home,"activationPolicy":NSApp.activationPolicy().rawValue,"visibleWindows":NSApp.windows.filter(\.isVisible).count,"active":NSApp.isActive,"scope":"actual WorkspaceModel and SettingsPersistence; no visible UI/physical input"]
        if let data=try? JSONSerialization.data(withJSONObject:receipt,options:[.prettyPrinted,.sortedKeys]){try? data.write(to:URL(fileURLWithPath:output+"/receipt.json"))}
        return passed
    }
}
