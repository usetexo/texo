import Foundation
import Testing
@testable import TexoCore

@Suite("统一 Agent 面板协议")
struct AgentPanelContractTests {
    @Test("活动状态的 FFI 输入大小独立于消息正文与工具负载")
    func boundedActivityPayload() throws {
        let body = String(repeating: "长文本", count: 10_000)
        for type in ["assistant_delta", "assistant_message", "reasoning_delta", "reasoning_message",
                     "tool_requested", "tool_started", "tool_completed", "user_message"] {
            let event: [String: Any] = ["type": type, "seq": 5, "streaming": true, "text": body,
                                        "input": ["script": body], "output": body, "attempt": 2, "next_attempt": 3]
            let projected = AgentPanelActivity.activityInput(event)
            #expect(try JSONSerialization.data(withJSONObject: projected).count < 256)
            // Compare with the shared reducer's result for the unmodified wire event.
            let initial: [String: Any] = ["sequence": 0, "turnSequence": 0]
            let reference: AgentPanelActivity = LayoutKernel.reduce("agent_panel_activity_apply",
                                                                    ["state": initial, "event": event])
            var actual = AgentPanelActivity()
            actual.apply(event)
            #expect(actual == reference)
        }
        var activity = AgentPanelActivity()
        activity.apply(["type": "assistant_delta", "seq": 2, "text": ""])
        activity.apply(["type": "reasoning_message", "seq": 3, "text": body, "streaming": false])
        #expect(activity == AgentPanelActivity())
    }

    @Test("持续任务独立于回复轮次，回放和停止保留正确状态")
    func ongoingActivityAcrossTurns() throws {
        var state = AgentPanelActivity()
        state.apply(["type":"notice", "seq":1, "reason":"activity_status", "activity":["state":"waiting", "objective":"watch release"]])
        state.apply(["type":"turn_completed", "seq":2])
        #expect(state.hasOngoingActivity && state.startedAt == nil)
        #expect(state.ongoingLabel?.contains("is running") == true)
        state = try JSONDecoder().decode(AgentPanelActivity.self, from: JSONEncoder().encode(state))
        state.apply(["type":"notice", "seq":3, "reason":"activity_status", "activity":["state":"suspended", "objective":"watch release"]])
        #expect(state.ongoingLabel?.contains("is paused") == true)
        state.apply(["type":"notice", "seq":2, "reason":"activity_status", "activity":["state":"running"]])
        #expect(state.ongoingState == "suspended")
        state.apply(["type":"notice", "seq":4, "reason":"activity_status", "activity":["state":"stopped"]])
        #expect(!state.hasOngoingActivity && state.ongoingLabel == nil)
    }

    @Test("展示相同不因回放游标刷新，但仍保留乱序保护和全部可见状态")
    func activityPresentation() throws {
        var first = AgentPanelActivity()
        first.apply(["type":"turn_started", "seq":1, "timestamp_ms":1000.0])
        first.apply(["type":"assistant_delta", "seq":2, "text":"a"])
        var next = first
        next.apply(["type":"assistant_delta", "seq":10, "text":"b"])
        #expect(first != next && first.hasSamePresentation(as: next))
        next = try JSONDecoder().decode(AgentPanelActivity.self, from: JSONEncoder().encode(next))
        next.apply(["type":"model_activity", "seq":9, "phase":"reasoning"])
        #expect(next.phase == .responding && first.hasSamePresentation(as: next))
        for event: [String: Any] in [
            ["type":"model_activity", "seq":11, "phase":"waiting_network"],
            ["type":"model_activity", "seq":11, "phase":"responding", "attempt":2],
            ["type":"model_activity", "seq":11, "phase":"responding", "next_attempt":3],
            ["type":"turn_started", "seq":11, "timestamp_ms":2000.0],
            ["type":"host_power", "seq":11, "sleeping":false],
            ["type":"turn_metrics", "seq":11, "phase_ms":["model":1000.0]]
        ] {
            var changed = next
            changed.apply(event)
            #expect(!next.hasSamePresentation(as: changed))
        }
        var cursorOnly = AgentPanelActivity()
        cursorOnly.apply(["type":"turn_completed", "seq":10])
        #expect(cursorOnly.hasSamePresentation(as: AgentPanelActivity()))
        cursorOnly.apply(["type":"turn_started", "seq":9, "timestamp_ms":1000.0])
        #expect(cursorOnly.startedAt == nil && cursorOnly.phase == nil)
    }

