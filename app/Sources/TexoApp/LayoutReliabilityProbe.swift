import AppKit
import TexoCore
import Foundation

/// Opt-in fixture over the production owning WorkspaceModel, socket and stores.
/// Control files describe native edits, never replace persistent business JSON.
enum LayoutReliabilityProbe {
    @MainActor static func run() -> Bool {
        let env=ProcessInfo.processInfo.environment
        guard let root=env["TEXO_HOME"],root.hasPrefix("/tmp/texo-layout-reliability-"),
              (try? String(contentsOfFile:root+"/.isolated",encoding:.utf8)) == "isolated\n" else {return false}
        do {
            if env["TEXO_LAYOUT_EXPECT_OWNER_BUSY"] == "1" {try PrivateModelProbeSeed.validateExisting(root:root)}
            else {try PrivateModelProbeSeed.prepare(root:root,initial:Workspaces(list:[Workspace(id:"a",name:"Fixture A"),Workspace(id:"b",name:"Fixture B")],currentID:"a"))}
        }catch {print("Layout integration refused: private Model seeds unavailable");return false}
        final class State {var done=false;var passed=false}
        let state=State()
        Task { @MainActor in
            let model=WorkspaceModel()
            let originalServer=model.settings.syncServer
            defer {model.stop();state.done=true}
            if env["TEXO_LAYOUT_EXPECT_OWNER_BUSY"] == "1" {
                model.startWorkspaceCommandServer()
                if env["TEXO_LAYOUT_BUSY_RETRY"] == "1",!model.layoutReliabilityOwnsReplica {
                    guard await model.rejectLayoutReliabilityUnownedPreference() else {return}
                    try? Data().write(to:URL(fileURLWithPath:root+"/standby-ready"))
                    let limit=Date().addingTimeInterval(15)
                    while !FileManager.default.fileExists(atPath:root+"/standby-retry"),Date()<limit {try? await Task.sleep(for:.milliseconds(20))}
                    guard FileManager.default.fileExists(atPath:root+"/standby-retry") else {return}
                    model.startWorkspaceCommandServer()
                }
                state.passed = !model.layoutReliabilityOwnsReplica && NSApp.windows.allSatisfy({!$0.isVisible})
                return
            }
            guard model.layoutReliabilityOwnsReplica else {return}
            if !FileManager.default.fileExists(atPath:root+"/fixture-initialized") {
                model.workspaces=Workspaces(list:[Workspace(id:"a",name:"Fixture A"),Workspace(id:"b",name:"Fixture B")],currentID:"a")
                guard await model.flushWorkspaceWrites() else {return}
                try? Data().write(to:URL(fileURLWithPath:root+"/fixture-initialized"))
            }
            if env["TEXO_LAYOUT_RECEIPT_FAULT"] == "1" {model.configureLayoutReliabilityReceiptFault(root:root)}
            await model.connectArchiveProbe()
            guard NSApp.activationPolicy() == .prohibited,NSApp.windows.allSatisfy({!$0.isVisible}) else {return}
            try? Data("ready\n".utf8).write(to:URL(fileURLWithPath:root+"/layout-host-ready"))
            let control=URL(fileURLWithPath:root+"/probe-command"),reply=URL(fileURLWithPath:root+"/probe-reply")
            let deadline=Date().addingTimeInterval(480)
            while !FileManager.default.fileExists(atPath:root+"/layout-host-stop"),Date()<deadline {
                if NSApp.windows.contains(where:{$0.isVisible}) {return}
                if let data=try? Data(contentsOf:control) {
                    try? FileManager.default.removeItem(at:control)
                    do {
                        let input=try JSONSerialization.jsonObject(with:data) as! [String:Any]
                        if input["stopListener"] as? Bool == true {model.stopLayoutReliabilityListener()}
                        if input["startListener"] as? Bool == true {model.startWorkspaceCommandServer()}
                        if input["holdPersistence"] as? Bool == true {
                            model.holdLayoutReliabilityPersistence(root:root)
                            try JSONSerialization.data(withJSONObject:["saved":true,"hidden":true]).write(to:reply,options:.atomic)
                            continue
                        }
                        if let variant=input["accountVariant"] as? Bool {model.settings.syncServer=variant ? originalServer+"#isolated-account" : originalServer}
                        if input["retryPersistence"] as? Bool == true {model.retryLayoutReliabilityPersistence()}
                        if let commands=input["commands"] as? [[String:Any]] {
                            if input["syncBatch"] as? Bool == true {try model.applyLayoutReliabilitySyncBatch(commands)}
                            else {for command in commands {
                                let value=try model.workspaces.applying(command:JSONSerialization.data(withJSONObject:command))
                                if input["synced"] as? Bool == true {model.applyLayoutReliabilitySync(value)}
                                else {model.workspaces=value}
                            }}
                        }
                        if input["signalApplied"] as? Bool == true {try Data().write(to:URL(fileURLWithPath:root+"/mutation-applied"))}
                        let saved=await model.flushWorkspaceWrites()
                        try JSONSerialization.data(withJSONObject:["saved":saved,"hidden":NSApp.windows.allSatisfy({!$0.isVisible})]).write(to:reply,options:.atomic)
                    }catch {try? Data("{\"failed\":true}".utf8).write(to:reply,options:.atomic)}
                }
                try? await Task.sleep(for:.milliseconds(20))
            }
            let persisted=await model.flushWorkspaceWrites()
            state.passed=persisted&&FileManager.default.fileExists(atPath:root+"/layout-host-stop")&&NSApp.windows.allSatisfy({!$0.isVisible})
        }
        let deadline=Date().addingTimeInterval(490)
        while !state.done,Date()<deadline {RunLoop.current.run(until:Date().addingTimeInterval(0.02))}
        print("layout native fixture prohibited; visible=\(NSApp.windows.filter(\.isVisible).count); passed=\(state.passed)")
        return state.done&&state.passed
    }
}
