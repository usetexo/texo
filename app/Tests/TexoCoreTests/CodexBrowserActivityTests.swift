import Foundation
import Testing
@testable import TexoCore

@Suite("Codex 浏览器活动")
struct CodexBrowserActivityTests {
    @Test("各端共用的 ::browser-complete 样例与误识别边界")
    func sharedCases() throws {
        struct Case: Decodable { let name: String; let text: String; let title: String? }
        let path = TestSources.directory.appendingPathComponent("Fixtures/CodexBrowserActivity/cases.json")
        for item in try JSONDecoder().decode([Case].self, from: Data(contentsOf: path)) {
            #expect(CodexBrowserActivity.title(item.text) == item.title, "\(item.name)")
            if item.title != nil { #expect(CodexBrowserActivity.mayBeDirective(item.text), "\(item.name)") }
        }
        #expect(!CodexBrowserActivity.mayBeDirective("我先在浏览器里打开编辑器。"))
        #expect(!CodexBrowserActivity.mayBeDirective("`::browser-complete{title=\"x\"}`"))
    }

    @Test("commentary 或旧版无 phase 的 Codex 记录才算")
    func commentaryAndLegacyCodexOnly() {
        let raw = #"::browser-complete{title="Opened symbol management editor"}"#
        let legacy = #"::browser-complete{title="Located remote Claude session"}"#
        #expect(CodexBrowserActivity.title(event: ["phase": "commentary", "text": raw], agent: "codex") == "Opened symbol management editor")
        #expect(CodexBrowserActivity.title(event: ["type": "assistant_message", "item": "msg_1", "text": legacy], agent: "codex")
            == "Located remote Claude session")
        #expect(CodexBrowserActivity.title(event: ["phase": "final_answer", "text": raw], agent: "codex") == nil)
        #expect(CodexBrowserActivity.title(event: ["text": legacy], agent: "claude") == nil)
        #expect(CodexBrowserActivity.title(event: ["text": legacy], agent: nil) == nil)
        #expect(CodexBrowserActivity.title(event: ["text": "`\(legacy)`"], agent: "codex") == nil)
        #expect(CodexBrowserActivity.title(event: ["text": "```\n\(legacy)\n```"], agent: "codex") == nil)
        #expect(CodexBrowserActivity.title(event: ["phase": "commentary", "streaming": true, "text": raw], agent: "codex") == nil)
        #expect(CodexBrowserActivity.title(event: ["phase": "commentary", "text": raw], agent: "claude") == nil)
        #expect(CodexBrowserActivity.title(text: raw, phase: "commentary", agent: "claude") == nil)
        #expect(CodexBrowserActivity.title(event: ["phase": "commentary", "text": raw], agent: nil) == nil)
        #expect(CodexBrowserActivity.title(event: ["phase": "commentary", "text": raw], agent: "") == nil)
    }
}
