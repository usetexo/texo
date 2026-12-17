import Foundation
import Testing
@testable import TexoApp

@MainActor
struct ApprovalOnlyRowTests {
    private func feed(_ model: AgentStreamModel, _ event: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: event)
        model.ingestForProbe(String(decoding: data, as: UTF8.self))
    }
    private func phases(_ model: AgentStreamModel) -> [AgentStreamMessage.ToolCall.Phase] {
        model.messages.compactMap { $0.tool?.phase }
    }

    @Test func approvedPermissionWithoutARealToolRowLeavesNoWaitingRow() throws {
        let model = AgentStreamModel(probeSessionID: "approval-only-allow")
        defer { model.detach() }
        try feed(model, ["seq": 1, "type": "approval_required", "approval_id": "minimax-perm-1",
                         "call_id": "perm-1", "name": "bash", "summary": "deploy.sh"])
        #expect(phases(model) == [.waitingApproval])
        #expect(model.pendingApproval?.id == "minimax-perm-1")
        try feed(model, ["seq": 2, "type": "approval_resolved", "approval_id": "minimax-perm-1",
                         "call_id": "perm-1", "name": "bash", "decision": "allow_once"])
        #expect(model.pendingApproval == nil)
        #expect(phases(model).isEmpty, "批准落定后撤掉只由批准撑起来的那行")
    }

    @Test func approvedPermissionKeepsTheRealToolRow() throws {
        let model = AgentStreamModel(probeSessionID: "approval-real-row")
        defer { model.detach() }
        try feed(model, ["seq": 1, "type": "tool_requested", "call_id": "call-1", "name": "bash", "summary": "deploy.sh"])
        try feed(model, ["seq": 2, "type": "approval_required", "approval_id": "a", "call_id": "call-1", "name": "bash"])
        try feed(model, ["seq": 3, "type": "approval_resolved", "approval_id": "a", "call_id": "call-1", "decision": "allow_once"])
        try feed(model, ["seq": 4, "type": "tool_started", "call_id": "call-1", "name": "bash"])
        try feed(model, ["seq": 5, "type": "tool_completed", "call_id": "call-1", "name": "bash", "success": true])
        #expect(phases(model) == [.done(success: true)])
    }

    @Test func realToolEventsClaimAnApprovalOnlyRow() throws {
        let model = AgentStreamModel(probeSessionID: "approval-claimed")
        defer { model.detach() }
        try feed(model, ["seq": 1, "type": "approval_required", "approval_id": "a", "call_id": "perm-1", "name": "bash"])
        try feed(model, ["seq": 2, "type": "tool_started", "call_id": "perm-1", "name": "bash"])
        try feed(model, ["seq": 3, "type": "approval_resolved", "approval_id": "a", "call_id": "perm-1", "decision": "allow_once"])
        #expect(phases(model) == [.running], "真实工具事件认领之后，批准不再撤它")
    }

    @Test func deniedPermissionOnlySettlesARowThatExists() throws {
        let model = AgentStreamModel(probeSessionID: "approval-deny")
        defer { model.detach() }
        try feed(model, ["seq": 1, "type": "approval_required", "approval_id": "a", "call_id": "perm-1", "name": "bash"])
        try feed(model, ["seq": 2, "type": "approval_resolved", "approval_id": "a", "call_id": "perm-1", "decision": "deny"])
        #expect(phases(model) == [.denied])
        try feed(model, ["seq": 3, "type": "approval_resolved", "approval_id": "b", "call_id": "perm-2", "decision": "deny"])
        #expect(phases(model) == [.denied], "认不出的调用不新建行")
    }

    @Test func questionnairesNeverCreateOrReviveToolRows() throws {
        let model = AgentStreamModel(probeSessionID: "questionnaire-rows")
        defer { model.detach() }
        try feed(model, ["seq": 1, "type": "tool_requested", "call_id": "call-1", "name": "bash", "summary": "ls"])
        try feed(model, ["seq": 2, "type": "tool_completed", "call_id": "call-1", "name": "bash", "success": true])
        try feed(model, ["seq": 3, "type": "user_input_required", "request_id": "minimax-elicitation-el-1",
                         "source": "minimax",
                         "questions": [["id": "q1_site", "header": "问题", "question": "发布到哪里？",
                                        "options": [["id": "example-service", "label": "example-service.net", "description": ""]],
                                        "multi_select": false]]])
        #expect(model.pendingUserInput?.id == "minimax-elicitation-el-1")
        #expect(phases(model) == [.done(success: true)], "问卷不新建行，也不把跑完的行拉回等待")
        try feed(model, ["seq": 4, "type": "user_input_resolved", "request_id": "minimax-elicitation-el-1",
                         "cancelled": true])
        #expect(model.pendingUserInput == nil)
        #expect(phases(model) == [.done(success: true)])
    }
}
