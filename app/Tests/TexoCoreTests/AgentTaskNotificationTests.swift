import Foundation
import Testing
@testable import TexoCore

@Suite("后台任务通知卡片")
struct AgentTaskNotificationTests {
    @Test("结构化通知与旧文本保留同一摘要，缓存往返不丢内容")
    func compatibility() throws {
        let summary = "Background command \"Wait for the episode 3 render to finish, then check the output video\" completed (exit code 0)\n完整结果 & 中文"
        let event = try #require(AgentTaskNotification(event: ["status":"completed", "summary":summary, "task_id":"internal-id", "output-file":"/tmp/internal"]))
        #expect(event == AgentTaskNotification(legacyNotice: "后台任务已完成：" + summary))
        #expect(event == AgentTaskNotification(legacyNotice: "Background task completed：" + summary))
        #expect(event == AgentTaskNotification(legacyNotice: "Background task completed: " + summary))
        #expect(event.summary == summary)
        #expect(event.summary.contains("(exit code 0)\n完整结果 & 中文"))
        #expect(event.title == "Background task completed" && event.symbol == "checkmark.circle" && !event.isFailure)
        #expect(try JSONDecoder().decode(AgentTaskNotification.self, from: JSONEncoder().encode(event)) == event)
        #expect(AgentTaskNotification(legacyNotice: "后台任务更新（paused）：稍后继续")?.status == "paused")
    }

    @Test("完成、失败、停止与取消状态互不混淆")
    func statuses() throws {
        for (status, legacy, label, failed) in [
            ("failed", "后台任务失败", "Background task failed", true),
            ("killed", "后台任务已停止", "Background task stopped", false),
            ("stopped", "后台任务已停止", "Background task stopped", false),
            ("cancelled", "后台任务已取消", "Background task cancelled", false),
            ("paused", "后台任务更新（paused）", "Background task update (paused)", false)
        ] {
            let item = try #require(AgentTaskNotification(event: ["status":status, "summary":"任务摘要"]))
            #expect(item.title == label && item.isFailure == failed)
            #expect(AgentTaskNotification(legacyNotice: legacy + "：任务摘要")?.title == label)
            #expect(AgentTaskNotification(legacyNotice: label + ": 任务摘要")?.title == label)
        }
    }

    @Test("长通知完整保留换行、原始字符与结尾")
    func longSummary() throws {
        let summary = " \n" + String(repeating: "长任务 🐰 ", count: 100) + "\n第二行 < b && c > d"
        let item = try #require(AgentTaskNotification(event: ["status":"failed", "summary":summary]))
        #expect(item.summary.count > 120 && item.summary == summary)
        #expect(item.summary.hasSuffix("第二行 < b && c > d"))
    }

    @Test("普通通知及损坏数据保留原有展示")
    func invalid() {
        for text in ["普通通知", "后台任务已完成", "后台任务已完成： ", "用户解释后台任务已完成：示例", "后台任务更新（bad status）：结果"] {
            #expect(AgentTaskNotification(legacyNotice: text) == nil)
        }
        let invalid: [[String: Any]] = [["status":"failed"], ["status":"", "summary":"结果"], ["status":"bad status", "summary":"结果"], ["status":"completed", "summary":"\n "]]
        for event in invalid {
            #expect(AgentTaskNotification(event: event) == nil)
        }
    }
}
