import Foundation
import Testing

@testable import TexoCore

@Suite("看过了就别再喊")
struct AttentionTests {
    private func session(_ id: String, state: SessionState, foreground: String? = "claude") -> Session {
        Session(
            id: id,
            kind: .terminal(command: ["zsh"], cwd: "/tmp", env: [], login: false),
            title: id, renamed: false, contentTitle: nil,
            task: nil, foreground: foreground, state: state, liveness: .restorable,
            createdAt: 0, parent: nil, agent: nil
        )
    }

    @Test("普通 shell 即使有等待或退出状态也不提醒；进入 Agent TUI 后照常提醒",
          arguments: [SessionState.waiting(why: "查看结果"), .exited(code: -1)])
    func ordinaryShellDoesNotAskForAttention(state: SessionState) {
        let shell = session("s", state: state, foreground: "zsh")
        var attention = Attention()
        attention.observe(shell)
        attention.acknowledge(shell)
        #expect(!attention.wantsAttention(shell))
        #expect(attention.waitingSince(shell.id) == nil)
        #expect(!attention.hasSeen(shell.id))
        #expect(attention.wantsAttention(session("s", state: state)))
    }

    @Test("没点过之前，在等你的照常亮着")
    func untouchedSessionsStillWantAttention() {
        let a = Attention()
        #expect(a.wantsAttention(session("s", state: .waiting(why: "要批 Bash"))))
        #expect(a.wantsAttention(session("s", state: .exited(code: 1))))
        #expect(!a.wantsAttention(session("s", state: .idle)))
        #expect(!a.wantsAttention(session("s", state: .exited(code: 0))))
    }

    @Test("点过就不亮了，但状态本身一个字没动")
    func acknowledgingDimsTheHaloWithoutTouchingState() {
        let waiting = session("s", state: .waiting(why: "要批 Bash"))
        var a = Attention()
        a.acknowledge(waiting)
        #expect(!a.wantsAttention(waiting))
        #expect(waiting.state == .waiting(why: "要批 Bash"))
    }

    @Test("失败退出点过也不亮——那条路以后再没有事件了")
    func acknowledgingCoversDeadSessionsToo() {
        let dead = session("s", state: .exited(code: 1))
        var a = Attention()
        a.acknowledge(dead)
        #expect(!a.wantsAttention(dead))
    }

    @Test("点了别的会话不影响这一个")
    func acknowledgingIsPerSession() {
        var a = Attention()
        a.acknowledge(session("s", state: .waiting(why: nil)))
        #expect(!a.wantsAttention(session("s", state: .waiting(why: nil))))
        #expect(a.wantsAttention(session("t", state: .waiting(why: nil))))
    }

    @Test("状态一变就重新亮起来")
    func aNewStateRearmsTheHalo() {
        var a = Attention()
        a.acknowledge(session("s", state: .waiting(why: "要批 Bash")))
        a.stateChanged("s", from: .waiting(why: "要批 Bash"), to: .waiting(why: "要批 Write"))
        #expect(a.wantsAttention(session("s", state: .waiting(why: "要批 Write"))))
    }

    @Test("agent 用同样的理由再停一次，也算新的一次")
    func theSameReasonTwiceIsStillTwice() {
        let why = SessionState.waiting(why: "要批 Bash")
        var a = Attention()
        a.acknowledge(session("s", state: why))
        a.stateChanged("s", from: why, to: .busy(what: "Bash"))
        a.stateChanged("s", from: .busy(what: "Bash"), to: why)
        #expect(a.wantsAttention(session("s", state: why)))
    }

    @Test("状态没变就不该重新亮——广播重发一次不算新情况")
    func aRedundantBroadcastDoesNotRearm() {
        let why = SessionState.waiting(why: "要批 Bash")
        var a = Attention()
        a.acknowledge(session("s", state: why))
        a.stateChanged("s", from: why, to: why)
        #expect(!a.wantsAttention(session("s", state: why)))
    }

    @Test("不需要动手的状态不记账")
    func idleSessionsAreNotRemembered() {
        var a = Attention()
        a.acknowledge(session("s", state: .idle))
        #expect(a.wantsAttention(session("s", state: .waiting(why: nil))))
    }

    @Test("会话没了就忘掉它")
    func removedSessionsAreForgotten() {
        var a = Attention()
        a.acknowledge(session("s", state: .waiting(why: nil)))
        a.forget("s")
        #expect(a == Attention())
    }
}
