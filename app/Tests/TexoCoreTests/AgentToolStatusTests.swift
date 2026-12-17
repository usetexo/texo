import Foundation
import Testing

@testable import TexoCore

@Suite("Agent 命令行：读报告、判横幅")
struct AgentToolStatusTests {
    @Test("创建前识别四家面板和 TUI，裸终端不拦")
    func creationRequirements() {
        #expect(BrokerRequest.createSession(command: ["agy"], cwd: "/", title: nil).agentToolToInstall == "antigravity")
        for tool in AgentToolStatus.panelTools {
            let panel = BrokerRequest.createSession(command: ["/root/.texo/bin/texo", "\(tool)-app", "--fork-from", "abc"],
                                                   cwd: "/root/project", title: nil, stream: true)
            #expect(panel.agentToolToInstall == tool)
            let binary = tool == "minimax" ? "mcode" : tool
            let tui = BrokerRequest.createSession(command: ["/usr/local/bin/\(binary)"], cwd: "/", title: nil)
            #expect(tui.agentToolToInstall == tool)
        }
        #expect(BrokerRequest.createSession(command: ["/x/texo", "minimax-tui"], cwd: "/", title: nil).agentToolToInstall == "minimax")
        #expect(BrokerRequest.createSession(command: ["minimax"], cwd: "/", title: nil).agentToolToInstall == nil)
        #expect(BrokerRequest.createSession(command: ["/x/texo", "deepseek-tui"], cwd: "/", title: nil).agentToolToInstall == "deepseek-tui")
        #expect(BrokerRequest.createSession(command: [], cwd: "/", title: nil).agentToolToInstall == nil)
        #expect(BrokerRequest.createSession(command: ["/x/texo", "claude-tmux-app"], cwd: "/", title: nil, stream: true).agentToolToInstall == "claude")
        #expect(BrokerRequest.createWebSession(url: "https://example.com", title: nil, parent: nil, profile: nil).agentToolToInstall == nil)
    }

    private let report = #"""
    {"tools":[
     {"id":"claude","name":"Claude Code","installed":true,"path":"/opt/homebrew/bin/claude","on_path":true,
      "version":"2.1.280","method":"homebrew-cask","method_label":"Homebrew cask claude-code@latest",
      "latest":"2.1.281","update_available":true,"upgrade_command":"brew upgrade --cask claude-code@latest",
      "install_command":"curl -fsSL https://claude.ai/install.sh | bash"},
     {"id":"codex","name":"Codex","installed":true,"path":"/Users/u/.local/bin/codex","on_path":false,
      "version":"0.156.1","method":"native","method_label":"官方安装包","latest_error":"连不上 https://api.github.com/…",
      "update_available":false,"upgrade_command":"'/Users/u/.local/bin/codex' update",
      "install_command":"curl -fsSL https://chatgpt.com/codex/install.sh | CODEX_NON_INTERACTIVE=1 sh"},
     {"id":"opencode","name":"OpenCode","installed":false,"on_path":false,"update_available":false,
      "install_command":"curl -fsSL https://opencode.ai/install | bash"}
    ]}
    """#

    @Test("蛇形字段名解得开，没给的字段是 nil")
    func decodes() throws {
        let tools = try AgentToolStatus.decodeReport(Data(report.utf8))
        #expect(tools.map(\.id) == ["claude", "codex", "opencode"])
        #expect(tools[0].methodLabel == "Homebrew cask claude-code@latest")
        #expect(tools[0].upgradeCommand == "brew upgrade --cask claude-code@latest")
        #expect(tools[1].onPath == false)
        #expect(tools[1].latest == nil && tools[1].latestError != nil)
        #expect(tools[2].installed == false && tools[2].version == nil)
        #expect(tools[0].authMode == nil)

        let withAuth = #"{"tools":[{"id":"claude","name":"Claude Code","installed":true,"on_path":true,"update_available":false,"install_command":"x","auth_mode":"oauth"}]}"#
        let decodedAuth = try AgentToolStatus.decodeReport(Data(withAuth.utf8))
        #expect(decodedAuth.first?.authMode == "oauth")
        #expect(ClaudeAuthMode.resolved(reported: decodedAuth.first?.authMode) == .oauth)
    }

    @Test("横幅：没装的一直亮；有新版的亮，× 掉的那一版不亮，再出新版又亮")
    func notices() throws {
        let tools = try AgentToolStatus.decodeReport(Data(report.utf8))
        #expect(tools[0].notice(dismissed: nil) == .update(from: "2.1.280", to: "2.1.281"))
        #expect(tools[0].notice(dismissed: "2.1.281") == nil)
        #expect(tools[0].notice(dismissed: "2.1.279") == .update(from: "2.1.280", to: "2.1.281"))
        #expect(tools[1].notice(dismissed: nil) == nil)
        #expect(tools[2].notice(dismissed: nil) == .missing)
        #expect(tools[2].notice(dismissed: "anything") == .missing)
    }

    @Test("各家本机和远端面板都识别；远端不能用本机状态")
    func localAgentTool() {
        func session(_ command: [String], origin: RemoteOrigin? = nil) -> Session {
            let o: [String: Any] = [
                "id": "aaaaaa", "title": "t", "state": "idle", "liveness": "restorable",
                "created_at": 0, "kind": "agent_stream", "command": command, "cwd": "/",
            ]
            let data = try! JSONSerialization.data(withJSONObject: o)
            let s = try! JSONDecoder().decode(Session.self, from: data)
            return origin.map { s.tagged(origin: $0) } ?? s
        }
        #expect(session(["/Applications/Texo.app/Contents/MacOS/texo", "claude-app"]).localAgentTool == "claude")
        #expect(session(["/x/texo", "claude-tmux-app"]).localAgentTool == "claude")
        #expect(session(["/x/texo", "claude-tmux-app"]).canFork)
        #expect(session(["/x/texo", "codex-app"]).localAgentTool == "codex")
        #expect(session(["/x/texo", "opencode-app"]).localAgentTool == "opencode")
        #expect(session(["/x/texo", "kimi-app"]).localAgentTool == "kimi")
        #expect(session(["/x/texo", "minimax-app"]).localAgentTool == "minimax")
        #expect(session(["/x/texo", "minimax-app"]).canFork)
        #expect(session(["/root/.texo/bin/texo", "claude-app"], origin: RemoteOrigin(name: "build-host-alt", socket: "/tmp/r"))
            .localAgentTool == nil)
        #expect(BrokerRequest.createSession(command: ["agy"], cwd: "/", title: nil).agentToolToInstall == "antigravity")
        for tool in AgentToolStatus.panelTools {
            #expect(session(["/x/texo", "\(tool)-app"]).agentTool == tool)
            #expect(session(["/root/.texo/bin/texo", "\(tool)-app"],
                            origin: RemoteOrigin(name: "uwadev", socket: "/tmp/r")).agentTool == tool)
        }
    }
}
