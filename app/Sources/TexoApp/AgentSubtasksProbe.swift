import AppKit
import TexoCore
import SwiftUI

enum AgentSubtasksProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) {
            print("\(value ? "✓" : "✗") \(name)"); ok = ok && value
        }
        func emit(_ model: AgentStreamModel, _ event: [String: Any]) {
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        }
        func batch(_ model: AgentStreamModel) -> (UInt64, TranscriptRowSnapshot.Subtasks)? {
            for row in model.snapshots {
                if case .subtasks(let tasks) = row.kind { return (row.id, tasks) }
            }
            return nil
        }
        let model = AgentStreamModel(probeSessionID: "subtasks")
        defer { model.detach() }
        let prompt = "研究任务（只读，勿改文件）：研究 W1-1 背景装饰规则\n\n找出 FC《超级马里奥兄弟》的背景装饰布局与生成规则。\n请给出源码地址、数据表与每屏布局。\n只报告实际读到的内容，并保留来源。"
        emit(model, ["type":"session_started", "seq":1, "agent":"texo-agent", "cwd":"/workspace", "capabilities":["prompt"]])
        emit(model, ["type":"user_message", "seq":2, "text":"还原 FC 超级马里奥 1-1 关"])
        emit(model, ["type":"turn_started", "seq":3])
        emit(model, ["type":"assistant_message", "seq":4, "text":"关卡数据已核对。并行研究背景装饰与素材。"])
        emit(model, ["type":"tool_requested", "seq":5, "name":"delegate", "call_id":"d", "summary":"派发研究任务"])
        emit(model, ["type":"subagent_started", "seq":6, "parent_call":"d", "index":0, "task":prompt])
        check("单任务默认收起，短标题保留完整说明", batch(model)?.1.expanded == false && batch(model)?.1.value.tasks[0].prompt == prompt && batch(model)?.1.value.tasks[0].title == "研究 W1-1 背景装饰规则")
        check("派单工具由子任务卡表示，避免重复活动行", !model.rows.contains { if case .tools = $0 { true } else { false } })
        let directory = ProcessInfo.processInfo.environment["TEXO_SUBTASK_SHOTS"] ?? "/tmp/texo-subtask-shots"
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        ok = screenshot(model, path: directory + "/single-running.png") && ok
        emit(model, ["type":"subagent_started", "seq":7, "parent_call":"d", "index":1, "task":"检查像素素材与调色板\n确认素材的尺寸及使用方式。"])
        emit(model, ["type":"subagent_completed", "seq":10, "parent_call":"d", "index":1, "result":["ok":false, "error":"无法访问原始来源\n详细错误保留在任务结果中。"]])
        emit(model, ["type":"subagent_completed", "seq":11, "parent_call":"d", "index":0, "result":["ok":true, "answer":"已找到背景装饰例程和数据表。\n\n- 布局按页号循环。\n- 数据表包含山丘、灌木和云的位置。\n\n这是界面探针的示例结果。"]])
        emit(model, ["type":"tool_completed", "seq":12, "call_id":"d", "success":true])
        let summary = [L10n.tr("%lld/%lld complete", 1, 2), L10n.tr("%lld failed", 1)].joined(separator: " · ")
        check("两个成员合为一条，完成和失败独立更新且位置不变",
              batch(model)?.0 == 6 && batch(model)?.1.value.summary == summary && model.rows.count == 3)
        ok = screenshot(model, path: directory + "/batch-collapsed.png") && ok
        model.toggleSubtasks(6); model.toggleSubtask(6, task: 0)
        check("展开结果时任务说明仍单独收起", batch(model)?.1.expanded == true && batch(model)?.1.expandedTasks == [0] && batch(model)?.1.expandedInstructions.isEmpty == true)
        ok = screenshot(model, path: directory + "/batch-expanded.png") && ok
        model.toggleSubtask(6, task: 0, instructions: true)
        check("任务说明可独立展开", batch(model)?.1.expandedInstructions == [0])
        ok = screenshot(model, path: directory + "/instructions-expanded.png") && ok
        let restored = AgentStreamModel(probeSessionID: "subtask-cache")
        defer { restored.detach() }
        try! restored.restorePanelForProbe(model.cachedPanelForProbe())
        check("缓存保留成员状态、完整提示词和结果", batch(restored)?.1.value == batch(model)?.1.value)
        check("重开默认收起，不摊开长提示词", batch(restored)?.1.expanded == false)

        let reverse = AgentStreamModel(probeSessionID: "subtask-replay")
        defer { reverse.detach() }
        emit(reverse, ["type":"subagent_completed", "seq":20, "parent_call":"r", "index":0, "result":["ok":true, "answer":"真实结果"]])
        reverse.toggleSubtasks(20)
        emit(reverse, ["type":"subagent_started", "seq":10, "parent_call":"r", "index":0, "task":prompt])
        emit(reverse, ["type":"subagent_started", "seq":10, "parent_call":"r", "index":0, "task":"重复事件"])
        check("结果先到、启动后回放不复活任务且去重，恢复历史位置", batch(reverse)?.0 == 10 && batch(reverse)?.1.value.tasks[0].status == .completed && batch(reverse)?.1.value.tasks[0].prompt == prompt && batch(reverse)?.1.expanded == true && reverse.rows.count == 1)

        let stopped = AgentStreamModel(probeSessionID: "subtask-cancel")
        defer { stopped.detach() }
        emit(stopped, ["type":"turn_started", "seq":1])
        emit(stopped, ["type":"subagent_started", "seq":2, "parent_call":"s", "index":0, "task":"检查代码"])
        let shell = AgentStreamModel(probeSessionID: "cancel-tool")
        defer { shell.detach() }
        emit(shell, ["type":"tool_started", "seq":2, "call_id":"shell"])
        emit(shell, ["type":"turn_cancelled", "seq":5])
        emit(shell, ["type":"tool_started", "seq":3, "call_id":"older"])
        check("取消封口未返回的工具和迟到的历史", shell.messages.compactMap(\.tool).map(\.phase) == [.interrupted, .interrupted])
        emit(shell, ["type":"tool_completed", "seq":4, "call_id":"older", "success":true])
        check("保留迟到的真实结果", shell.messages.last?.tool?.phase == .done(success: true))
        emit(stopped, ["type":"turn_cancelled", "seq":5])
        check("停止轮次后不留下进行中", batch(stopped)?.1.value.tasks[0].status == .interrupted)
        check("取消不再往对话里补一行「这一轮已停止」",
              !stopped.messages.contains { $0.text == "这一轮已停止" }
                  && !stopped.rows.contains { if case .notice = $0 { true } else { false } })
        emit(stopped, ["type":"subagent_started", "seq":3, "parent_call":"s", "index":1, "task":"迟到的启动"])
        check("取消后迟到的启动也显示已停止", batch(stopped)?.1.value.tasks.allSatisfy { $0.status == .interrupted } == true)
        emit(stopped, ["type":"subagent_completed", "seq":4, "parent_call":"s", "index":0, "result":["ok":true, "answer":"停止前已完成"]])
        check("取消前已完成的迟到结果仍正确显示", batch(stopped)?.1.value.tasks[0].status == .completed)
        ok = screenshot(stopped, path: directory + "/cancelled.png") && ok
        let stopRestored = AgentStreamModel(probeSessionID: "subtask-cancel-cache")
        defer { stopRestored.detach() }
        try! stopRestored.restorePanelForProbe(stopped.cachedPanelForProbe())
        emit(stopRestored, ["type":"subagent_started", "seq":4, "parent_call":"s", "index":2, "task":"重开后迟到的启动"])
        check("重开缓存后取消过的边界仍算已停止",
              batch(stopRestored)?.1.value.tasks.first { $0.prompt == "重开后迟到的启动" }?.status == .interrupted)
        var legacyPanel = try! JSONSerialization.jsonObject(with: stopped.cachedPanelForProbe()) as! [String: Any]
        var legacy = (legacyPanel["messages"] as! [[String: Any]]).first { $0["subtasks"] != nil }!
        legacy["id"] = 5
        legacy["role"] = ["notice": [String: String]()]
        // Preserve the on-disk notice regardless of the selected UI language.
        legacy["text"] = "这一轮已停止"
        legacy.removeValue(forKey: "subtasks")
        legacy.removeValue(forKey: "plan")
        legacyPanel["messages"] = (legacyPanel["messages"] as! [[String: Any]]) + [legacy]
        legacyPanel.removeValue(forKey: "cancelledTurns")
        let legacyRestored = AgentStreamModel(probeSessionID: "subtask-cancel-legacy")
        defer { legacyRestored.detach() }
        try! legacyRestored.restorePanelForProbe(try! JSONSerialization.data(withJSONObject: legacyPanel))
        check("老缓存里那行提示也不再画出来",
              !legacyRestored.messages.contains { $0.text == "这一轮已停止" })
        emit(legacyRestored, ["type":"subagent_started", "seq":4, "parent_call":"s", "index":3, "task":"老缓存里迟到的启动"])
        check("老缓存里那行字转出的取消边界仍算已停止",
              batch(legacyRestored)?.1.value.tasks.first { $0.prompt == "老缓存里迟到的启动" }?.status == .interrupted)
        let unknown = AgentStreamModel(probeSessionID: "subtask-missing-result")
        defer { unknown.detach() }
        emit(unknown, ["type":"subagent_started", "seq":1, "parent_call":"u", "index":0, "task":"检查代码"])
        emit(unknown, ["type":"turn_completed", "seq":2])
        check("缺失结果不误报完成", batch(unknown)?.1.value.tasks[0].status == .unavailable)
        emit(unknown, ["type":"notice", "seq":3, "message":"子 Agent：研究任务：旧版提示词\n完整原文"])
        check("旧通知缓存转换为默认收起的子任务", unknown.rows.filter { if case .subtasks = $0 { true } else { false } }.count == 2)

        let first = AgentSubtasks(event: ["type":"subagent_started", "parent_call":"page", "index":0, "task":"分页任务"], sequence: 10)!
        let last = AgentSubtasks(event: ["type":"subagent_completed", "parent_call":"page", "index":0, "result":["ok":true, "answer":"分页结果"]], sequence: 20)!
        let paged = AgentStreamModel.group([.init(id: 10, role: .notice, text: "", subtasks: first), .init(id: 20, role: .notice, text: "", subtasks: last)])
        if case .subtasks(let message)? = paged.first {
            check("历史分页的启动与结果合为一条", paged.count == 1 && message.id == 10 && message.subtasks?.tasks[0].result == "分页结果")
        } else { check("历史分页子任务", false) }
        for toggle: TranscriptTextView.Toggle in [.subtasks(6), .subtask(6, 0), .subtaskInstructions(6, 0)] {
            check("TextKit 展开链接往返 \(toggle)", TranscriptTextView.url(for: toggle).flatMap(TranscriptTextView.toggle(for:)) == toggle)
        }
        let text = NSTextView(usingTextLayoutManager: true)
        let keeper = TranscriptTextView.Keeper()
        keeper.text = text; keeper.model = restored
        defer { keeper.stop() }
        func render(_ expanded: TranscriptTextView.Expanded) {
            keeper.apply(rows: restored.rows, revision: restored.revision, expanded: expanded, bodySize: 14, foreground: .textColor)
        }
        render(.init())
        check("TextKit 收起时不显示结果与完整说明，保留失败原因", !text.string.contains("布局按页号") && !text.string.contains("只报告实际") && text.string.contains("无法访问原始来源"))
        var expanded = TranscriptTextView.Expanded(subtasks: [6:true], subtaskDetails: ["6/0":true])
        render(expanded)
        check("TextKit 展开先展示结果，说明继续收起", text.string.contains("布局按页号") && !text.string.contains("只报告实际"))
        expanded.subtaskInstructions["6/0"] = true
        render(expanded)
        let rendered = text.string
        if let result = rendered.range(of: "布局按页号"),
           let heading = rendered.range(of: L10n.tr("Task Description")),
           let instructions = rendered.range(of: "只报告实际") {
            check("TextKit 展开完整任务说明且排在结果后面",
                  result.upperBound <= heading.lowerBound && heading.upperBound <= instructions.lowerBound)
        } else {
            check("TextKit 缺少结果、说明标题或完整任务说明", false)
        }
        let oldResult = batch(restored)!.1.value.tasks[0].result
        let newResult = oldResult.replacingOccurrences(of: "按页号", with: "按列号")
        emit(restored, ["type":"subagent_completed", "seq":21, "parent_call":"d", "index":0, "result":["ok":true, "answer":newResult]])
        render(expanded)
        check("TextKit 同长度结果更新不会显示旧文本", oldResult.utf8.count == newResult.utf8.count && text.string.contains("按列号") && !text.string.contains("按页号"))

        let synced = AgentStreamModel(probeSessionID: "subtask-state-sync")
        defer { synced.detach() }
        emit(synced, ["type":"panel_snapshot", "version":1, "epoch":"subtask-sync", "sequence":5,
                      "events":[["type":"subagent_started", "seq":3, "parent_call":"sync", "index":0, "task":"快照中的未完成任务"]],
                      "state":[["type":"turn_completed", "seq":5]]])
        check("快照状态收尾也不会留下进行中", batch(synced)?.1.value.tasks[0].status == .unavailable)
        return ok
    }

    @MainActor
    private static func screenshot(_ model: AgentStreamModel, path: String) -> Bool {
        let width = Double(ProcessInfo.processInfo.environment["TEXO_SHOT_WIDTH"] ?? "800") ?? 800
        let host = NSHostingView(rootView: AgentStreamView(model: model).preferredColorScheme(.dark))
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 640), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil) }
        for _ in 0..<6 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        do { try png.write(to: URL(fileURLWithPath: path)); print("✓ 子任务界面截图：\(path)"); return true }
        catch { return false }
    }
}
