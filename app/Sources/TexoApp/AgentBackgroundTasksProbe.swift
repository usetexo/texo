import AppKit
import TexoCore
import SwiftUI

enum AgentBackgroundTasksProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) {
            print("\(value ? "✓" : "✗") \(name)")
            ok = ok && value
        }
        let briefs = ["敌人与道具精灵 + HUD 字体", "地形与背景图块美术", "马里奥像素美术"]
        let tasks = briefs.enumerated().map { index, role in
            AgentBackgroundTask([
                "id": "task-\(index)", "state": index == 1 ? "stopped" : "interrupted",
                "prompt": "项目：在 /Users/demo/texo-test 用 HTML5 Canvas 复刻 FC《超级马里奥兄弟》World 1-1，画面要求尽量与 FC 原版一致。团队分工中你只负责【\(role)】。",
                "last_message": index == 1 ? "Now let me inspect the workspace structure." : "I'll start by reading the contract and palette, then build the two art files."
            ])!
        }
        let waiting = AgentBackgroundTask([
            "id": "waiting", "state": "waiting","control_version":3,"control_instance":"worker-private","generation":1, "prompt": "你负责【本地验证】。",
            "last_message": "准备执行验证。",
            "pending": ["approval_id": "approval", "type": "approval_required", "summary": "运行本地检查命令，确认关卡与素材可以一起加载。"]
        ])!
        func capture(_ name: String, tasks: [AgentBackgroundTask], selected: String? = nil, connected: Bool = true) {
            let controls = AgentBackgroundTasksViewModel()
            controls.selectedTaskID = selected
            let view = AgentBackgroundTasksPopover(
                tasks: tasks, cwd: "/Users/demo/texo-test", canControl: connected,
                model: controls, control: { _ in true }
            )
            .background(AppTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(20).background(AppTheme.canvas)
            .preferredColorScheme(.dark)
            let host = NSHostingView(rootView: view)
            let size = host.fittingSize
            check("\(name)：固定窄浮层，无横向溢出", abs(size.width - 480) < 1 && size.height > 100 && size.height < 560)
            let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            window.orderFront(nil)
            defer { window.orderOut(nil) }
            for _ in 0..<5 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            host.layoutSubtreeIfNeeded()
            let path = "/tmp/texo-tasks-\(name).png"
            var captured = false
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    do { try png.write(to: URL(fileURLWithPath: path)); captured = true } catch { }
                }
            }
            check("\(name)：原生截图 \(path)", captured)
        }
        capture("overview", tasks: tasks)
        capture("detail", tasks: tasks, selected: tasks[0].id, connected: false)
        capture("approval", tasks: [waiting] + tasks, selected: waiting.id)
        capture("empty", tasks: [])
        let providers = ["Claude", "Codex", "OpenCode"].enumerated().map { index, name in
            AgentBackgroundTask(["id": "provider-\(index)", "title": "\(name) · Renderer", "state": ["running", "completed", "failed"][index],
                                 "prompt": "Implement the renderer", "last_message": "Checking sprite alignment and collision bounds.", "read_only": true])!
        }
        capture("providers", tasks: providers)
        capture("provider-detail", tasks: providers, selected: providers[0].id)
        check("提供方任务隐藏控制；texo 任务继续可控", !providers[0].supportsControl && waiting.supportsControl)
        let model = AgentStreamModel(probeSessionID: "provider-tasks-state")
        defer { model.detach() }
        model.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"codex","capabilities":["background_tasks"]}"#)
        model.ingestForProbe(#"{"type":"tasks_updated","seq":3,"tasks":[{"id":"child","state":"completed","title":"Reviewer","read_only":true}]}"#)
        model.ingestForProbe(#"{"type":"tasks_updated","seq":2,"tasks":[]}"#)
        check("任务能力与乱序快照", model.supportsBackgroundTasks && model.backgroundTasks.first?.displayTitle == "Reviewer")
        let restored = AgentStreamModel(probeSessionID: "provider-tasks-restored")
        defer { restored.detach() }
        if let cache = try? model.cachedPanelForProbe() { try? restored.restorePanelForProbe(cache) }
        check("重连缓存保留外部只读任务", restored.backgroundTasks == model.backgroundTasks && restored.backgroundTasks.first?.supportsControl == false)
        model.ingestForProbe(#"{"type":"session_started","seq":4,"agent":"codex","capabilities":["background_tasks"]}"#)
        model.ingestForProbe(#"{"type":"tasks_updated","seq":3,"tasks":[{"id":"old","state":"running"}]}"#)
        check("新运行时清理旧快照，迟到事件不复活任务", model.backgroundTasks.isEmpty)

        final class Wire: AgentPanelConnection, @unchecked Sendable {
            var values: [[String: Any]] = []
            func send(_ value: [String: Any]) throws { values.append(value) }
            func detach() {}
        }
        // Create the isolated directory before AgentTaskControlFile binds its identity.
        let root = ProbeSupport.claimProbeRoot("background-tasks")
        defer { ProbeSupport.releaseProbeRoot(root) }
        let wire = Wire()
        let live = AgentStreamModel(probeSessionID: "subagent-approval-\(UUID().uuidString.prefix(8))",
                                    taskSessionCreated: 123, connection: wire)
        defer { live.detach() }
        live.bindBackgroundTaskWindow(UUID())
        var sequence: UInt64 = 0
        func feed(_ v: [String: Any]) {
            var value = v; sequence += 1; value["seq"] = sequence
            live.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self))
        }
        feed(["type": "session_started", "agent": "texo-agent", "runtime_epoch": "runtime-sub",
              "capabilities": ["background_tasks", "task_control_v1", "task_control_consumption_v1"]])
        let childID = "task-" + String(repeating: "2", count: 32)
        feed(["type": "tasks_updated", "provider": "texo-agent", "tasks": [[
            "id": childID, "state": "waiting", "title": "本地验证", "control_instance": "worker-sub", "control_version": 3,
            "generation": 1, "pending": ["approval_id": "approve-1", "type": "approval_required", "seq": 7,
                                         "summary": "运行 npm test，确认关卡能加载。"],
        ]]])
        check("子 Agent 审批已绑定当前窗口与可写日志",
              live.canControlBackgroundTasks && live.backgroundTaskControls.journalReady
                && live.backgroundTaskControls.targets[childID] != nil)
        let pending = AgentComposerContainerNSView.subagentApproval(in: live)
        check("子 Agent 的待批准请求变成主对话那张审批卡（标明来源、只给批准一次 / 拒绝）",
              pending?.task.id == childID && pending?.approval.summary == "运行 npm test，确认关卡能加载。"
                && pending?.approval.allowedDecisions == ["allow_once", "deny"])
        if let pending {
            let before = wire.values.count
            let sent = live.controlBackgroundTask(.approve(pending.target))
            let last = wire.values.last
            let request = last?["request"] as? [String: Any]
            let original = request?["pending"] as? [String: Any]
            check("在主对话那张卡上点批准，回给的是那个子 Agent",
                  sent && wire.values.count == before + 1 && last?["type"] as? String == "task_control"
                    && request?["task_id"] as? String == childID && request?["action"] as? String == "task_reply"
                    && request?["decision"] as? String == "allow_once" && original?["id"] as? String == "approve-1"
                    && original?["kind"] as? String == "approval_required" && original?["seq"] as? Int == 7)
        }
        return ok
    }
}
