import AppKit
import TexoCore
import Foundation

/// Private protocol/controller integration. No UI presentation or external IO.
@MainActor enum AgentTaskControlProbe {
    private final class Wire:AgentPanelConnection,@unchecked Sendable {
        var failed=false;var values:[[String:Any]]=[]
        func send(_ value:[String:Any])throws {if failed{throw CocoaError(.fileWriteUnknown)};values.append(value)}
        func detach(){}
    }
    static func run()->Bool {
        let env=ProcessInfo.processInfo.environment
        guard let output=env["TEXO_VISUAL_OUTPUT"],let root=env["TEXO_HOME"],root==output+"/.texo-probe-home" else{return false}
        do{try PrivateModelProbeSeed.prepare(root:root);try PrivateModelProbeSeed.validateExisting(root:root)}catch{print("FAIL private identity: \(error)");return false}
        NSApp.setActivationPolicy(.prohibited)
        var checks=[[String:Any]]()
        func check(_ name:String,_ value:Bool){checks.append(["name":name,"ok":value]);print("\(value ? "PASS":"FAIL") \(name)")}
        let wire=Wire(),model=AgentStreamModel(probeSessionID:"private-task-controls",taskSessionCreated:123,connection:wire)
        defer{model.detach()}
        let owner=UUID();model.bindBackgroundTaskWindow(owner)
        var sequence:UInt64=0
        func feed(_ v:[String:Any]){var value=v;sequence+=1;value["seq"]=sequence;model.ingestForProbe(String(decoding:try! JSONSerialization.data(withJSONObject:value),as:UTF8.self))}
        func identity(_ strong:Bool=true){feed(["type":"session_started","agent":"texo-agent","runtime_epoch":"runtime-private","capabilities":["background_tasks","task_control_v1"]+(strong ? ["task_control_consumption_v1"]:[])])}
        let id="task-"+String(repeating:"1",count:32)
        func tasks(_ seq:UInt64=10){feed(["type":"tasks_updated","provider":"texo-agent","tasks":[["id":id,"state":"waiting","control_instance":"worker-private","control_version":3,"generation":1,"pending":["request_id":"original-question","type":"user_input_required","seq":seq]]]])}
        identity();tasks();model.composer.draft="主草稿仍保留"
        let ui=model.backgroundTaskControls,target=ui.targets[id]!
        ui.setDraft("原回答",target:target);wire.failed=true
        check("Native socket failure keeps original reply",!model.controlBackgroundTask(.send(target,"原回答")) && ui.drafts[id]=="原回答" && ui.unresolved.count==1)
        let request=ui.unresolved[0].request,count=wire.values.count;wire.failed=false
        check("unknown action is never replayed",!model.controlBackgroundTask(.send(target,"原回答")) && wire.values.count==count)
        check("explicit query retains original UUID",model.controlBackgroundTask(.query(request)) && wire.values.last?["type"] as? String=="task_control_query" && wire.values.last?["request_id"] as? String==request.request_id)
        feed(["type":"user_input_resolved","request_id":"original-question","answers":["answer":"legacy other answer"]])
        check("legacy resolution does not clear Native draft",ui.drafts[id]=="原回答" && ui.unresolved.count==1)
        let raw=try! JSONSerialization.jsonObject(with:JSONEncoder().encode(request))
        feed(["type":"task_control_receipt","request":raw,"phase":"confirmed","receipt_version":1])
        check("old unsafe receipt cannot clear Native draft",ui.drafts[id]=="原回答" && ui.unresolved.count==1)
        feed(["type":"task_control_receipt","request":raw,"phase":"confirmed","receipt_version":2])
        check("strong original receipt clears only its own draft",ui.drafts[id]=="" && model.composer.draft=="主草稿仍保留" && ui.unresolved.isEmpty)
        let old=ui.targets[id]!;tasks(12)
        let n=wire.values.count
        check("late same-pending A-B-A cannot answer new sequence",!model.controlBackgroundTask(.send(old,"late")) && wire.values.count==n)
        let beforeMove=ui.targets[id]!;model.bindBackgroundTaskWindow(UUID());model.bindBackgroundTaskWindow(owner)
        check("late original-window A-B-A cannot send",!model.controlBackgroundTask(.send(beforeMove,"late")) && wire.values.count==n)
        identity(false);tasks(12)
        check("old runtime is read only",ui.targets.isEmpty && !model.canControlBackgroundTasks)
        identity();tasks(12);model.bindBackgroundTaskWindow(nil)
        check("missing original Native owner is read only",ui.targets.isEmpty && !model.canControlBackgroundTasks)
        let noSource=AgentStreamModel(probeSessionID:"no-source",connection:wire);defer{noSource.detach()}
        noSource.ingestForProbe(#"{"seq":1,"type":"session_started","agent":"texo-agent","runtime_epoch":"r","capabilities":["background_tasks","task_control_v1","task_control_consumption_v1"]}"#)
        noSource.bindBackgroundTaskWindow(owner)
        check("missing original Native created is read only",!noSource.canControlBackgroundTasks)
        check("no visible or active window",!NSApp.isActive && !NSApp.windows.contains(where:{$0.isVisible||$0.isKeyWindow}) && NSApp.activationPolicy() == .prohibited)
        let result:[String:Any]=["ok":checks.allSatisfy{$0["ok"] as? Bool==true},"checks":checks,"scope":"Native production controller with synthetic connection port","physicalInputTested":false,"realCoreTransportTested":false,"paidModelRequests":0,"visible":false,"activation":"prohibited"]
        do {try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output+"/receipt.json"))}catch{return false}
        return checks.allSatisfy{$0["ok"] as? Bool==true}
    }
}
