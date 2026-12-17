import Foundation
import Testing
@testable import TexoCore

@Suite("Claude 终端子任务进度")
struct ClaudeTerminalActivityTests {
    @Test("真实进度格式与不应转换的正文")
    func frames() throws {
        struct Case: Decodable { let name: String; let text: String; let activity: Bool }
        let path = TestSources.directory.appendingPathComponent("Fixtures/ClaudeTerminalActivity/cases.json")
        for item in try JSONDecoder().decode([Case].self, from: Data(contentsOf: path)) {
            #expect(ClaudeTerminalActivity.matches(item.text) == item.activity, "\(item.name)")
        }
    }

    @Test("最新进度合并到同一子任务，停止不冒充成功")
    func updates() throws {
        let first = try #require(ClaudeTerminalActivity.parse("main\n◯ code-review  Reading src/query.py 45s · ↓ 63.4k tokens"))
        let latest = try #require(ClaudeTerminalActivity.parse("main\n◯ code-review  Checking requirements.txt 1m 15s · ↓ 66.8k tokens"))
        #expect(latest.name == "code-review" && latest.detail == "Checking requirements.txt")
        #expect(latest.elapsed == "1m 15s" && latest.tokens == "66.8k")
        let native = try #require(AgentSubtasks(event: ["type":"subagent_progress", "parent_call":"parent", "index":0, "task":"code-review", "progress":"Checking query.py"], sequence: 3))
        #expect(native.tasks[0].status == .running && native.tasks[0].result == "Checking query.py")
        var batch = AgentSubtasks(terminalProgress: first, sequence: 10)
        batch.merge(.init(terminalProgress: latest, sequence: 20))
        batch.merge(.init(terminalProgress: first, sequence: 11))
        #expect(batch.tasks.count == 1 && batch.tasks[0].status == .running)
        #expect(batch.tasks[0].result.contains("Checking requirements.txt") && batch.tasks[0].result.contains("66.8k"))
        batch.settle(before: 21, as: .unavailable)
        #expect(batch.tasks[0].status == .unavailable)
        batch.merge(.init(terminalProgress: first, sequence: 12))
        #expect(batch.tasks[0].status == .unavailable)
    }

    @Test("浏览器未编号菜单保留权限说明，并逐步等待焦点")
    func browserSetup() throws {
        let directory = TestSources.directory.appendingPathComponent("Fixtures/ClaudeSetup")
        let screen = try String(contentsOf: directory.appendingPathComponent("browser-setup.txt"), encoding: .utf8)
        let initializing = try String(contentsOf: directory.appendingPathComponent("skill-initializing.txt"), encoding: .utf8)
        #expect(ClaudeTerminalActivity.initializing(initializing))
        #expect(!ClaudeTerminalActivity.initializing(initializing + screen))
        let menu = try #require(TerminalMenu.parse(screen))
        #expect(menu.browserSetup && menu.blockingSetup && menu.selected == 1)
        #expect(menu.options.map(\.label) == ["安装扩展", "暂不使用", "不再询问"])
        #expect(menu.prompt.contains("click buttons, and fill forms in your existing session"))
        var navigation = TerminalMenuNavigation(menu: menu, target: 0)
        #expect(navigation.next(menu: menu, requestID: "first") == .key("上一项（↑）", finished: false))
        #expect(navigation.next(menu: menu, requestID: "first") == .wait)
        let focused = screen.replacingOccurrences(of: "  ❯ Not now", with: "    Not now")
            .replacingOccurrences(of: "    Install extension", with: "  ❯ Install extension")
        let selected = try #require(TerminalMenu.parse(focused))
        #expect(selected.identity == menu.identity && selected.selected == 0)
        #expect(navigation.next(menu: selected, requestID: "focused") == .key("继续（Enter）", finished: true))
        #expect(TerminalMenu.parse(screen.replacingOccurrences(of: "Don't ask again", with: "Unknown action")) == nil)
        #expect(TerminalMenu.parse(screen + "\n────────────────────\n❯ hi\n────────────────────") == nil)
    }
}
