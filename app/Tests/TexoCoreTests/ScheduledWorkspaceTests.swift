import Foundation
import Testing

@testable import TexoCore

///
@Suite("定时任务的会话带着它被创建时的工作区")
struct ScheduledWorkspaceTests {
    private func session(_ kind: SessionKind) -> Session {
        Session(
            id: "scheduled", kind: kind, title: "早报", renamed: false, contentTitle: nil,
            task: nil, foreground: nil, state: .idle, liveness: .restorable,
            createdAt: 0, parent: nil, agent: nil
        )
    }

    private func stream(env: [[String]]) -> SessionKind {
        .agentStream(
            command: ["/Applications/Texo.app/Contents/MacOS/texo-agent", "--stdio"],
            cwd: "/Users/demo/proton/workspace", env: env, login: true
        )
    }

    @Test("带了 TEXO_WORKSPACE 就用它")
    func hintIsRead() {
        let scheduled = session(stream(env: [["TEXO_WORKSPACE", "ws-proton"]]))
        #expect(scheduled.creationWorkspace == "ws-proton")
    }

    @Test("没带、或带了别的变量，都没有归属提示")
    func absentHintStaysNil() {
        #expect(session(stream(env: [])).creationWorkspace == nil)
        #expect(session(stream(env: [["TEXO_SESSION", "abc123"]])).creationWorkspace == nil)
        #expect(
            session(.terminal(command: ["/bin/zsh"], cwd: "/tmp", env: [["TEXO_WORKSPACE", "ws"]], login: false))
                .creationWorkspace == nil,
            "只有 agent 事件流会话认这条；普通终端不该被当成定时任务的产物"
        )
    }

    @Test("空值和形状不对的那几条忽略，不把空字符串当工作区")
    func malformedEntriesAreIgnored() {
        #expect(session(stream(env: [["TEXO_WORKSPACE", ""]])).creationWorkspace == nil)
        #expect(
            session(stream(env: [["TEXO_WORKSPACE"], ["TEXO_WORKSPACE", "ws-proton"]]))
                .creationWorkspace == "ws-proton",
            "前一条形状不对，跳过它继续找"
        )
    }

    @Test("从 broker 发来的那一行里读得出工作区")
    func survivesTheWire() throws {
        let line = #"{"seq":1,"res":"session","session":{"id":"sm63tn","kind":"agent_stream","command":["/Applications/Texo.app/Contents/MacOS/texo-agent","--stdio"],"cwd":"/Users/demo/proton/workspace","login":true,"env":[["TEXO_WORKSPACE","ws-proton"]],"title":"定时测试","state":"waiting","liveness":"restorable","created_at":1}}"#
        guard case let .response(_, .session(session)) = try BrokerDecoder.decode(line: line) else {
            Issue.record("这条会话没解出来")
            return
        }
        #expect(session.creationWorkspace == "ws-proton")

        let plain = #"{"seq":2,"res":"session","session":{"id":"a","kind":"agent_stream","command":["texo-agent","--stdio"],"cwd":"/tmp","login":true,"title":"t","state":"idle","liveness":"restorable","created_at":1}}"#
        guard case let .response(_, .session(other)) = try BrokerDecoder.decode(line: plain) else {
            Issue.record("没 env 的那条没解出来")
            return
        }
        #expect(other.creationWorkspace == nil)
    }
}
