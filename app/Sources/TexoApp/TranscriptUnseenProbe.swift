import Foundation

/// New-content accounting goes through the real event decoder and expansion state.
enum TranscriptUnseenProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool) {
            print(condition ? "✓ \(name)" : "✗ \(name)")
            ok = ok && condition
        }
        let model = AgentStreamModel(probeSessionID: "folded-unseen")
        defer { model.detach() }
        var sequence = 10
        @discardableResult
        func feed(_ type: String, _ fields: [String: Any] = [:]) -> UInt64 {
            var event = fields
            event["type"] = type; event["seq"] = sequence
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
            defer { sequence += 1 }
            return UInt64(sequence)
        }
        feed("assistant_message", ["item": "intro", "text": "先检查现有实现。"])
        model.park(at: 120)
        let thought = feed("reasoning_delta", ["item": "thought", "text": "检查中"])
        feed("reasoning_delta", ["item": "thought", "text": "，继续检查"])
        check("收起的独立思考新增和续写都不提示", !model.unseen.any)

        model.toggleReasoning(thought)
        check("主动展开思考不制造新消息", !model.unseen.any)
        feed("reasoning_delta", ["item": "thought", "text": "，现在正文可见"])
        check("展开的思考续写仍提示新内容", model.unseen.count == 0 && model.unseen.growing)
        model.markSeen()
        feed("tool_requested", ["call_id": "first", "name": "shell", "summary": "pwd"])
        feed("reasoning_delta", ["item": "thought", "text": "，已归入收起工具组"])
        check("思考自身展开但所属工具组收起时不提示", !model.unseen.any)

        let before = model.messages.count
        model.setScrollInteraction(active: true)
        let displayed = model.displayRows
        for index in 0..<15 {
            feed("reasoning_delta", ["item": "hidden-\(index)", "text": "检查第 \(index) 步"])
            feed("tool_requested", ["call_id": "hidden-\(index)", "name": "shell", "summary": "pwd"])
        }
        check("冻结滚动展示期间收起组里确实新增了 30 条记录",
              model.messages.count == before + 30 && model.displayRows == displayed)
        check("折叠组内新增 30 条记录不产生新消息或新内容提示", !model.unseen.any)
        model.setScrollInteraction(active: false)

        model.toggleGroup(thought)
        feed("tool_requested", ["call_id": "visible", "name": "shell", "summary": "ls"])
        check("已展开工具组里的新增工具行计为一条", model.unseen.count == 1)
        model.markSeen()
        model.toggleGroup(thought)
        feed("tool_requested", ["call_id": "folded-again", "name": "shell", "summary": "pwd"])
        check("重新收起组后停止累加隐藏记录", !model.unseen.any)

        feed("assistant_delta", ["item": "empty", "text": "  \n"])
        check("空白助手占位不计为新消息", !model.unseen.any)
        feed("assistant_delta", ["item": "empty", "text": "检查完成。"])
        check("占位变成可见回复时计为一条新消息", model.unseen.count == 1 && !model.unseen.growing)
        model.markSeen()
        feed("assistant_delta", ["item": "empty", "text": "接下来修改。"])
        check("普通回复续写保持新内容提示", model.unseen.count == 0 && model.unseen.growing)
        model.markSeen()
        feed("assistant_message", ["item": "next", "text": "已修复。"])
        check("折叠活动之后的真正回复仍计数", model.unseen.count == 1)
        model.markSeen()
        model.ingestForProbe(#"{"type":"user_message","seq":1,"text":"补回的旧历史"}"#)
        check("补回更早的历史不冒充新消息", !model.unseen.any)
        model.jumpToBottom()
        feed("assistant_delta", ["item": "next", "text": "验证通过。"])
        check("回到底部后继续输出不提示未读", !model.unseen.any && !model.awayFromBottom)
        return ok
    }
}
