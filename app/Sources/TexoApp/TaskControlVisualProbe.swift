import AppKit
import TexoCore
import Foundation
import SwiftUI

/// The actual background-task popover content, without presenting/tracking it.
/// All data/home/key material is preseeded before ContextApp constructs a Model.
@MainActor enum TaskControlVisualProbe {
    static func run() -> Bool {
        let env=ProcessInfo.processInfo.environment
        guard let output=env["TEXO_VISUAL_OUTPUT"],env["TEXO_HOME"]==output+"/.texo-probe-home",
              let seed=WorkspacesStore.load(from:URL(fileURLWithPath:output+"/.texo-probe-home/workspaces.json")),seed.list.count==1,seed.currentID=="visual-seed",seed.current.members.isEmpty,
              let key=try? Data(contentsOf:URL(fileURLWithPath:output+"/.texo-probe-home/web-vault.key")),key.count==32,
              let data=try? Data(contentsOf:URL(fileURLWithPath:output+"/fixture.json")),let fixture=try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              let rows=fixture["tasks"] as? [[String:Any]],let scenes=fixture["scenes"] as? [[String:Any]] else {print("FAIL isolated task fixture");return false}
        do{try PrivateModelProbeSeed.prepare(root:output+"/.texo-probe-home");try PrivateModelProbeSeed.validateExisting(root:output+"/.texo-probe-home")}catch{print("FAIL private identity: \(error)");return false}
        NSApp.setActivationPolicy(.prohibited)
        do {
            let tasks=rows.compactMap(AgentBackgroundTask.init)
            guard tasks.count==rows.count else{return false}
            var frames=[[String:Any]]()
            for scene in scenes {
                guard let name=scene["name"] as? String else{return false}
                let controls=AgentBackgroundTasksViewModel();controls.selectedTaskID=scene["selected"] as? String
                controls.configure(source:"local/visual",created:"123",store:AgentTaskControlFile(root:output+"/.texo-probe-home",scope:name))
                controls.bind(window:"private-reference-window");controls.runtime(epoch:"runtime-private-control",enabled:true);controls.reconcile(tasks)
                if let id=controls.selectedTaskID,let target=controls.targets[id] {controls.setDraft(scene["draft"] as? String ?? "",target:target)}
                let view=AgentBackgroundTasksPopover(tasks:tasks,cwd:fixture["cwd"] as? String,canControl:scene["connected"] as? Bool ?? true,model:controls,control:{_ in preconditionFailure("reference cannot send a task control")})
                    .background(AppTheme.surface).clipShape(RoundedRectangle(cornerRadius:12)).preferredColorScheme(Probe.shotScheme)
                let host=NSHostingView(rootView:view)
                let size=host.fittingSize;host.sizingOptions=[];host.frame=NSRect(origin:.zero,size:size)
                let window=ManagementVisualProbe.Window(contentRect:host.frame.offsetBy(dx:-30000,dy:-30000),styleMask:.borderless,backing:.buffered,defer:false)
                window.contentView=host;host.layoutSubtreeIfNeeded();ProbeSupport.settle(0.3);host.layoutSubtreeIfNeeded()
                var frame=try ManagementVisualProbe.save(host,to:output+"/"+name+".png")
                frame["name"]=name;frame["visible"]=window.isVisible;frame["key"]=window.isKeyWindow
                frame["controls"]=ManagementVisualProbe.descendants(host).compactMap {v -> [String:Any]? in guard let c=v as? NSControl else{return nil};return ["class":String(describing:type(of:c)),"font":c.font?.fontName ?? "","size":c.font?.pointSize ?? 0,"enabled":c.isEnabled]}
                guard !window.isVisible && !window.isKeyWindow && !NSApp.isActive else{return false}
                frames.append(frame);window.contentView=nil
            }
            let manifest:[String:Any]=["frames":frames,"source":"production AgentBackgroundTasksPopover content","trackingPopupTested":false,"menuPlate":false,"activation":"prohibited","active":NSApp.isActive,"physicalInputTested":false,"coreStarted":false,"os":ProcessInfo.processInfo.operatingSystemVersionString]
            try ManagementVisualProbe.json(manifest).write(to:URL(fileURLWithPath:output+"/native-task-controls.json"));return true
        } catch {print("FAIL \(error)");return false}
    }
}
