import Foundation
import Testing

@testable import TexoCore

struct SessionBrandTests {
    @Test("texo codex-app 的事件流会话认成 codex，ctx claude-app 认成 claude")
    func streamSessionsCarryTheirBrand() {
        let codex = session(kind: .agentStream(
            command: ["/Applications/Texo.app/Contents/MacOS/texo", "codex-app"], cwd: "/tmp", env: [], login: true
        ))
        #expect(codex.streamProgram == "codex")
        #expect(codex.brandProgram == "codex")
        let claude = session(kind: .agentStream(command: ["/home/me/.texo/bin/texo", "claude-app"], cwd: "/tmp", env: [], login: true))
        #expect(claude.streamProgram == "claude")
        #expect(claude.brandProgram == "claude")
        let opencode = session(kind: .agentStream(command: ["/x/texo", "opencode-app"], cwd: "/tmp", env: [], login: true))
        #expect(opencode.brandProgram == "opencode")
        let deepseek = session(kind: .agentStream(command: ["/x/texo", "deepseek-app"], cwd: "/tmp", env: [], login: true))
        #expect(deepseek.streamProgram == "deepseek")
        #expect(deepseek.brandProgram == "deepseek")
        let kimi = session(kind: .agentStream(command: ["/x/texo", "kimi-app"], cwd: "/tmp", env: [], login: true))
        #expect(kimi.streamProgram == "kimi")
        #expect(kimi.brandProgram == "kimi")
        #expect(kimi.isAgentSession && kimi.canFork)
        let grok = session(kind: .agentStream(command: ["/x/texo", "grok-app"], cwd: "/tmp", env: [], login: true))
        #expect(grok.streamProgram == "grok" && grok.brandProgram == "grok" && grok.canFork)
        let antigravity = session(kind: .agentStream(command: ["/x/texo", "antigravity-app"], cwd: "/tmp", env: [], login: true))
        #expect(antigravity.streamProgram == "antigravity" && antigravity.brandProgram == "antigravity")
        #expect(antigravity.isAgentSession && antigravity.canFork)
        for (raw, label) in [("kimi", "Kimi Code"), ("grok", "Grok Build"), ("minimax", "MiniMax Code"), ("deepseek-tui", "DeepSeek TUI")] {
            let parsed = AgentTool(parsing: raw)
            #expect(parsed.resumable && parsed.rawName == raw && parsed.label == label)
        }
        let agy = session(kind: .terminal(command: ["/h/.local/bin/agy"], cwd: "/tmp", env: [], login: true))
        #expect(agy.isAgentSession && agy.brandProgram == "antigravity")
        #expect(AgentTool(parsing: "antigravity").resumable)
        let terminal = session(kind: .terminal(command: ["opencode"], cwd: "/tmp", env: [], login: true))
        #expect(terminal.isAgentSession)
        #expect(terminal.brandProgram == "opencode")
        #expect(AgentTool(parsing: "opencode").resumable)
        #expect(AgentTool(parsing: "opencode").label == "OpenCode")
        let other = session(kind: .agentStream(command: ["claude", "-p"], cwd: "/tmp", env: [], login: false))
        #expect(other.streamProgram == nil && other.brandProgram == "")
    }

    @Test("自建的事件流 driver 按 agent 自己报的 tool 认品牌")
    func customDriverFallsBackToTheReportedTool() {
        let driver = session(
            kind: .agentStream(
                command: ["/w/.work-state/schedules/x/launcher.py", "--stdio"], cwd: "/w", env: [], login: true
            ),
            reportedAgent: "codex"
        )
        #expect(driver.streamProgram == nil)
        #expect(driver.agentReportedProgram == "codex")
        #expect(driver.brandProgram == "codex")
        let panel = session(
            kind: .agentStream(command: ["/x/texo", "claude-app"], cwd: "/w", env: [], login: true),
            reportedAgent: "codex"
        )
        #expect(panel.brandProgram == "claude")
        let tui = session(kind: .terminal(command: ["zsh"], cwd: "/w", env: [], login: true), reportedAgent: "codex")
        #expect(tui.brandProgram == "zsh")
    }

    @Test("终端会话的品牌判定不受影响")
    func terminalSessionsUnchanged() {
        let codex = session(kind: .terminal(command: ["codex"], cwd: "/tmp", env: [], login: false))
        #expect(codex.streamProgram == nil)
        #expect(codex.brandProgram == "codex")
    }

    @Test("独立 texo-agent 在本机和远端都识别为 texo agent，也能分叉")
    func independentCtxAgent() {
        for executable in ["texo-agent", "/home/me/.cargo/bin/texo-agent"] {
            let agent = session(kind: .agentStream(command: [executable, "--stdio"], cwd: "/tmp", env: [], login: true))
            #expect(agent.streamProgram == "texo-agent")
            #expect(agent.brandProgram == "texo-agent")
            #expect(agent.isAgentSession)
            #expect(agent.isCtxAgentPanel)
            #expect(agent.canFork)
        }
        #expect(session(kind: .agentStream(command: ["another-agent", "--stdio"], cwd: "/tmp", env: [], login: true)).streamProgram == nil)
        #expect(!session(kind: .agentStream(command: ["texo-agent", "--print"], cwd: "/tmp", env: [], login: true)).canFork)
    }

