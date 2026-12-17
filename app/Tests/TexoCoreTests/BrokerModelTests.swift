import Foundation
import Testing

@testable import TexoCore

@Suite("broker 的 JSON 模型")
struct BrokerModelTests {
    private func goldenLines() throws -> [String] {
        let url = TestSources.directory
            .appendingPathComponent("Fixtures/broker-responses.ndjson")
        return try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
    }

    @Test("解得开 Rust 产出的 session 列表，三种 kind 都对")
    func decodesGoldenSessions() throws {
        guard case let .response(seq, .sessions(sessions)) =
            try BrokerDecoder.decode(line: try goldenLines()[0])
        else {
            Issue.record("第一行该是 sessions 响应")
            return
        }
        #expect(seq == 1)
        #expect(sessions.count == 3)

        let terminal = sessions[0]
        #expect(terminal.id == "a3f9k2")
        #expect(terminal.title == "claude")
        #expect(terminal.createdAt == 1_754_400_000_000)
        if case let .terminal(command, cwd, _, _) = terminal.kind {
            #expect(command == ["zsh"])
            #expect(cwd == "/tmp")
        } else {
            Issue.record("第一个该是 terminal，实际 \(terminal.kind)")
        }

        if case let .web(url, profile, _) = sessions[1].kind {
            #expect(url == "http://localhost:3000/settings")
            #expect(profile == "6f1a2b3c-4d5e-4f60-8a91-b2c3d4e5f607")
        } else {
            Issue.record("第二个该是 web")
        }
        #expect(sessions[1].webProfile == "6f1a2b3c-4d5e-4f60-8a91-b2c3d4e5f607")
        #expect(sessions[0].webProfile == nil, "终端会话没有浏览身份")
        #expect(sessions[2].webProfile == nil, "文件会话也没有")
        #expect(sessions[1].url == "http://localhost:3000/settings")
        #expect(sessions[0].url == nil, "终端会话没有地址")
        if case let .file(path) = sessions[2].kind {
            #expect(path == "/tmp/notes.md")
        } else {
            Issue.record("第三个该是 file")
        }
    }

    @Test("名字那几个字段都解得出来，且优先级和 Rust 一致")
    func decodesTheNameFields() throws {
        guard case let .response(_, .sessions(sessions)) =
            try BrokerDecoder.decode(line: try goldenLines()[0]) else { return }

        let terminal = sessions[0]
        #expect(terminal.contentTitle == "Claude Code")
        #expect(terminal.task == "整理今日的热门新闻")
        #expect(terminal.foreground == "claude")
        #expect(terminal.renamed == false)
        #expect(terminal.displayName == "整理今日的热门新闻")
        #expect(sessions[2].displayName == "notes.md")

        let web = sessions[1]
        #expect(web.title == "http://localhost:3000/settings")
        #expect(web.contentTitle == "设置 · 我的应用")
        #expect(web.displayName == "设置 · 我的应用")
    }

    @Test("平铺的 state 带着它的载荷一起解出来")
    func decodesFlattenedState() throws {
        guard case let .response(_, .sessions(sessions)) =
            try BrokerDecoder.decode(line: try goldenLines()[0]) else { return }

        #expect(sessions[0].state == .waiting(why: "要批 Bash 权限"))
        #expect(sessions[1].state == .busy(what: "加载中"))
        #expect(sessions[2].state == .exited(code: 1))
    }

    @Test("平铺的 liveness 也一样，hosted 要带出 socket 路径")
    func decodesFlattenedLiveness() throws {
        guard case let .response(_, .sessions(sessions)) =
            try BrokerDecoder.decode(line: try goldenLines()[0]) else { return }

        #expect(sessions[0].socketPath == "/Users/x/.texo/run/s-a3f9k2.sock")
        #expect(sessions[0].liveness == .hosted(socket: "/Users/x/.texo/run/s-a3f9k2.sock", pid: 4242))
        #expect(sessions[1].socketPath == nil)
    }

