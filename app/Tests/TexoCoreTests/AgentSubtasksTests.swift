import XCTest
import Testing
@testable import TexoCore

final class AgentSubtasksTests: XCTestCase {
    private func start(_ index: Int = 0, seq: UInt64 = 10, prompt: String = "研究任务（只读，勿改文件）：研究 W1-1 背景装饰规则\n给出来源") -> AgentSubtasks {
        AgentSubtasks(event: ["type":"subagent_started", "parent_call":"delegate-1", "index":index, "task":prompt], sequence: seq)!
    }

    private func end(_ index: Int = 0, seq: UInt64 = 20, result: [String: Any] = ["ok":true, "answer":"已找到源码与布局。\n证据见 scenery.asm。"] ) -> AgentSubtasks {
        AgentSubtasks(event: ["type":"subagent_completed", "parent_call":"delegate-1", "index":index, "result":result], sequence: seq)!
    }

    func testTaskTitleKeepsFullInstructionsAndResult() {
        var batch = start()
        batch.merge(end())
        XCTAssertEqual(batch.tasks[0].title, "研究 W1-1 背景装饰规则")
        XCTAssertTrue(batch.tasks[0].prompt.contains("给出来源"))
        XCTAssertEqual(batch.tasks[0].result, "已找到源码与布局。\n证据见 scenery.asm。")
        XCTAssertEqual(batch.tasks[0].status, .completed)
    }

    func testReverseDeliveryDoesNotReviveCompletedTask() {
        var batch = end()
        batch.merge(start())
        batch.merge(start(seq: 11))
        XCTAssertEqual(batch.tasks.count, 1)
        XCTAssertEqual(batch.tasks[0].status, .completed)
        XCTAssertEqual(batch.tasks[0].title, "研究 W1-1 背景装饰规则")
        XCTAssertTrue(batch.tasks[0].result.contains("scenery.asm"))
    }

    func testIndependentMembersAndFailureSummary() {
        var batch = start(1)
        batch.merge(start(0))
        batch.merge(end(1, result: ["ok":false, "error":"网络连接失败\n具体请求错误"]))
        XCTAssertEqual(batch.tasks.map(\.id), [0, 1])
        XCTAssertEqual(batch.summary, "0/2 complete · 1 running · 1 failed")
        XCTAssertEqual(batch.tasks[1].failureSummary, "网络连接失败")
        batch.merge(end(0))
        XCTAssertEqual(batch.summary, "1/2 complete · 1 failed")
    }

    func testTurnBoundaryAndLateResult() {
        var batch = start()
        batch.settle(before: 30, as: .interrupted)
        XCTAssertEqual(batch.tasks[0].status, .interrupted)
        batch.merge(end(seq: 20))
        XCTAssertEqual(batch.tasks[0].status, .completed)
        batch.merge(start(1, seq: 40))
        batch.settle(before: 30, as: .unavailable)
        XCTAssertEqual(batch.tasks[1].status, .running)
        batch.settle(before: 50, as: .unavailable)
        XCTAssertEqual(batch.tasks[1].status, .unavailable)
        XCTAssertEqual(batch.completedCount, 1)
    }

    func testLegacyCacheDoesNotClaimRunningOrCompletion() throws {
        let batch = AgentSubtasks(legacyNotice: "子 Agent：研究任务：检查关卡\n完整原文", sequence: 7)!
        XCTAssertEqual(batch.tasks[0].status, .unavailable)
        XCTAssertEqual(batch.tasks[0].title, "检查关卡")
        XCTAssertEqual(try JSONDecoder().decode(AgentSubtasks.self, from: JSONEncoder().encode(batch)), batch)
        XCTAssertEqual(AgentSubtasks(legacyNotice: "子会话：研究任务：检查关卡\n完整原文", sequence: 7), batch)
        XCTAssertNil(AgentSubtasks(legacyNotice: "子会话： ", sequence: 7))
        XCTAssertNil(AgentSubtasks(legacyNotice: "普通通知", sequence: 7))
    }

    func testMissingAndMalformedDataRemainUnknown() {
        XCTAssertNil(AgentSubtasks(event: ["type":"subagent_started", "task":"检查"], sequence: 1))
        XCTAssertNil(AgentSubtasks(event: ["type":"subagent_started", "parent_call":"p", "index":-1, "task":"检查"], sequence: 1))
        XCTAssertEqual(end(result: [:]).tasks[0].status, .unavailable)
        XCTAssertEqual(end().tasks[0].title, "Subsession 1")
        XCTAssertEqual(start(prompt: String(repeating: "测", count: 100)).tasks[0].title.count, 65)
    }
}

@Suite("只读子会话恢复状态")
struct AgentSubtaskResumeTests {
    @Test("触限有摘要仍然待续，缓存往返保留状态")
    func partial() throws {
        let batch = try #require(AgentSubtasks(event: ["type": "subagent_completed", "parent_call": "d", "index": 0,
            "result": ["ok": false, "partial": true, "answer": "已确认两处，还需检查第三处"]], sequence: 2))
        #expect(batch.tasks[0].status == .partial)
        #expect(batch.completedCount == 0 && batch.failedCount == 0)
        #expect(batch.summary == "0/1 complete · 1 to be continued")
        let copy = try JSONDecoder().decode(AgentSubtasks.self, from: JSONEncoder().encode(batch))
        #expect(copy == batch)
        let legacy = try #require(AgentSubtasks(event: ["type": "subagent_completed", "parent_call": "d", "index": 0,
            "result": ["ok": true, "partial": true]], sequence: 3))
        #expect(legacy.tasks[0].status == .partial)
    }

    @Test("恢复调用无新指令仍显示进行中，真实完成才结算")
    func resume() throws {
        var batch = try #require(AgentSubtasks(event: ["type": "subagent_started", "parent_call": "r", "index": 0,
            "agent_id": "agent-example"], sequence: 1))
        #expect(batch.tasks[0].title == "继续子会话")
        #expect(batch.tasks[0].status == .running)
        let finished = try #require(AgentSubtasks(event: ["type": "subagent_completed", "parent_call": "r", "index": 0,
            "result": ["ok": true, "partial": false, "answer": "完整结果"]], sequence: 2))
        batch.merge(finished)
        #expect(batch.completedCount == 1 && batch.tasks[0].result == "完整结果")
        #expect(AgentSubtasks(event: ["type": "subagent_started", "parent_call": "r", "index": 0], sequence: 1) == nil)
    }
}