    @Test("支持分叉的原生面板：DeepSeek、终端、网页都不能")
    func onlyNativePanelsFork() {
        for sub in ["claude-app", "claude-tmux-app", "codex-app", "opencode-app", "kimi-app", "minimax-app", "antigravity-app", "grok-app"] {
            #expect(session(kind: .agentStream(command: ["/x/texo", sub], cwd: "/tmp", env: [], login: true)).canFork)
        }
        #expect(!session(kind: .agentStream(command: ["/x/texo", "deepseek-app"], cwd: "/tmp", env: [], login: true)).canFork)
        #expect(!session(kind: .terminal(command: ["claude"], cwd: "/tmp", env: [], login: true)).canFork)
        #expect(!session(kind: .web(url: "https://example.com", profile: nil)).canFork)
        #expect(!session(kind: .agentStream(command: ["claude", "-p"], cwd: "/tmp", env: [], login: false)).canFork)
    }

    @Test("bash tab 显示命令状态，完成命令不冒充会话退出")
    func shellTabStatus() {
        func shell(_ state: String = "idle", what: String? = nil, why: String? = nil, code: Int? = nil) -> Session {
            session(kind: .terminal(command: ["/bin/bash"], cwd: "/tmp", env: [], login: true),
                    state: state, what: what, why: why, code: code)
        }
        #expect(shell().shellStatusLabel == "Waiting for Input")
        #expect(shell("busy").shellStatusLabel == "Running")
        #expect(shell("busy", what: "make").shellStatusLabel == "make")
        #expect(shell("waiting", why: "确认").shellStatusLabel == "Waiting for input: 确认")
        #expect(!shell("waiting").wantsAttention)
        #expect(shell("exited", code: 0).shellStatusLabel == "Exited")
        #expect(shell("exited", code: 2).shellStatusLabel == "Exited (2)")
        #expect(!shell("exited", code: 2).wantsAttention)
        #expect(session(kind: .terminal(command: ["claude"], cwd: "/tmp", env: [], login: true)).shellStatusLabel == nil)
        #expect(session(kind: .web(url: "https://example.com", profile: nil)).shellStatusLabel == nil)
    }

    @Test("终端启动 Agent 在前台报版本号/解释器/shell 时仍按启动命令认品牌")
    func terminalAgentIgnoresVersionedOrRuntimeForeground() {
        let claudeWithHook = session(
            kind: .terminal(command: ["claude", "--dangerously-skip-permissions"], cwd: "/tmp", env: [], login: true),
            reportedAgent: "claude",
            foreground: "2.1.339"
        )
        #expect(claudeWithHook.brandProgram == "claude")
        #expect(claudeWithHook.isAgentSession)

        let claudeWithoutHook = session(
            kind: .terminal(command: ["claude", "--dangerously-skip-permissions"], cwd: "/tmp", env: [], login: true),
            foreground: "2.1.339"
        )
        #expect(claudeWithoutHook.brandProgram == "claude")
        #expect(claudeWithoutHook.isAgentSession)

        for (command, fg, expected) in [
            (["codex"], "node", "codex"),
            (["dsh-tui"], "node", "deepseek"),
            (["mcode"], "node", "minimax"),
            (["kimi"], "Python", "kimi"),
            (["agy"], "Electron", "antigravity"),
            (["opencode"], "bun", "opencode"),
            (["claude"], "zsh", "claude"),
            (["texo", "deepseek-tui"], "node", "deepseek"),
        ] {
            let s = session(kind: .terminal(command: command, cwd: "/tmp", env: [], login: true), foreground: fg)
            #expect(s.brandProgram == expected)
            #expect(s.isAgentSession)
        }
    }

    @Test("普通交互 shell 仅在前台确实是 Agent 时才识别为 Agent")
    func interactiveShellTracksForegroundAgent() {
        for command in [[], ["/bin/zsh", "-l"]] {
            for (fg, expected) in [
                ("claude", "claude"),
                ("codex", "codex"),
                ("mcode", "minimax"),
                ("dsh-tui", "deepseek"),
                ("agy", "antigravity"),
            ] {
                let active = session(kind: .terminal(command: command, cwd: "/tmp", env: [], login: true), foreground: fg)
                #expect(active.brandProgram == expected)
                #expect(active.isAgentSession)
            }
            for normal in ["zsh", "Python"] {
                let shell = session(kind: .terminal(command: command, cwd: "/tmp", env: [], login: true), foreground: normal)
                #expect(shell.brandProgram == normal)
                #expect(!shell.isAgentSession)
            }
        }
    }

    private func session(kind: SessionKind, reportedAgent: String? = nil, foreground: String? = nil, state: String = "idle", what: String? = nil, why: String? = nil, code: Int? = nil) -> Session {
        var o: [String: Any] = [
            "id": "aaaaaa", "title": "t", "state": state, "liveness": "restorable",
            "created_at": 0, "kind": kind.tag,
        ]
        o["what"] = what
        o["why"] = why
        o["code"] = code
        if let foreground {
            o["foreground"] = foreground
        }
        if let reportedAgent {
            o["agent"] = ["tool": reportedAgent, "id": "s-1", "cwd": "/w"]
        }
        switch kind {
        case let .terminal(command, cwd, _, _), let .agentStream(command, cwd, _, _):
            o["command"] = command
            o["cwd"] = cwd
        case let .web(url, _, _): o["url"] = url
        case let .file(path): o["path"] = path
        case let .page(page): o["page"] = page
        }
        let data = try! JSONSerialization.data(withJSONObject: o)
        return try! JSONDecoder().decode(Session.self, from: data)
    }
}
