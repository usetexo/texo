import Foundation
import Testing

@testable import TexoCore

@Suite("待办箱：在等你的排成一条队")
struct AttentionQueueTests {
    private func session(
        _ id: String, state: SessionState, title: String? = nil, archived: Bool = false,
        kind: SessionKind = .terminal(command: ["claude"], cwd: "/tmp", env: [], login: false),
        foreground: String? = "claude"
    ) -> Session {
        var s = Session(
            id: id,
            kind: kind,
            title: title ?? id, renamed: title != nil, contentTitle: nil,
            task: nil, foreground: foreground, state: state, liveness: .restorable,
            createdAt: 0, parent: nil, agent: nil
        )
        s.archived = archived
        return s
    }

    @Test("折叠分组汇总子会话最高一档，展开后清除，隐藏和已归档不计")
    func collapsedFolderAttention() {
        let review = session("r", state: .waiting(why: "查看结果"))
        let approval = session("a", state: .waiting(why: "需要批准"))
        #expect(CollapsedAttention.Kind.forSession(approval) == .approval)
        #expect(CollapsedAttention.Kind.forSession(session("en", state: .waiting(why: "Approval Required"))) == .approval)
        let question = session("q", state: .waiting(why: "在问你"))
        let failure = session("e", state: .exited(code: -1))
        let archived = session("old", state: .waiting(why: nil), archived: true)
        let folder = SidebarLayout.Folder(id: "folder", name: "组", collapsed: true)
        let nested = SidebarLayout.Folder(id: "nested", name: "内层", collapsed: true)
        let nodes = [TreeNode.session(review), .folder(nested, children: [.session(failure), .session(approval)])]
        let docs = [approval.id: [question, archived]]
        let closed = Tree.rows([.folder(folder, children: nodes)], documents: docs)
        #expect(closed.count == 1)
        #expect(closed.first?.attention.label == "Decisions needed: 2")
        let hidden = Tree.rows([.folder(folder, children: nodes)], documents: docs, hidden: ["q", "a"])
        #expect(hidden.first?.attention.label == "1 failed")
        var expanded = folder
        expanded.collapsed = false
        let open = Tree.rows([.folder(expanded, children: nodes)], documents: docs)
        #expect(open.first?.attention.label == nil)
        #expect(open.last?.attention.label == "Decisions needed: 2")
        let justReview = Tree.rows([.folder(folder, children: [.session(review)])])
        #expect(justReview.first?.attention.kind == .review)
    }

    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test("三档等待各归各的档，不在等的不进队")
    func kindsAreClassified() {
        #expect(AttentionQueue.kind(of: .waiting(why: SessionState.reviewPendingReason)) == .review)
        #expect(AttentionQueue.kind(of: .waiting(why: "要批 Bash")) == .input("要批 Bash"))
        #expect(AttentionQueue.kind(of: .waiting(why: "已停止")) == .review)
        #expect(AttentionQueue.kind(of: .waiting(why: nil)) == .input(nil))
        #expect(AttentionQueue.kind(of: .exited(code: 2)) == .failed(code: 2))
        #expect(AttentionQueue.kind(of: .exited(code: 0)) == nil)
        #expect(AttentionQueue.kind(of: .idle) == nil)
        #expect(AttentionQueue.kind(of: .busy(what: "Bash")) == nil)
    }

    @Test("同档里等得最久的排前面")
    func longestWaitComesFirst() {
        let sessions = [
            session("new", state: .waiting(why: nil)),
            session("old", state: .waiting(why: nil)),
        ]
        let since: [String: Date] = ["new": t0.addingTimeInterval(60), "old": t0]
        let queue = AttentionQueue.build(
            sessions: sessions, priorityOf: { _ in .none }, since: { since[$0] }, seen: { _ in false }
        )
        #expect(queue.map(\.id) == ["old", "new"])
    }

