import Foundation
import Testing
@testable import TexoCore

@Suite("Antigravity subagent transcript parser")
struct AntigravitySubagentTranscriptTests {
    @Test func parsesSystemPromptPlannerThinkingToolsAndMedia() {
        let jsonl = """
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-11-28T10:00:00Z","content":"Header\\n\\n<SYSTEM_MESSAGE>\\n[Message] timestamp=2026-11-28T10:00:00Z sender=parent-1 priority=HIGH content=Inspect Tree.swift and summarize.\\n</SYSTEM_MESSAGE>"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4","output_tokens":320,"thinking":"Let me read Tree.swift first.","tool_calls":[{"name":"read_file","args":{"Path":"\\"/repo/Tree.swift\\""}}]}
        {"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","content":"Read 650 lines.","media":[{"mime_type":"image/png","uri":"file:///tmp/shot.png"}]}
        {"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4","content":"Done! Tree.swift handles rows cleanly."}
        """
        let transcript = AntigravitySubagentTranscript.parse(jsonl: jsonl)
        #expect(!transcript.truncated)
        #expect(transcript.entries.count == 4)

        #expect(transcript.entries[0].role == .prompt)
        #expect(transcript.entries[0].content == "Inspect Tree.swift and summarize.")

        #expect(transcript.entries[1].role == .assistant)
        #expect(transcript.entries[1].thinking == "Let me read Tree.swift first.")
        #expect(transcript.entries[1].toolCalls.count == 1)
        #expect(transcript.entries[1].toolCalls[0].name == "read_file")
        #expect(transcript.entries[1].toolCalls[0].summary == "/repo/Tree.swift")
        #expect(transcript.entries[1].outputTokens == 320)

        #expect(transcript.entries[2].role == .toolOutput)
        #expect(transcript.entries[2].content == "Read 650 lines.")
        #expect(transcript.entries[2].media.count == 1)
        #expect(transcript.entries[2].media[0].mimeType == "image/png")

        #expect(transcript.entries[3].role == .assistant)
        #expect(transcript.entries[3].content == "Done! Tree.swift handles rows cleanly.")
    }

    @Test func rejectsUnsafeConversationIDs() {
        #expect(AntigravitySubagentTranscript.validConversationID("13b31085-18bb-4216-b62d-6ab28ce0dfda"))
        #expect(!AntigravitySubagentTranscript.validConversationID(""))
        #expect(!AntigravitySubagentTranscript.validConversationID("../secret"))
        #expect(!AntigravitySubagentTranscript.validConversationID("a/b"))
        #expect(!AntigravitySubagentTranscript.validConversationID("a\\b"))
    }

    @Test func loadsAndTailsTranscriptFromDisk() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ag-subagent-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let convID = "conv-tail-1"
        let logDir = tmp
            .appendingPathComponent(convID, isDirectory: true)
            .appendingPathComponent(".system_generated", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let lines = (0..<20).map { idx in
            "{\"step_index\":\(idx),\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"content\":\"Step \(idx) \(String(repeating: "x", count: 40))\"}"
        }.joined(separator: "\n") + "\n"
        try lines.write(to: logDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let full = try #require(AntigravitySubagentTranscript.load(conversationID: convID, brainRoot: tmp))
        #expect(!full.truncated)
        #expect(full.entries.count == 20)

        let tailed = try #require(AntigravitySubagentTranscript.load(conversationID: convID, brainRoot: tmp, maxBytes: 400))
        #expect(tailed.truncated)
        #expect(tailed.entries.count < 20)
        #expect(tailed.entries.last?.id == 19)
    }
}