    @Test("休眠、工具和审核可回放，耗时分阶段，终止后唤醒不恢复忙碌状态")
    func hostPowerAndTiming() throws {
        var state = AgentPanelActivity()
        state.apply(["type":"turn_started", "seq":1, "timestamp_ms":1000.0])
        state.apply(["type":"tool_started", "seq":2])
        #expect(state.phase == .tool)
        state.apply(["type":"host_power", "seq":3, "sleeping":true])
        state.apply(["type":"reasoning_delta", "seq":4, "text":"late delta"])
        #expect(state.phase == .sleeping)
        state = try JSONDecoder().decode(AgentPanelActivity.self, from: JSONEncoder().encode(state))
        #expect(state.phase == .sleeping && state.hostSleeping == true)
        state.apply(["type":"host_power", "seq":5, "sleeping":false])
        state.apply(["type":"approval_required", "seq":6])
        #expect(state.phase == .approval)
        state.apply(["type":"turn_metrics", "seq":7, "phase_ms":["model":1000, "sleep":10000, "approval":2000]])
        #expect(state.timingLabel?.contains("Sleep 10.0 sec") == true)
        state.apply(["type":"turn_completed", "seq":8])
        state.apply(["type":"host_power", "seq":9, "sleeping":false])
        #expect(state.phase == nil && state.startedAt == nil)
        // A cached panel from before these optional fields still decodes.
        let legacy = Data(#"{"sequence":0,"turnSequence":0}"#.utf8)
        #expect(try JSONDecoder().decode(AgentPanelActivity.self, from: legacy).phase == nil)
    }
    @Test("输入栏按执行端能力统一控制切换时机，不依赖 Agent 名称")
    func composerSelections() throws {
        for agent in ["claude", "codex", "opencode", "texo-agent", "future-agent"] {
            let caps = AgentPanelCapabilities(session: ["agent": agent, "protocol_version":1,
                "capabilities":["model_select", "permission_mode", "model_select_next_turn", "effort_select_next_turn", "permission_mode_live"]])
            for control in AgentComposerControl.allCases {
                #expect(caps.canSelect(control, connected: true, ready: true, busy: true))
                #expect(!caps.canSelect(control, connected: false, ready: true, busy: false))
                #expect(!caps.canSelect(control, connected: true, ready: false, busy: false))
                #expect(!caps.canSelect(control, connected: true, ready: true, busy: false, configuring: true))
            }
            #expect(caps.timing(for: .model) == .nextTurn)
            #expect(caps.timing(for: .permission) == .live)
            #expect(try JSONDecoder().decode(AgentPanelCapabilities.self, from: JSONEncoder().encode(caps)) == caps)
        }
        let old = AgentPanelCapabilities(["model_select", "permission_mode"])
        for control in AgentComposerControl.allCases {
            #expect(old.canSelect(control, connected: true, ready: true, busy: false))
            #expect(!old.canSelect(control, connected: true, ready: true, busy: true))
            #expect(!AgentPanelCapabilities().canSelect(control, connected: true, ready: true, busy: false))
        }
    }
    @Test("断网等待可回放，恢复后重试，停止后旧事件不能复活")
    func networkRecovery() throws {
        var state = AgentPanelActivity()
        state.apply(["type":"turn_started", "seq":1, "timestamp_ms":1000.0])
        state.apply(["type":"model_activity", "seq":2, "phase":"waiting_network", "attempt":1])
        #expect(state.phase == .waitingNetwork)
        #expect(state.label == "Waiting for the network. Will retry when connected…")
        state = try JSONDecoder().decode(AgentPanelActivity.self, from: JSONEncoder().encode(state))
        #expect(state.phase == .waitingNetwork && state.startedAt != nil)
        state.apply(["type":"model_activity", "seq":3, "phase":"retrying", "next_attempt":2])
        #expect(state.phase == .retrying)
        state.apply(["type":"turn_cancelled", "seq":5])
        state.apply(["type":"model_activity", "seq":4, "phase":"waiting_network"])
        #expect(state.phase == nil && state.startedAt == nil)
    }
    @Test("新 adapter 只声明能力，UI 不推测厂商能力")
    func capabilities() throws {
        for agent in ["claude", "codex", "opencode", "texo-agent", "future-agent"] {
            let cap = AgentPanelCapabilities(session: ["protocol_version":1, "agent":agent,
                "capabilities":["reasoning", "files", "unknown_feature"],
                "limits":["attachment_bytes":100, "attachments_total_bytes":200]])
            #expect(cap.supports(.reasoning) && cap.supports(.files))
            #expect(!cap.supports(.images) && !cap.supports(.diagnosticExport) && !cap.supports(.usage))
            #expect(cap.attachmentBytes == 100 && cap.attachmentsTotalBytes == 200)
            #expect(try JSONDecoder().decode(AgentPanelCapabilities.self, from: JSONEncoder().encode(cap)) == cap)
        }
        let old = AgentPanelCapabilities(session: ["agent":"texo-agent", "capabilities":["files"]])
        #expect(old.supports(.diagnosticExport, edition: .internal) && old.attachmentBytes == 6 * 1024 * 1024)
    }
    @Test("相同事件走相同状态机，回放不能复活已停止的轮次")
    func activity() throws {
        for end in ["turn_completed", "turn_failed", "turn_cancelled", "session_started"] {
            var state = AgentPanelActivity()
            state.apply(["type":"turn_started", "seq":1, "timestamp_ms":1000.0])
            state.apply(["type":"reasoning_delta", "seq":2, "text":"thinking"])
            #expect(state.phase == .reasoning && state.startedAt == Date(timeIntervalSince1970: 1))
            state.apply(["type":"model_activity", "seq":3, "phase":"retrying", "next_attempt":2])
            #expect(state.label.contains("attempt 2"))
            state = try JSONDecoder().decode(AgentPanelActivity.self, from: JSONEncoder().encode(state))
            state.apply(["type":end, "seq":5])
            state.apply(["type":"model_activity", "seq":4, "phase":"waiting"])
            state.apply(["type":"turn_started", "seq":1, "timestamp_ms":1000.0])
            #expect(state.phase == nil && state.startedAt == nil)
            state.apply(["type":"turn_started", "seq":6])
            #expect(state.phase == .waiting && state.startedAt == nil)
            state.apply(["type":"assistant_delta", "seq":7, "text":""])
            #expect(state.phase == .waiting)
            state.apply(["type":"assistant_delta", "seq":8, "text":"hello"])
            #expect(state.phase == .responding)
        }
    }
    @Test("后台任务跨轮次显示，清除和乱序回放不会错误恢复")
    func backgroundActivity() throws {
        var state = AgentPanelActivity()
        #expect(state.liveLabel == "In progress…")
        state.apply(["type":"turn_started", "seq":1, "timestamp_ms":1000.0])
        #expect(state.liveLabel == "Waiting for the model…")
        state.apply(["type":"turn_completed", "seq":2, "background":true])
        #expect(state.hasBackgroundActivity && state.label == "Background task running…" && state.startedAt == nil)
        #expect(state.liveLabel == "Background task running…")
        state = try JSONDecoder().decode(AgentPanelActivity.self, from: JSONEncoder().encode(state))
        #expect(state.hasBackgroundActivity && state.liveLabel == "Background task running…")
        state.apply(["type":"background_cleared", "seq":4])
        state.apply(["type":"turn_started", "seq":3, "timestamp_ms":3000.0])
        #expect(!state.hasBackgroundActivity && state.phase == nil && state.startedAt == nil)
        state.apply(["type":"turn_completed", "seq":5, "background":true])
        state.apply(["type":"turn_started", "seq":6])
        #expect(!state.hasBackgroundActivity && state.phase == .waiting)
        state.apply(["type":"turn_completed", "seq":7])
        #expect(!state.hasBackgroundActivity)
        state.apply(["type":"background_started", "seq":8])
        #expect(state.hasBackgroundActivity && state.liveLabel == "Background task running…" && state.startedAt == nil)
        state.apply(["type":"background_cleared", "seq":9])
        #expect(!state.hasBackgroundActivity && state.phase == nil)
    }

    @Test("快照中的未完成思考保留活动状态，历史全文不会覆盖当前阶段")
    func snapshot() {
        var state = AgentPanelActivity()
        state.apply(["type":"reasoning_message", "seq":10, "text":"thinking", "streaming":true])
        state.apply(["type":"turn_started", "seq":5, "timestamp_ms":1000.0])
        #expect(state.phase == .reasoning && state.startedAt != nil)
        state.apply(["type":"protocol_error", "seq":11, "message":"unknown replay"])
        #expect(state.phase == .reasoning && state.startedAt != nil)
        state.apply(["type":"model_activity", "seq":11, "phase":"tool_arguments"])
        state.apply(["type":"reasoning_message", "seq":12, "text":"finished"])
        #expect(state.phase == .toolArguments)
    }

    @Test("斜杠命令解析去重、清理斜杠前缀并支持缓存编码")
    func slashCommands() throws {
        let raw: [[String: Any]] = [
            ["name": "/compact", "description": "压缩上下文", "argument_hint": "[instructions]"],
            ["name": "compact", "description": "重复项应去重"],
            ["name": "review", "description": "代码审查", "argumentHint": "<pr>"],
            ["name": " / ", "description": "空名字跳过"]
        ]
        let parsed = AgentSlashCommand.parse(raw)
        #expect(parsed.count == 2)
        #expect(parsed[0] == AgentSlashCommand(name: "compact", description: "压缩上下文", argumentHint: "[instructions]"))
        #expect(parsed[1] == AgentSlashCommand(name: "review", description: "代码审查", argumentHint: "<pr>"))
        let restored = try JSONDecoder().decode([AgentSlashCommand].self, from: JSONEncoder().encode(parsed))
        #expect(restored == parsed)
    }
}
