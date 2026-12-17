import Foundation
import Testing
@testable import TexoCore

struct TerminalProgressTests {
    private func session(_ extra: [String: Any]) throws -> Session {
        var json: [String: Any] = ["id": "abc123", "title": "cargo", "created_at": 1,
                                   "command": ["zsh"], "cwd": "/tmp", "kind": "terminal",
                                   "state": "busy", "liveness": "restorable"]
        json.merge(extra) { _, new in new }
        return try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test("broker 发来的进度解得开，旧 broker 不发就是 nil")
    func decodes() throws {
        let running = try session(["progress": ["state": "normal", "percent": 42]])
        #expect(running.progress == TerminalProgress(phase: .normal, percent: 42))
        #expect(running.progress?.fraction == 0.42)
        #expect(try session([:]).progress == nil)
    }

    @Test("更新的 core 发来不认识的档位：当没有，整条会话照样解得开")
    func unknownPhaseDoesNotBreakTheSession() throws {
        let future = try session(["progress": ["state": "sparkling", "percent": 3]])
        #expect(future.progress == nil)
        #expect(future.title == "cargo")
    }

    @Test("说不出百分比就没有填充比例（画虚线），数字钳在 0–100")
    func fraction() {
        #expect(TerminalProgress(phase: .indeterminate, percent: 50).fraction == nil)
        #expect(TerminalProgress(phase: .error, percent: nil).fraction == nil)
        #expect(TerminalProgress(phase: .normal, percent: 250).percent == 100)
        #expect(TerminalProgress(phase: .paused, percent: -3).percent == 0)
    }

    @Test("颜色档位和那句话：推进中是运行中，出错是阻断，暂停是中性；措辞和 serve_view 一致")
    func toneAndSummary() {
        #expect(TerminalProgress(phase: .normal, percent: 42).tone == .running)
        #expect(TerminalProgress(phase: .indeterminate, percent: nil).tone == .running)
        #expect(TerminalProgress(phase: .error, percent: 7).tone == .blocked)
        #expect(TerminalProgress(phase: .paused, percent: nil).tone == .paused)
        #expect(TerminalProgress(phase: .normal, percent: 42).summary == "Progress 42%")
        #expect(TerminalProgress(phase: .indeterminate, percent: nil).summary == "In progress (percentage unavailable)")
        #expect(TerminalProgress(phase: .error, percent: 7).summary == "Error at 7%")
        #expect(TerminalProgress(phase: .error, percent: nil).summary == "Error")
        #expect(TerminalProgress(phase: .paused, percent: 70).summary == "Paused at 70%")
        #expect(TerminalProgress(phase: .paused, percent: nil).summary == "Paused")
    }
}