    @Test("优先级压过时间：按高 > 中 > 无 > 低排序，并可按优先级切段")
    func priorityOutranksAge() {
        let sessions = [
            session("low-oldest", state: .waiting(why: nil)),
            session("plain", state: .waiting(why: nil)),
            session("normal-mid", state: .waiting(why: nil)),
            session("high-newest", state: .waiting(why: nil)),
        ]
        let since: [String: Date] = [
            "low-oldest": t0,
            "plain": t0.addingTimeInterval(10),
            "normal-mid": t0.addingTimeInterval(15),
            "high-newest": t0.addingTimeInterval(20),
        ]
        let priority: [String: SidebarLayout.Priority] = [
            "low-oldest": .low,
            "normal-mid": .normal,
            "high-newest": .high,
        ]
        let queue = AttentionQueue.build(
            sessions: sessions, priorityOf: { priority[$0] ?? .none }, since: { since[$0] },
            seen: { _ in false }
        )
        #expect(queue.map(\.id) == ["high-newest", "normal-mid", "plain", "low-oldest"])
        #expect(AttentionQueue.hasExplicitPriority(in: queue))
        let sections = AttentionQueue.sections(from: queue)
        #expect(sections.map(\.priority) == [.high, .normal, .none, .low])
        #expect(sections.map(\.title) == ["High Priority", "Medium Priority", "Normal", "Low Priority"])
        #expect(sections.map { $0.entries.map(\.id) } == [["high-newest"], ["normal-mid"], ["plain"], ["low-oldest"]])
    }

    @Test("未设置任何优先级时不强行分组，仅有效优先级沿分组继承")
    func effectivePriorityInheritsAncestorFolderWhenUnset() {
        let queue = AttentionQueue.build(
            sessions: [session("plain", state: .waiting(why: nil))],
            priorityOf: { _ in .none }, since: { _ in t0 }, seen: { _ in false }
        )
        #expect(!AttentionQueue.hasExplicitPriority(in: queue))

        var layout = SidebarLayout()
        layout.folders = [
            SidebarLayout.Folder(id: "f-root", name: "发布", parent: nil, order: 0),
            SidebarLayout.Folder(id: "f-child", name: "DMG", parent: "f-root", order: 0),
        ]
        layout.placement = ["s-inherit": "f-child", "s-override": "f-child"]
        layout.priority = ["f-root": .high, "s-override": .low]
        #expect(layout.effectivePriority(ofSession: "s-inherit") == .high)
        #expect(layout.effectivePriority(ofSession: "s-override") == .low)
        #expect(layout.effectivePriority(ofSession: "s-free") == .none)
        let chain = ["s-inherit": "parent", "parent": "grandparent", "s-override": "grandparent"]
        layout.priority["grandparent"] = .normal
        #expect(layout.effectivePriority(ofSession: "s-inherit", parentOf: { chain[$0] }) == .normal)
        #expect(layout.effectivePriority(ofSession: "s-override", parentOf: { chain[$0] }) == .low)
        #expect(layout.effectivePriority(ofSession: "s-inherit", parentOf: { _ in "parent" }) == .high)
    }

    @Test("不知道起点的当成最久的；再相同按名字、最后按 id 钉死")
    func unknownSinceIsOldestAndTiesAreStable() {
        let sessions = [
            // Natural numeric order is stable across locales. Chinese collation
            // changes with system language and must not be hard-coded here.
            session("b", state: .waiting(why: nil), title: "Item10"),
            session("a", state: .waiting(why: nil), title: "Item2"),
            session("c", state: .waiting(why: nil), title: "Item2"),
            session("known", state: .waiting(why: nil)),
        ]
        let queue = AttentionQueue.build(
            sessions: sessions, priorityOf: { _ in .none },
            since: { $0 == "known" ? t0 : nil }, seen: { _ in false }
        )
        #expect(queue.map(\.id) == ["a", "c", "b", "known"])
    }

    @Test("归档的不进队，闲着的、在跑的、正常退出的也不进")
    func onlyWaitingSessionsQualify() {
        let sessions = [
            session("archived", state: .waiting(why: nil), archived: true),
            session("idle", state: .idle),
            session("busy", state: .busy(what: nil)),
            session("done", state: .exited(code: 0)),
            session("failed", state: .exited(code: 1)),
            session("review", state: .waiting(why: SessionState.reviewPendingReason)),
        ]
        let queue = AttentionQueue.build(
            sessions: sessions, priorityOf: { _ in .none }, since: { _ in t0 }, seen: { _ in false }
        )
        #expect(Set(queue.map(\.id)) == ["failed", "review"])
    }

