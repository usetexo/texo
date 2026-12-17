import Foundation
import Testing
@testable import TexoCore

struct ShellCommandTests {
    private func session(_ commands: [[String: Any]]? = nil) throws -> Session {
        var body: [String: Any] = ["id": "shell1", "title": "shell", "kind": "terminal", "command": [],
                                   "cwd": "/work", "state": "idle", "liveness": "restorable"]
        body["shell_commands"] = commands
        return try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: body))
    }

    @Test func oldSessionsHaveNoInventedCommand() throws {
        #expect(try session().shellCommands.isEmpty)
    }

    @Test func sourceTextDirectoryAndTimeSurviveSessionRoundTrip() throws {
        let source = "MODE=dev python run.py --name 'two words' | tee out.log\nprintf '%s\\n' done"
        let original = try session([["command": source, "cwd": "/work/with spaces", "started_at": 123]])
        #expect(original.shellCommands == [.init(command: source, cwd: "/work/with spaces", startedAt: 123)])
        let back = try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: original.brokerObject))
        #expect(back.shellCommands == original.shellCommands)
        var cache = RemoteSessionCache()
        let remote = original.tagged(origin: .init(name: "remote", socket: "/tmp/remote.sock"))
        cache.replace(remote: "remote", sessions: [remote])
        #expect(cache.sessions.first?.shellCommands == original.shellCommands)
    }

    @Test func historyProjectionIsBounded() throws {
        let body = (0..<30).map { ["command": "echo \($0)", "cwd": "/work", "started_at": $0] as [String: Any] }
        let decoded = try session(body)
        #expect(decoded.shellCommands.count == 10)
        #expect(decoded.shellCommands.first?.command == "echo 0")
    }

    @Test func fillPreservesMultilineWithoutAddingEnterAndRejectsTerminalControls() throws {
        let source = "echo '中文'; printf '%s\\n' done\ncat <<'EOF'\ntext\nEOF"
        let record = ShellCommand(command: source, cwd: "/work", startedAt: 1)
        #expect(String(data: try #require(record.pasteRequestBytes), encoding: .utf8) == source)
        for control in ["\u{0}", "\u{1b}[201~", "\r", "\u{7}", "\u{7f}"] {
            #expect(ShellCommand(command: "echo a" + control, cwd: "/work", startedAt: 1).pasteRequestBytes == nil)
        }
    }

    @Test func shellLaunchProvenanceDoesNotDependOnLastForegroundAgent() throws {
        var original = try session()
        #expect(original.launchedInteractiveShell)
        original = try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: [
            "id": "shell1", "title": "shell", "kind": "terminal", "command": ["bash", "--login", "-i"],
            "cwd": "/work", "state": "idle", "foreground": "bash", "liveness": "restorable",
            "agent": ["tool": "claude", "id": "old", "cwd": "/work"]]))
        #expect(original.launchedInteractiveShell)
        #expect(original.isAgentSession)
        let script = try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: [
            "id": "script", "title": "script", "kind": "terminal", "command": ["bash", "work.sh"],
            "cwd": "/work", "state": "idle", "liveness": "restorable"]))
        #expect(!script.launchedInteractiveShell)
    }

}
