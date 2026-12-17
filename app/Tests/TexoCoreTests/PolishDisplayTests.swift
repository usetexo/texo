import Testing
@testable import TexoCore

struct PolishDisplayTests {
    @Test func externalToolSummaryRetainsArgumentsAndService() {
        let tool = "mcp__google_drive__list_files"
        let title = "Google Drive · List Files"
        #expect(ToolDisplayName.title(tool) == title)
        #expect(ToolDisplayName.summary(tool + ": a_b", name: tool) == title + ": a_b")
        #expect(ToolDisplayName.summary("", name: tool) == title)
        #expect(ToolDisplayName.summary("调用 " + tool, name: "外部工具") == "调用 " + title)
        #expect(ToolDisplayName.title("mcp__codex_apps__API__list.files") == "Codex Apps · API · List Files")
        #expect(ToolDisplayName.title("mcp__") == "External tool")
    }

    @Test func unknownProtocolValuesUseDisplayFallbacks() {
        #expect(DesignTokens.State.paused.label(for: "future_state") == "Unknown status")
        #expect(FleetDisplayLabels.reason("quota_hard_stop") == "Quota hard limit reached")
        #expect(FleetDisplayLabels.reason("future_reason") == "Routing reason unconfirmed")
    }
}