    @Test("只收 agent 的：普通终端、网页、文件不进队，哪怕它刚挂掉或正停着")
    func onlyAgentSessionsEnterTheQueue() {
        let bare = SessionKind.terminal(command: [], cwd: "/tmp", env: [], login: false)
        let loginShell = SessionKind.terminal(command: ["/bin/zsh"], cwd: "/tmp", env: [], login: true)
        let stream = SessionKind.agentStream(
            command: ["texo", "claude-app"], cwd: "/tmp", env: [], login: false
        )
        let sessions = [
            session("agent-failed", state: .exited(code: 1)),
            session("agent-stream", state: .exited(code: 1), kind: stream, foreground: nil),
            session("agent-waiting", state: .waiting(why: nil)),
            session("shell-dead", state: .exited(code: -1), kind: bare, foreground: nil),
            session("zsh-failed", state: .exited(code: -1), kind: loginShell, foreground: "zsh"),
            session(
                "web", state: .exited(code: 1),
                kind: .web(url: "https://example.com", profile: nil), foreground: nil
            ),
            session(
                "file", state: .waiting(why: "看一眼"),
                kind: .file(path: "/tmp/notes.md"), foreground: nil
            ),
        ]
        let queue = AttentionQueue.build(
            sessions: sessions, priorityOf: { _ in .none }, since: { _ in t0 }, seen: { _ in false }
        )
        #expect(Set(queue.map(\.id)) == ["agent-failed", "agent-stream", "agent-waiting"])
        #expect(queue.count == 3, "四条不是 agent 的一条都没进来：\(queue.map(\.id))")
    }

    @Test("看过的照样在队里，只是标成看过")
    func seenEntriesStayInTheQueue() {
        let queue = AttentionQueue.build(
            sessions: [session("s", state: .waiting(why: "要批 Bash"))],
            priorityOf: { _ in .none }, since: { _ in t0 }, seen: { _ in true }
        )
        #expect(queue.count == 1)
        #expect(queue[0].seen)
    }

    @Test("说明和「要不要去终端」按档给")
    func labelsAndTerminalNeed() {
        let review = AttentionEntry(
            session: session("r", state: .waiting(why: SessionState.reviewPendingReason)),
            kind: .review, priority: .none, since: nil, seen: false
        )
        #expect(review.label == "Review result")
        #expect(!review.needsTerminal)

        let ask = AttentionEntry(
            session: session("a", state: .waiting(why: "  Claude needs your permission  ")),
            kind: .input("  Claude needs your permission  "), priority: .none, since: nil, seen: false
        )
        #expect(ask.label == "Claude needs your permission")
        #expect(ask.needsTerminal)

        let blank = AttentionEntry(
            session: session("b", state: .waiting(why: "  ")),
            kind: .input("  "), priority: .none, since: nil, seen: false
        )
        #expect(blank.label == "Waiting on You")

        let failed = AttentionEntry(
            session: session("f", state: .exited(code: 137)),
            kind: .failed(code: 137), priority: .none, since: nil, seen: false
        )
        #expect(failed.label == "Exited (137)")
        #expect(!failed.needsTerminal)
    }

    @Test("「下一个」从选中的那条往后走，到尾绕回头；没选中就是队首")
    func nextCyclesThroughTheQueue() {
        let sessions = ["a", "b", "c"].map { session($0, state: .waiting(why: nil)) }
        let since: [String: Date] = ["a": t0, "b": t0.addingTimeInterval(1), "c": t0.addingTimeInterval(2)]
        let queue = AttentionQueue.build(
            sessions: sessions, priorityOf: { _ in .none }, since: { since[$0] }, seen: { _ in false }
        )
        #expect(AttentionQueue.next(in: queue, after: nil)?.id == "a")
        #expect(AttentionQueue.next(in: queue, after: "a")?.id == "b")
        #expect(AttentionQueue.next(in: queue, after: "c")?.id == "a")
        #expect(AttentionQueue.next(in: queue, after: "zzz")?.id == "a")
        #expect(AttentionQueue.previous(in: queue, before: nil)?.id == "c")
        #expect(AttentionQueue.previous(in: queue, before: "a")?.id == "c")
        #expect(AttentionQueue.previous(in: queue, before: "b")?.id == "a")
        #expect(AttentionQueue.next(in: [], after: nil) == nil)
    }