    @Test("agent 和它开的页面之间那条父子边解得出来")
    func decodesParentEdge() throws {
        guard case let .response(_, .sessions(sessions)) =
            try BrokerDecoder.decode(line: try goldenLines()[0]) else { return }
        #expect(sessions[1].parent == "a3f9k2")
        #expect(sessions[0].parent == nil)
    }

    @Test("归档字段缺省为 false，也能解出 true")
    func decodesArchiveStateCompatibly() throws {
        let old = try #require(decodedSession(
            #"{"seq":1,"res":"session","session":{"id":"old","kind":"file","path":"/tmp","title":"tmp","state":"idle","liveness":"restorable","created_at":0}}"#
        ))
        #expect(!old.archived)

        let archived = try #require(decodedSession(
            #"{"seq":1,"res":"session","session":{"id":"arc","kind":"file","path":"/tmp","archived":true,"title":"tmp","state":"idle","liveness":"restorable","created_at":0}}"#
        ))
        #expect(archived.archived)
    }

    @Test("交接三行解得出来，换行留着；没有就是 nil")
    func decodesHandoff() throws {
        let plain = try #require(decodedSession(
            #"{"seq":1,"res":"session","session":{"id":"p","kind":"file","path":"/tmp","title":"tmp","state":"idle","liveness":"restorable","created_at":0}}"#
        ))
        #expect(plain.handoff == nil)

        let handed = try #require(decodedSession(
            #"{"seq":1,"res":"session","session":{"id":"h","kind":"file","path":"/tmp","title":"tmp","state":"waiting","why":"查看结果","liveness":"restorable","created_at":0,"handoff":"改了：verify()\n要看：报错文案\n下一步：等你确认"}}"#
        ))
        #expect(handed.handoff == "改了：verify()\n要看：报错文案\n下一步：等你确认")
    }



    @Test("agent 把手解得出来 —— 重启之后靠它接回原来那段对话")
    func decodesAgentHandle() throws {
        guard case let .response(_, .sessions(sessions)) =
            try BrokerDecoder.decode(line: try goldenLines()[0]) else { return }

        let agent = try #require(sessions[0].agent)
        #expect(agent.tool == .claude)
        #expect(agent.id == "df9915da-cfaa-4f7b-9507-b249e16c600c")
        #expect(agent.cwd == "/Users/x/proj")
        #expect(sessions[1].agent == nil)
        #expect(sessions[2].agent == nil)
    }

    @Test("旧 texo dsh 留下的 deepseek 把手：原样保留，但不再许「接回」")
    func aLeftoverDeepSeekHandleIsKeptButNotResumable() throws {
        let session = try #require(decodedSession(
            #"{"seq":1,"res":"session","session":{"id":"dsk002","kind":"terminal","command":["/Applications/Texo.app/Contents/MacOS/texo","dsh"],"cwd":"/tmp","title":"dsh","state":"idle","liveness":"restorable","created_at":0,"agent":{"tool":"deepseek","id":"session-abc","cwd":"/Users/x/proj"}}}"#
        ))
        let agent = try #require(session.agent)
        #expect(agent.tool == .unknown("deepseek"))
        #expect(agent.tool.rawName == "deepseek")
        #expect(!agent.tool.resumable)
    }

    @Test("DeepSeek 面板是事件流会话：没有把手也算 agent，品牌认成 deepseek")
    func theDeepSeekPanelIsAStreamSession() throws {
        let session = try #require(decodedSession(
            #"{"seq":1,"res":"session","session":{"id":"dsk003","kind":"agent_stream","command":["/Applications/Texo.app/Contents/MacOS/texo","deepseek-app"],"cwd":"/tmp","title":"DeepSeek","state":"idle","liveness":"restorable","created_at":0}}"#
        ))
        #expect(session.agent == nil)
        #expect(session.isAgentSession)
        #expect(session.brandProgram == "deepseek")
        #expect(!session.canFork)
    }

    @Test("对话面板没有把手也算 agent 会话，改动不退回整个目录")
    func aPanelWithoutHandleStillCountsAsAgent() throws {
        let session = try #require(decodedSession(
            #"{"seq":1,"res":"session","session":{"id":"xzf4fy","kind":"agent_stream","command":["/Applications/Texo.app/Contents/MacOS/texo","codex-app"],"cwd":"/repo","title":"texo","state":"idle","liveness":"hosted","socket":"/tmp/x.sock","pid":1,"created_at":0}}"#
        ))
        #expect(session.agent == nil)
        #expect(session.isAgentSession)
        let files = SessionChanges.visible(
            for: session,
            inDirectory: [FileChange(path: "AGENTS.md", status: .modified)],
            repoOfFile: [:], statusByRepo: ["/repo": [FileChange(path: "AGENTS.md", status: .modified)]]
        )
        #expect(files.isEmpty, "没记到它改过什么，就不该把别人的改动摆上来")
    }

    @Test("不认识的 agent tool 落进 unknown，把手照样解出来")
    func unknownAgentToolIsKeptNotThrown() throws {
        let session = try #require(decodedSession(
            #"{"seq":1,"res":"session","session":{"id":"dsk001","kind":"terminal","command":["zsh"],"cwd":"/tmp","title":"qwen","state":"idle","liveness":"restorable","created_at":0,"agent":{"tool":"qwen-coder","id":"abc-123","cwd":"/Users/x/proj"}}}"#
        ))
        let agent = try #require(session.agent)
        #expect(agent.tool == .unknown("qwen-coder"))
        #expect(agent.tool.rawName == "qwen-coder")
        #expect(agent.tool.label == "qwen-coder")
        #expect(!agent.tool.resumable, "broker 只会照原命令重开，别许「接回对话」的愿")
        #expect(agent.id == "abc-123")
        #expect(session.isAgentSession, "有把手就该算 agent 会话，哪怕这版不认识它")
    }

    @Test("列表里一条来自未来的会话只废它自己，不废整个列表")
    func alienSessionOnlySinksItself() throws {
        let line = #"{"seq":1,"res":"sessions","sessions":[{"id":"ok0001","kind":"terminal","command":["zsh"],"cwd":"/tmp","title":"zsh","state":"idle","liveness":"restorable","created_at":0},{"id":"future","kind":"agent","adapter":"deepseek","title":"来自未来","state":"idle","liveness":"restorable","created_at":0}]}"#
        guard case let .response(_, .sessions(sessions)) = try BrokerDecoder.decode(line: line)
        else {
            Issue.record("该解成 sessions 响应")
            return
        }
        #expect(sessions.count == 1, "认识的那条要照常回来")
        #expect(sessions[0].id == "ok0001")
    }

    @Test("死掉的终端认得出来，账本陈旧的那种也认得出来")
    func deadSessionsAreTheOnesWorthRestarting() throws {
        guard case let .response(_, .sessions(sessions)) =
            try BrokerDecoder.decode(line: try goldenLines()[0]) else { return }
        #expect(!sessions[0].isDead, "它 hosted 着，而且没报退出")
        #expect(!sessions[1].isDead)

        let stale = try #require(
            decodedSession(#"""
            {"seq":1,"res":"session","session":{"id":"z9","kind":"terminal","command":[],
             "cwd":"/tmp","title":"shell","state":"exited","code":1,"liveness":"hosted",
             "socket":"/tmp/gone.sock","pid":1,"created_at":0}}
            """#))
        #expect(stale.isDead)
    }

    @Test("死掉的事件流会话和终端一样认得出来，活着的不算")
    func deadAgentStreamSessionsCountAsRestartable() throws {
        let rebooted = try #require(
            decodedSession(#"""
            {"seq":1,"res":"session","session":{"id":"s1","kind":"agent_stream",
             "command":["/Applications/Texo.app/Contents/MacOS/texo","codex-app"],
             "cwd":"/tmp","title":"texo","state":"exited","code":-1,"liveness":"restorable",
             "created_at":0,"agent":{"tool":"codex","id":"t-1","cwd":"/tmp"}}}
            """#))
        #expect(rebooted.isDead)

        let alive = try #require(
            decodedSession(#"""
            {"seq":1,"res":"session","session":{"id":"s2","kind":"agent_stream",
             "command":["/Applications/Texo.app/Contents/MacOS/texo","codex-app"],
             "cwd":"/tmp","title":"texo","state":"idle","liveness":"hosted",
             "socket":"/tmp/s2.sock","pid":1,"created_at":0}}
            """#))
        #expect(!alive.isDead, "hosted 着、也没报退出")
    }

    @Test("原地重开换的是 host 进程，socket 路径一个字都不变")
    func hostIdentityDistinguishesTwoHostsOnTheSamePath() throws {
        let before = try #require(decodedSession(hosted(pid: 100)))
        let after = try #require(decodedSession(hosted(pid: 200)))
        #expect(before.socketPath == after.socketPath, "路径本来就该一样")
        #expect(before.hostIdentity != after.hostIdentity, "pid 变了就得算换了人")

        #expect(sessionsFromGolden()?[1].hostIdentity == nil)
    }

    private func hosted(pid: Int) -> String {
        #"""
        {"seq":1,"res":"session","session":{"id":"z9","kind":"terminal","command":[],
         "cwd":"/tmp","title":"shell","state":"idle","liveness":"hosted",
         "socket":"/tmp/s-z9.sock","pid":\#(pid),"created_at":0}}
        """#
    }

    private func sessionsFromGolden() -> [Session]? {
        guard let line = try? goldenLines()[0],
              case let .response(_, .sessions(sessions))? = try? BrokerDecoder.decode(line: line)
        else { return nil }
        return sessions
    }

    private func decodedSession(_ line: String) -> Session? {
        guard case let .response(_, .session(session))? =
            try? BrokerDecoder.decode(line: line.replacingOccurrences(of: "\n", with: ""))
        else { return nil }
        return session
    }

    @Test("只有 waiting 和失败退出才要人注意")
    func attentionRules() {
        #expect(SessionState.waiting(why: nil).wantsAttention)
        #expect(SessionState.exited(code: 1).wantsAttention)
        #expect(!SessionState.exited(code: 0).wantsAttention)
        #expect(!SessionState.idle.wantsAttention)
        #expect(!SessionState.busy(what: nil).wantsAttention)
    }

    @Test("事件和响应不会互相认错")
    func eventsAndResponsesAreDistinct() throws {
        let removed = try BrokerDecoder.decode(line: #"{"event":"session_removed","session":"a3f9k2"}"#)
        #expect(removed == .event(.sessionRemoved("a3f9k2")))

        let ok = try BrokerDecoder.decode(line: #"{"seq":9,"res":"ok"}"#)
        #expect(ok == .response(seq: 9, .ok))

        let err = try BrokerDecoder.decode(line: #"{"seq":9,"res":"error","message":"没有 session"}"#)
        #expect(err == .response(seq: 9, .error("没有 session")))
    }

    @Test("认不出的行报错而不是静默当空")
    func unrecognizedLinesThrow() {
        #expect(throws: (any Error).self) { try BrokerDecoder.decode(line: #"{"hello":1}"#) }
    }

    @Test("请求编出来的 JSON 形状和 Rust 那边对得上")
    func requestsEncodeToTheExpectedShape() {
        let create = BrokerRequest.createSession(command: ["claude"], cwd: "/tmp", title: nil)
            .json(seq: 3)
        #expect(create["req"] as? String == "create_session")
        #expect(create["kind"] as? String == "terminal")
        #expect(create["command"] as? [String] == ["claude"])
        #expect(create["title"] == nil)
        #expect(create["folder"] == nil)

        let stream = BrokerRequest.createSession(
            command: ["/opt/texo", "agent"], cwd: "/srv/project", title: nil,
            login: true, stream: true
        ).json(seq: 4)
        #expect(stream["kind"] as? String == "agent_stream")
        #expect(stream["command"] as? [String] == ["/opt/texo", "agent"])
        #expect(stream["cwd"] as? String == "/srv/project")
        #expect(stream["login"] as? Bool == true)

        let file = BrokerRequest.createFileSession(path: "/tmp/notes", title: nil).json(seq: 7)
        #expect(file["req"] as? String == "create_session")
        #expect(file["kind"] as? String == "file")
        #expect(file["path"] as? String == "/tmp/notes")
        #expect(file["command"] == nil)
        #expect(file["cwd"] == nil)
        #expect(file["title"] == nil)

        let waiting = BrokerRequest.setSessionState(
            session: "a3f9k2", state: .waiting(why: "批权限")
        ).json(seq: 4)
        #expect(waiting["state"] as? String == "waiting")
        #expect(waiting["why"] as? String == "批权限")

        let acknowledge = BrokerRequest.acknowledgeSession(session: "a3f9k2").json(seq: 5)
        #expect(acknowledge["req"] as? String == "acknowledge_session")
        #expect(acknowledge["session"] as? String == "a3f9k2")

        let restart = BrokerRequest.restartSession(session: "a3f9k2", cols: 208, rows: 51)
            .json(seq: 7)
        #expect(restart["req"] as? String == "restart_session")
        #expect(restart["session"] as? String == "a3f9k2")
        #expect(restart["command"] == nil)
        #expect(restart["cols"] as? UInt16 == 208)
        #expect(restart["rows"] as? UInt16 == 51)
        let blind = BrokerRequest.restartSession(session: "a3f9k2", cols: nil, rows: nil)
            .json(seq: 8)
        #expect(blind["cols"] == nil)
        #expect(blind["rows"] == nil)

        let rename = BrokerRequest.renameSession(session: "a3f9k2", title: "我的会话").json(seq: 5)
        #expect(rename["req"] as? String == "rename_session")
        #expect(rename["title"] as? String == "我的会话")

        let auto = BrokerRequest.renameSession(session: "a3f9k2", title: nil).json(seq: 6)
        #expect(auto["req"] as? String == "rename_session")
        #expect(auto["title"] == nil)

        let archive = BrokerRequest.setSessionArchived(session: "a3f9k2", archived: true)
            .json(seq: 7)
        #expect(archive["req"] as? String == "set_session_archived")
        #expect(archive["session"] as? String == "a3f9k2")
        #expect(archive["archived"] as? Bool == true)
    }

    @Test("网页那几条请求的形状也对得上")
    func webRequestsEncodeToTheExpectedShape() {
        let create = BrokerRequest.createWebSession(
            url: "localhost:3000", title: nil, parent: "a3f9k2", profile: nil
        ).json(seq: 3)
        #expect(create["req"] as? String == "create_session")
        #expect(create["kind"] as? String == "web")
        #expect(create["url"] as? String == "localhost:3000")
        #expect(create["parent"] as? String == "a3f9k2")
        #expect(create["title"] == nil)
        #expect(create["command"] == nil, "网页会话没有命令")
        #expect(create["profile"] == nil, "默认身份就是整个省略这个字段")

        let inProfile = BrokerRequest.createWebSession(
            url: "https://mail.google.com", title: nil, parent: nil,
            profile: "6F1A2B3C-4D5E-4F60-8A91-B2C3D4E5F607"
        ).json(seq: 4)
        #expect(inProfile["profile"] as? String == "6F1A2B3C-4D5E-4F60-8A91-B2C3D4E5F607")

        let switched = BrokerRequest.setSessionWebProfile(
            session: "b7m2xq", profile: "6F1A2B3C-4D5E-4F60-8A91-B2C3D4E5F607"
        ).json(seq: 5)
        #expect(switched["req"] as? String == "set_session_web_profile")
        #expect(switched["session"] as? String == "b7m2xq")
        #expect(switched["profile"] as? String == "6F1A2B3C-4D5E-4F60-8A91-B2C3D4E5F607")

        let toDefault = BrokerRequest.setSessionWebProfile(session: "b7m2xq", profile: nil)
            .json(seq: 6)
        #expect(toDefault["profile"] == nil)

        let navigated = BrokerRequest.setSessionURL(
            session: "b7m2xq", url: "https://ghostty.org/docs"
        ).json(seq: 4)
        #expect(navigated["req"] as? String == "set_session_url")
        #expect(navigated["session"] as? String == "b7m2xq")
        #expect(navigated["url"] as? String == "https://ghostty.org/docs")

        let titled = BrokerRequest.setSessionContentTitle(
            session: "b7m2xq", title: "设置 · 我的应用"
        ).json(seq: 5)
        #expect(titled["req"] as? String == "set_session_content_title")
        #expect(titled["title"] as? String == "设置 · 我的应用")

        let untitled = BrokerRequest.setSessionContentTitle(session: "b7m2xq", title: nil)
            .json(seq: 6)
        #expect(untitled["title"] == nil)
    }


    @Test("hello 的问和答都对得上 Rust 侧的形状")
    func helloRoundTrips() throws {
        #expect(BrokerRequest.hello.json(seq: 1)["req"] as? String == "hello")
        #expect(BrokerRequest.shutdown.json(seq: 2)["req"] as? String == "shutdown")

        let line = #"{"seq":1,"res":"hello","build":"aafc175","pid":4242,"exe":"/Applications/Texo.app/Contents/MacOS/texo-broker"}"#
        guard case let .response(seq, .hello(build, pid, exe, features)) =
            try BrokerDecoder.decode(line: line)
        else {
            Issue.record("该解成 hello 响应")
            return
        }
        #expect(seq == 1)
        #expect(features.isEmpty, "老 broker 不该凭空长出能力")
        #expect(build == "aafc175")
        #expect(pid == 4242)
        #expect(exe == "/Applications/Texo.app/Contents/MacOS/texo-broker")
    }

    @Test("旧 broker 用 error 回 hello —— 那是答案，不是协议坏了")
    func anOlderBrokerAnswersHelloWithAnError() throws {
        let line = #"{"seq":1,"res":"error","message":"请求解析失败：unknown variant `hello`"}"#
        guard case .response(_, .error) = try BrokerDecoder.decode(line: line) else {
            Issue.record("该解成 error 响应")
            return
        }
    }

    @Test("会话跑在旧版 core 上认得出来，且只对活着的 host 算数")
    func staleHostsAreRecognised() throws {
        guard case let .response(_, .sessions(sessions)) =
            try BrokerDecoder.decode(line: try goldenLines()[0]) else { return }

        let terminal = sessions[0]
        #expect(terminal.hostBuild == "5f9a098")
        #expect(terminal.hostIsStale(current: "aafc175"))
        #expect(!terminal.hostIsStale(current: "5f9a098"), "同一版就不是旧的")
        #expect(!terminal.hostIsStale(current: "unknown"))

        #expect(!sessions[1].hostIsStale(current: "aafc175"))
        #expect(!sessions[2].hostIsStale(current: "aafc175"))
    }

    @Test("agent 报上来的「改过哪些文件」解得出来，顺序是最近的在前")
    func decodesTouchedFiles() throws {
        guard case let .response(_, .sessions(sessions)) =
            try BrokerDecoder.decode(line: try goldenLines()[0]) else { return }

        #expect(sessions[0].touched == ["/Users/x/proj/src/app.rs", "/Users/x/proj/notes.md"])
        #expect(sessions[1].touched.isEmpty)
    }

    @Test("上一版 broker 不报这个字段，读出来是空表而不是解析失败")
    func aSessionWithoutTouchedStillDecodes() throws {
        let line = #"""
        {"seq":1,"res":"sessions","sessions":[{"id":"a3f9k2","kind":"terminal","command":["zsh"],"cwd":"/tmp","title":"zsh","state":"idle","liveness":"restorable","created_at":0}]}
        """#
        guard case let .response(_, .sessions(sessions)) = try BrokerDecoder.decode(line: line)
        else {
            Issue.record("该解成 sessions 响应")
            return
        }
        #expect(sessions[0].touched.isEmpty)
    }

    @Test("旧版 broker 报不出 host 是哪一版，那本身就该算旧的")
    func aHostWithNoRecordedBuildCountsAsStale() throws {
        let line = #"""
        {"seq":1,"res":"sessions","sessions":[{"id":"a3f9k2","kind":"terminal","command":["zsh"],"cwd":"/tmp","title":"zsh","state":"idle","liveness":"hosted","socket":"/tmp/s.sock","pid":42,"created_at":0}]}
        """#
        guard case let .response(_, .sessions(sessions)) = try BrokerDecoder.decode(line: line)
        else {
            Issue.record("该解成 sessions 响应")
            return
        }
        #expect(sessions[0].hostBuild == nil)
        #expect(sessions[0].hostIsStale(current: "aafc175"))
        #expect(!sessions[0].hostIsStale(current: "unknown"), "自己都不知道是哪一版就别乱标")
    }

    @Test("解得开 Rust 产出的目录列表 —— 远端目录选择器全靠它")
    func decodesGoldenDirListing() throws {
        guard case let .response(seq, .dir(listing)) =
            try BrokerDecoder.decode(line: try goldenLines()[1])
        else {
            Issue.record("第二行该是 dir 响应")
            return
        }
        #expect(seq == 2)
        #expect(listing.path == "/root/proj")
        #expect(listing.parent == "/root")
        #expect(listing.home == "/root")
        #expect(listing.entries.map(\.name) == [".config", "src"])
        #expect(listing.entries[0].hidden)
        #expect(!listing.entries[1].hidden)
        #expect(!listing.truncated)
    }

    @Test("根目录没有上一级，截断了要说出来")
    func decodesADirListingAtTheRoot() throws {
        let line = #"""
        {"seq":7,"res":"dir","dir":{"path":"/","home":"/root","entries":[],"truncated":true}}
        """#
        guard case let .response(_, .dir(listing)) = try BrokerDecoder.decode(line: line) else {
            Issue.record("该解成 dir 响应")
            return
        }
        #expect(listing.parent == nil)
        #expect(listing.truncated)
        #expect(listing.entries.isEmpty)
    }

    ///
    @Test("解得开 Rust 产出的「等定时唤醒」状态，且它不算在等你")
    func decodesScheduledWakeWithoutAskingForAttention() throws {
        let json = #"{"state":"scheduled","next_at_ms":1793847490063,"interval_seconds":240}"#
        let state = try JSONDecoder().decode(SessionState.self, from: Data(json.utf8))
        guard case let .scheduled(nextAt, interval) = state else {
            Issue.record("该解成 scheduled，实际是 \(state)")
            return
        }
        #expect(nextAt == Date(timeIntervalSince1970: 1793847490.063))
        #expect(interval == 240)
        #expect(!state.wantsAttention)
        #expect(!state.isBusy)
        #expect(AttentionQueue.kind(of: state) == nil)
        #expect(state != SessionState.idle)
    }

    @Test("「等定时唤醒」缺了时刻和周期也解得开")
    func decodesScheduledWakeWithoutTiming() throws {
        let state = try JSONDecoder()
            .decode(SessionState.self, from: Data(#"{"state":"scheduled"}"#.utf8))
        #expect(state == .scheduled(nextAt: nil, interval: nil))
    }

    @Test("不认识的 state 落成闲置，而不是让整条会话解不开")
    func anUnknownStateFallsBackToIdle() throws {
        let state = try JSONDecoder()
            .decode(SessionState.self, from: Data(#"{"state":"hibernating","since_ms":1}"#.utf8))
        #expect(state == .idle)
    }
}
