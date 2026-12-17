import Foundation
import Testing
@testable import TexoCore

@Suite("后台任务摘要")
struct AgentBackgroundTaskTests {
    private func task(_ id: String = "worker", state: String = "running", prompt: String = "测试任务",
                      pending: [String: Any]? = nil, message: String = "") -> AgentBackgroundTask {
        var object: [String: Any] = ["id": id, "state": state, "prompt": prompt, "last_message": message,"control_version":3,"control_instance":"worker-current","generation":1]
        object["pending"] = pending
        return AgentBackgroundTask(object)!
    }

    @Test("重复项目指令提取明确分工，其他方括号不能误作标题")
    func titles() {
        let prompt = "项目：在 /Users/demo/texo-test 复刻【超级马里奥】。团队分工中你只负责【敌人与道具精灵\n + HUD 字体】。不要改其他文件。"
        let worker = task(prompt: prompt)
        #expect(worker.displayTitle == "敌人与道具精灵 + HUD 字体")
        #expect(worker.prompt == prompt)
        #expect(task(prompt: "你负责【马里奥像素美术】。").displayTitle == "马里奥像素美术")
        #expect(task(prompt: "## Fix [parser] errors\nRead the contract first.").displayTitle == "Fix [parser] errors")
        #expect(task(prompt: "\n  ").displayTitle == "Untitled subsession")
    }

    @Test func backgroundSummariesFormatToolNamesAndPreserveRequest() {
        let raw = "使用 mcp__drive__list_files"
        let worker = task(pending: ["approval_id": "a", "summary": raw])
        #expect(worker.requestSummary == raw)
        #expect(worker.displayRequestSummary == "使用 Drive · List Files")
        #expect(worker.activitySummary == worker.displayRequestSummary)
        #expect(task(message: raw).activitySummary == "使用 Drive · List Files")
    }

    @Test("终止任务仍计入概览，中断和待处理请求不会被运行数掩盖")
    func attentionAndOrder() {
        let stopped = task("stopped", state: "stopped")
        let first = task("first", state: "interrupted")
        let second = task("second", state: "interrupted")
        let screenshot = [first, stopped, second]
        #expect(AgentBackgroundTask.attentionSummary(screenshot) == "2 interrupted")
        #expect(AgentBackgroundTask.ordered(screenshot).map(\.id) == ["first", "second", "stopped"])
        let waiting = task("waiting", state: "waiting", pending: ["request_id": "q", "type": "user_input_required", "questions": [["question": "选择哪种配色？"]]])
        #expect(waiting.statusLabel == "Awaiting answer" && waiting.activitySummary == "选择哪种配色？")
        #expect(AgentBackgroundTask.ordered([stopped, task("run"), first, waiting, second]).map(\.id)
                == ["waiting", "first", "second", "run", "stopped"])
        #expect(AgentBackgroundTask.attentionSummary([first, waiting]) == "1 pending · 1 interrupted")
        #expect(AgentBackgroundTask.attentionSummary([stopped]) == nil)
    }

    @Test("待命不是完成，过期审批不能让终止任务重新出现操作")
    func lifecycle() {
        let approval: [String: Any] = ["approval_id": "a", "type": "approval_required", "summary": "运行检查"]
        #expect(task(state: "idle").statusLabel == "On standby" && task(state: "idle").isLive)
        #expect(task(state: "starting").isLive)
        #expect(task(state: "waiting", pending: approval).statusLabel == "Awaiting Approval")
        for state in ["interrupted", "stopped"] {
            let worker = task(state: state, pending: approval)
            #expect(!worker.needsReply && !worker.isLive)
        }
        #expect(task(message: "\nFirst line\nsecond line\t").activitySummary == "First line second line")
    }

    @Test("提供方任务只读、名称优先、完成与失败明确显示")
    func providerTasks() throws {
        let worker = AgentBackgroundTask(["id": "child", "state": "running", "title": "Renderer", "prompt": "Long original assignment", "read_only": true, "can_stop": true])!
        #expect(worker.displayTitle == "Renderer")
        #expect(worker.isLive && !worker.supportsControl && worker.supportsStopOnly)
        #expect(AgentBackgroundTask(["id": "done-ro", "state": "completed", "read_only": true, "can_stop": true])?.supportsStopOnly == false)
        #expect(task().supportsControl && !task().supportsStopOnly)
        #expect(AgentBackgroundTask(["id":"legacy","state":"running","control_version":1,"control_instance":"w","generation":1])?.supportsControl==false)
        let restored = try JSONDecoder().decode(AgentBackgroundTask.self, from: JSONEncoder().encode(worker))
        #expect(restored == worker && !restored.supportsControl && restored.supportsStopOnly)
        #expect(task(state: "completed").statusLabel == "Completed")
        #expect(task(state: "failed").statusLabel == "Failed")
        #expect(task(state: "unknown").statusLabel == "Unconfirmed")
        #expect(!task(state: "completed").isLive && !task(state: "failed").isLive)
        #expect(AgentBackgroundTask.attentionSummary([task(state: "failed")]) == "1 failed")
    }

    @Test("现有面板缓存仍可恢复，包括原始指令与待审批请求")
    func cachedSnapshot() throws {
        let data = Data(#"{"id":"old-task","state":"waiting","prompt":"原始指令","lastMessage":"最后动态","requestID":"approval-1","requestKind":"approval_required","requestSummary":"执行检查"}"#.utf8)
        let restored = try JSONDecoder().decode(AgentBackgroundTask.self, from: data)
        #expect(restored.needsReply && restored.requestID == "approval-1")
        #expect(try JSONDecoder().decode(AgentBackgroundTask.self, from: JSONEncoder().encode(restored)) == restored)
    }

    @Test("worker 待命时保留失败和部分结束结果，不把旧说明当作成功")
    func failedAndPartialOutcomes() throws {
        let failed = AgentBackgroundTask(["id": "failed", "state": "idle", "outcome": "turn_failed","control_version":3,"control_instance":"worker-current","generation":1,
            "last_message": "I will implement next", "error": "Selected model rejects image input"])!
        #expect(failed.isLive && failed.supportsControl && failed.isFailed)
        #expect(failed.statusLabel == "Failed")
        #expect(failed.activitySummary == "Selected model rejects image input")
        let partial = AgentBackgroundTask(["id": "partial", "state": "idle", "outcome": "delivery_incomplete"])!
        #expect(partial.isPartial && partial.statusLabel == "To be continued")
        #expect(AgentBackgroundTask.attentionSummary([failed, partial]) == "1 failed · 1 to be continued")
        #expect(AgentBackgroundTask.ordered([task("run"), failed, partial]).map(\.id) == ["failed", "partial", "run"])
        #expect(try JSONDecoder().decode(AgentBackgroundTask.self, from: JSONEncoder().encode(failed)) == failed)
    }
}
