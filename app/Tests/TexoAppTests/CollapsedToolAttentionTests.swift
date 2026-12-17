import AppKit
import Testing
@testable import TexoApp

@MainActor
struct CollapsedToolAttentionTests {
    @Test func textKitShowsRawArgumentsBeforeOutputArrives() {
        let text = NSTextView(usingTextLayoutManager: true)
        let keeper = TranscriptTextView.Keeper()
        keeper.text = text
        defer { keeper.stop() }
        let name = "mcp__drive__list_files"
        let arguments = #"{"path":"/docs"}"#
        let message = AgentStreamMessage(id: 1, role: .tool, text: "",
                                         tool: .init(name: name, summary: "列文件", phase: .running,
                                                     rawArguments: arguments))
        for open in [false, true, false] {
            keeper.apply(rows: [.tools([message])], revision: 1, expanded: .init(groups: [1: true], tools: [1: open]),
                         bodySize: 14, foreground: .textColor)
            #expect(text.string.contains(name + "\n\n" + arguments) == open)
        }
    }

    @Test func textKitRefreshesHighestSignalWhenOnlyToolPhaseChanges() {
        let text = NSTextView(usingTextLayoutManager: true)
        let keeper = TranscriptTextView.Keeper()
        keeper.text = text
        defer { keeper.stop() }

        func render(_ phase: AgentStreamMessage.ToolCall.Phase, open: Bool = false) {
            let tools: [AgentStreamMessage] = [
                .init(id: 1, role: .tool, text: "", tool: .init(name: "request_user_input", summary: "", phase: phase)),
                .init(id: 2, role: .tool, text: "", tool: .init(name: "Read", summary: "", phase: .denied)),
                .init(id: 3, role: .tool, text: "", tool: .init(name: "Read", summary: "", phase: .running))
            ]
            keeper.apply(rows: [.tools(tools)], revision: 1, expanded: .init(groups: [1: open]),
                         bodySize: 14, foreground: .textColor)
        }
        render(.waitingApproval)
        #expect(text.string.contains("Questions: 1"))
        render(.denied)
        #expect(text.string.contains("2 failed"))
        render(.waitingApproval, open: true)
        #expect(!text.string.contains("Questions: 1"))
        #expect(text.string.contains("Question · "))
    }
}