    @Test("按工作区分堆：各堆保持队里的顺序，没人认领的归空串")
    func groupsByOwnerKeepOrder() {
        let sessions = ["a", "b", "c", "d"].map { session($0, state: .waiting(why: nil)) }
        let since: [String: Date] = [
            "a": t0, "b": t0.addingTimeInterval(1), "c": t0.addingTimeInterval(2), "d": t0.addingTimeInterval(3),
        ]
        let queue = AttentionQueue.build(
            sessions: sessions, priorityOf: { _ in .none }, since: { since[$0] }, seen: { _ in false }
        )
        let owner: [String: String] = ["a": "甲", "b": "乙", "c": "甲"]
        let groups = AttentionQueue.byOwner(queue) { owner[$0] }
        #expect(groups["甲"]?.map(\.id) == ["a", "c"])
        #expect(groups["乙"]?.map(\.id) == ["b"])
        #expect(groups[""]?.map(\.id) == ["d"])
        #expect(groups["丙"] == nil)
    }

    @Test("等了多久：分钟以下是「刚刚」，往上按分钟、小时、天")
    func ageIsCoarse() {
        #expect(AttentionQueue.age(since: nil) == nil)
        #expect(AttentionQueue.age(since: t0, now: t0.addingTimeInterval(5)) == "Just now")
        #expect(AttentionQueue.age(since: t0, now: t0.addingTimeInterval(150)) == "2 min")
        #expect(AttentionQueue.age(since: t0, now: t0.addingTimeInterval(3 * 3600 + 10)) == "3 hr")
        #expect(AttentionQueue.age(since: t0, now: t0.addingTimeInterval(49 * 3600)) == "2 days")
        #expect(AttentionQueue.age(since: t0.addingTimeInterval(60), now: t0) == "Just now")
    }
}

@Suite("看见它在等你的那一刻")
struct AttentionSinceTests {
    private func session(_ id: String, state: SessionState) -> Session {
        Session(
            id: id,
            kind: .terminal(command: ["claude"], cwd: "/tmp", env: [], login: false),
            title: id, renamed: false, contentTitle: nil,
            task: nil, foreground: "claude", state: state, liveness: .restorable,
            createdAt: 0, parent: nil, agent: nil
        )
    }

    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test("一拉下来就在等的，起点是看见它那一刻")
    func observingAWaitingSessionStartsTheClock() {
        var a = Attention()
        a.observe(session("s", state: .waiting(why: nil)), at: t0)
        #expect(a.waitingSince("s") == t0)
        a.observe(session("s", state: .waiting(why: nil)), at: t0.addingTimeInterval(9))
        #expect(a.waitingSince("s") == t0)
    }

    @Test("不在等的没有起点；变闲了起点就清掉")
    func idleSessionsHaveNoClock() {
        var a = Attention()
        a.observe(session("s", state: .idle), at: t0)
        #expect(a.waitingSince("s") == nil)
        a.observe(session("s", state: .waiting(why: nil)), at: t0)
        a.observe(session("s", state: .idle), at: t0.addingTimeInterval(1))
        #expect(a.waitingSince("s") == nil)
    }

    @Test("状态一变就重算起点：第二次问你是新的一次等待")
    func aNewAskRestartsTheClock() {
        var a = Attention()
        a.stateChanged("s", from: .busy(what: nil), to: .waiting(why: "要批 Bash"), at: t0)
        #expect(a.waitingSince("s") == t0)
        a.stateChanged("s", from: .waiting(why: "要批 Bash"), to: .busy(what: nil), at: t0.addingTimeInterval(5))
        #expect(a.waitingSince("s") == nil)
        a.stateChanged("s", from: .busy(what: nil), to: .waiting(why: "要批 Bash"), at: t0.addingTimeInterval(9))
        #expect(a.waitingSince("s") == t0.addingTimeInterval(9))
    }

    @Test("广播重发一次（状态没变）不动起点")
    func aRedundantBroadcastKeepsTheClock() {
        var a = Attention()
        a.stateChanged("s", from: .idle, to: .waiting(why: nil), at: t0)
        a.stateChanged("s", from: .waiting(why: nil), to: .waiting(why: nil), at: t0.addingTimeInterval(30))
        #expect(a.waitingSince("s") == t0)
    }

    @Test("会话没了，起点也忘掉")
    func forgetClearsTheClock() {
        var a = Attention()
        a.observe(session("s", state: .exited(code: 1)), at: t0)
        a.forget("s")
        #expect(a.waitingSince("s") == nil)
        #expect(a == Attention())
    }
}
