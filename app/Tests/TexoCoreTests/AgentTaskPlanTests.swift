import Foundation
import Testing
@testable import TexoCore

@Suite("Agent 任务进度")
struct AgentTaskPlanTests {
    @Test("结构化计划可缓存，完成项和当前任务由状态决定")
    func structured() throws {
        let plan = try #require(AgentTaskPlan(event: ["steps": [
            ["step": "查证数据", "status": "completed"],
            ["step": "搭建骨架", "status": "in_progress"],
            ["step": "本地验证", "status": "pending"],
        ], "explanation": "先还原，再验证"]))
        #expect(plan.completedCount == 1 && plan.current?.step == "搭建骨架")
        #expect(plan.defaultExpanded && !plan.isComplete)
        #expect(try JSONDecoder().decode(AgentTaskPlan.self, from: JSONEncoder().encode(plan)) == plan)
        #expect(AgentTaskPlan(legacyNotice: plan.transcriptText)?.steps == plan.steps)
        let complete = try #require(AgentTaskPlan(event: ["steps": [["step": "验证", "status": "completed"]]]))
        #expect(complete.isComplete && !complete.defaultExpanded)
        let empty = try #require(AgentTaskPlan(event: ["steps": [[String: String]]()]))
        #expect(empty.steps.isEmpty && !empty.isComplete)
    }

    @Test("普通通知和损坏的计划不能被误识别或丢掉部分任务")
    func invalid() {
        for text in ["普通通知", "[pending] ", "[pending] 完整任务\n说明", "[unknown] 任务", "[completed]缺少空格", ""] {
            #expect(AgentTaskPlan(legacyNotice: text) == nil)
        }
        #expect(AgentTaskPlan(event: ["steps": [["step": "正常", "status": "pending"], ["status": "completed"]]]) == nil)
        #expect(AgentTaskPlan(event: ["steps": Array(repeating: ["step": "task", "status": "pending"], count: 51)]) == nil)
    }
}
