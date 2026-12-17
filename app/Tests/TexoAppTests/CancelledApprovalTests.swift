import Foundation
import Testing
@testable import TexoApp

@MainActor
struct CancelledApprovalTests {
    @Test func approvalJoinsRawInputOnlyToItsOwnCall() {
        let request = #"{"seq":1,"type":"tool_requested","call_id":"c","name":"mcp__drive__list","arguments":{"folder":7}}"#
        let approval = #"{"seq":3,"type":"approval_required","call_id":"c","approval_id":"a","name":"mcp__drive__list","summary":"读取目录"}"#
        let unrelated = #"{"seq":2,"type":"tool_requested","call_id":"d","name":"mcp__drive__list","arguments":{"folder":9}}"#
        for events in [[request, unrelated, approval], [approval, unrelated, request]] {
            let model = AgentStreamModel(probeSessionID: "args")
            defer { model.detach() }
            for event in events { model.ingestForProbe(event) }
            #expect(model.pendingApproval?.rawInput == #"{"folder":7}"#)
        }
    }

    @Test func cancelledTurnSettlesApprovalRowsAndKeepsQuestionTools() throws {
        let model = AgentStreamModel(probeSessionID: "cancelled-approval")
        defer { model.detach() }
        func feed(_ event: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: event)
            model.ingestForProbe(String(decoding: data, as: UTF8.self))
        }
        try feed(["seq": 1, "type": "approval_skipped", "call_id": "approved", "name": "shell"])
        try feed(["seq": 2, "type": "approval_required", "call_id": "pending", "approval_id": "a", "name": "Bash"])
        try feed(["seq": 3, "type": "tool_started", "call_id": "question", "name": "request_user_input"])
        func phases() -> [AgentStreamMessage.ToolCall.Phase] { model.messages.compactMap { $0.tool?.phase } }
        #expect(phases() == [.approvedSession, .waitingApproval, .running])
        try feed(["seq": 4, "type": "turn_cancelled"])
        #expect(model.pendingApproval == nil)
        #expect(phases() == [.interrupted, .interrupted, .running])
    }
}
