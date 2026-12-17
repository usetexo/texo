import AppKit
import TexoCore
import SwiftUI

enum AgentTaskPlanProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) {
            print("\(value ? "✓" : "✗") \(name)"); ok = ok && value
        }
        let model = AgentStreamModel(probeSessionID: "task-plan")
        defer { model.detach() }
        func emit(_ event: [String: Any]) {
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        }
        func planRows(_ source: AgentStreamModel) -> [TranscriptRowSnapshot] {
            source.snapshots.filter { if case .plan = $0.kind { true } else { false } }
        }
        emit(["type":"session_started", "seq":1, "agent":"texo-agent", "capabilities":["prompt"]])
        emit(["type":"user_message", "seq":2, "text":"还原 FC 超级马里奥 1-1 关"])
        let labels = ["查证 FC 原版物理常数与 1-1 关卡数据", "搭建项目骨架（index.html / style.css）",
                      "编写像素素材与调色板（sprites.js、font.js）", "编写 NES 风格音频（audio.js）",
                      "编写 1-1 关卡数据（level11.js）", "编写游戏核心：物理、敌人、相机与 HUD",
                      "本地运行验证，并核对还原度"]
        func steps(_ completed: Int) -> [[String: String]] {
            labels.enumerated().map { ["step":$0.element, "status":$0.offset < completed ? "completed" : $0.offset == completed ? "in_progress" : "pending"] }
        }
        emit(["type":"plan_updated", "seq":4, "steps":steps(0), "call_id":"p1"])
        emit(["type":"tool_requested", "seq":5, "name":"update_plan", "call_id":"p1"])
        emit(["type":"tool_completed", "seq":6, "success":true, "call_id":"p1"])
        emit(["type":"assistant_message", "seq":7, "item":"a", "text":"关卡数据已核对，开始搭建项目骨架。"])
        emit(["type":"plan_updated", "seq":10, "steps":steps(1)])
        emit(["type":"plan_updated", "seq":8, "steps":steps(0)])
        let rows = planRows(model)
        if case .plan(let plan)? = rows.first?.kind {
            check("同一轮只显示最新计划，乱序旧更新不会倒退，身份保持稳定", rows.count == 1 && rows.first?.id == 4 && plan.value.completedCount == 1 && plan.expanded)
        } else { check("任务卡出现", false) }
        check("成功的计划维护工具不重复占一组活动", !model.rows.contains { if case .tools = $0 { true } else { false } })
        model.togglePlan(4)
        if case .plan(let plan)? = planRows(model).first?.kind { check("点击收起仍保留当前步骤", !plan.expanded && plan.value.current?.step == labels[1]) }
        model.togglePlan(4)
        let restored = AgentStreamModel(probeSessionID: "task-plan-cache")
        defer { restored.detach() }
        try! restored.restorePanelForProbe(model.cachedPanelForProbe())
        check("重开面板缓存保留结构化计划", planRows(restored) == planRows(model))
        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-agent-todo.png"
        let width = Double(ProcessInfo.processInfo.environment["TEXO_SHOT_WIDTH"] ?? "780") ?? 780
        let host = NSHostingView(rootView: AgentStreamView(model: model).preferredColorScheme(.dark))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 640), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        for _ in 0..<8 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        host.layoutSubtreeIfNeeded()
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: URL(fileURLWithPath: path)) }
        }
        check("真实面板截图：\(path)", FileManager.default.fileExists(atPath: path))
        emit(["type":"plan_updated", "seq":11, "steps":steps(7)])
        let completed = planRows(model).first!
        let completedModel = AgentStreamModel(probeSessionID: "task-plan-complete")
        defer { completedModel.detach() }
        completedModel.ingestForProbe(#"{"type":"plan_updated","seq":1,"steps":[{"step":"完成验证","status":"completed"}]}"#)
        if case .plan(let plan)? = planRows(completedModel).first?.kind { check("完成计划默认收起", !plan.expanded && plan.value.isComplete) }
        emit(["type":"user_message", "seq":12, "text":"继续另一项任务"])
        emit(["type":"notice", "seq":13, "message":"[in_progress] 兼容旧 texo agent"])
        check("旧通知转换为任务卡，新一轮不覆盖上一轮历史", planRows(model).count == 2 && planRows(model).first == completed)
        emit(["type":"plan_updated", "seq":14, "steps":[[String: String]]()])
        check("空计划清空当前列表", planRows(model).count == 1)
        check("展开链接可往返", TranscriptTextView.url(for: .plan(4)).flatMap(TranscriptTextView.toggle(for:)) == .plan(4))
        return ok
    }
}
