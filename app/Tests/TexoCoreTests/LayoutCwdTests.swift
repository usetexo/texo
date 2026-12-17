import Foundation
import Testing

@testable import TexoCore

@Suite("folder 绑定的项目目录")
struct LayoutCwdTests {
    @Test("创建分组时同时绑定目录，子分组继承且远端不借用本机路径")
    func createsWithDirectory() throws {
        var workspaces = Workspaces(list: [Workspace(id: "project", name: "工作")], currentID: "project")
        workspaces.updateLayout(of: "project") { layout in
            layout.addFolder(name: "新项目", id: "new", cwd: "/tmp/new project")
            layout.addFolder(name: "子任务", parent: "new", id: "child")
        }
        let data = try JSONEncoder().encode(workspaces)
        let restored = try JSONDecoder().decode(Workspaces.self, from: data)
        #expect(restored["project"]?.layout.folder("new")?.cwd == "/tmp/new project")
        #expect(restored["project"]?.resolvedCwd(of: "child") == "/tmp/new project")
        #expect(restored["project"]?.resolvedCwd(of: "child", on: "server") == nil)
    }

    @Test("绑了目录的 folder 就用那个目录")
    func usesItsOwnCwd() {
        var layout = SidebarLayout()
        let id = layout.addFolder(name: "coai-deck")
        layout.setCwd("/Users/n/proton/coai-deck", for: id)
        #expect(layout.resolvedCwd(of: id) == "/Users/n/proton/coai-deck")
    }

    @Test("没绑的子 folder 继承最近一个绑了的祖先")
    func inheritsFromTheNearestAncestor() {
        var layout = SidebarLayout()
        let project = layout.addFolder(name: "coai-deck")
        layout.setCwd("/proj", for: project)
        let sub = layout.addFolder(name: "在跑的", parent: project)
        let deeper = layout.addFolder(name: "更里面", parent: sub)

        #expect(layout.resolvedCwd(of: sub) == "/proj")
        #expect(layout.resolvedCwd(of: deeper) == "/proj")
    }

    @Test("子 folder 自己绑了就盖过祖先")
    func theNearestOneWins() {
        var layout = SidebarLayout()
        let outer = layout.addFolder(name: "工作")
        layout.setCwd("/outer", for: outer)
        let inner = layout.addFolder(name: "另一个项目", parent: outer)
        layout.setCwd("/inner", for: inner)

        #expect(layout.resolvedCwd(of: inner) == "/inner")
    }

    @Test("都没绑就是 nil，由调用方决定回落到哪")
    func nothingBoundMeansNil() {
        var layout = SidebarLayout()
        let a = layout.addFolder(name: "随便看看")
        let b = layout.addFolder(name: "里面", parent: a)
        #expect(layout.resolvedCwd(of: b) == nil)
        #expect(layout.resolvedCwd(of: nil) == nil)
    }

    @Test("解绑之后重新跟着上级走")
    func clearingFallsBackToTheAncestor() {
        var layout = SidebarLayout()
        let outer = layout.addFolder(name: "工作")
        layout.setCwd("/outer", for: outer)
        let inner = layout.addFolder(name: "子", parent: outer)
        layout.setCwd("/inner", for: inner)
        layout.setCwd(nil, for: inner)

        #expect(layout.resolvedCwd(of: inner) == "/outer")
    }

    @Test("空白路径当成没设，不是设成空字符串")
    func blankIsTreatedAsUnset() {
        var layout = SidebarLayout()
        let outer = layout.addFolder(name: "工作")
        layout.setCwd("/outer", for: outer)
        let inner = layout.addFolder(name: "子", parent: outer)
        layout.setCwd("   ", for: inner)

        #expect(layout.folder(inner)?.cwd == nil)
        #expect(layout.resolvedCwd(of: inner) == "/outer")
    }

    @Test("上级链成环时不会死循环")
    func aCycleDoesNotHang() {
        var layout = SidebarLayout()
        let a = layout.addFolder(name: "a")
        let b = layout.addFolder(name: "b", parent: a)
        layout.folders[0].parent = b // a → b → a

        #expect(layout.resolvedCwd(of: a) == nil)
    }

    @Test("旧的 layout.json 没有 cwd / todo 字段也读得进来")
    func oldLayoutFilesStillLoad() throws {
        //
        let json = """
        {"folders":[{"id":"f1","name":"工作","order":0,"collapsed":false}],
         "priority":{},"placement":{},"order":{}}
        """
        let layout = try JSONDecoder().decode(SidebarLayout.self, from: Data(json.utf8))

        #expect(layout.folders.count == 1)
        #expect(layout.folder("f1")?.name == "工作")
        #expect(layout.folder("f1")?.cwd == nil)
        #expect(layout.priorityOf("s1") == .none)
    }

    @Test("优先级：标上、取消、空了不留零值")
    func priorityRoundTrips() throws {
        var layout = SidebarLayout()
        #expect(layout.priorityOf("s1") == .none)

        layout.setPriority(.high, for: "s1")
        #expect(layout.priorityOf("s1") == .high)

        layout.setPriority(.none, for: "s1")
        #expect(layout.priority["s1"] == nil)

        layout.setPriority(.low, for: "s2")
        let data = try JSONEncoder().encode(layout)
        let back = try JSONDecoder().decode(SidebarLayout.self, from: data)
        #expect(back.priorityOf("s2") == .low)
    }

    @Test("上一版那根标记轴折进优先级")
    func legacyMarksMigrate() throws {
        let json = """
        {"folders":[],"priority":{},"placement":{},"order":{},
         "marks":{"s1":"todo","s2":"suspended"}}
        """
        var layout = try JSONDecoder().decode(SidebarLayout.self, from: Data(json.utf8))
        layout.migrateLegacyMarks()
        #expect(layout.priorityOf("s1") == .normal)
        #expect(layout.priorityOf("s2") == .low)
        #expect(layout.marks == nil, "折完就该清掉，那一格只活一次开机")

        let data = try JSONEncoder().encode(layout)
        let back = try JSONDecoder().decode(SidebarLayout.self, from: data)
        #expect(back.marks == nil)
        #expect(back.priorityOf("s1") == .normal)
    }

    @Test("更早那版只有 todo 集合的，也折得进来")
    func legacyTodoSetMigrates() throws {
        let json = """
        {"folders":[],"priority":{},"placement":{},"order":{},"todo":["s1","s2"]}
        """
        var layout = try JSONDecoder().decode(SidebarLayout.self, from: Data(json.utf8))
        layout.migrateLegacyMarks()
        #expect(layout.priorityOf("s1") == .normal)
        #expect(layout.priorityOf("s2") == .normal)
        #expect(layout.todo == nil)
    }

    @Test("迁移不覆盖已经设过的优先级")
    func migrationDoesNotClobber() throws {
        let json = """
        {"folders":[],"priority":{"s1":3},"placement":{},"order":{},
         "marks":{"s1":"todo"}}
        """
        var layout = try JSONDecoder().decode(SidebarLayout.self, from: Data(json.utf8))
        layout.migrateLegacyMarks()
        #expect(layout.priorityOf("s1") == .high)
    }

    @Test("认不出来的旧档位就忽略，不炸整份布局")
    func unknownLegacyMarkIsIgnored() throws {
        let json = """
        {"folders":[],"priority":{},"placement":{},"order":{},
         "marks":{"s1":"parked-forever","s2":"todo"}}
        """
        var layout = try JSONDecoder().decode(SidebarLayout.self, from: Data(json.utf8))
        layout.migrateLegacyMarks()
        #expect(layout.priorityOf("s1") == .none)
        #expect(layout.priorityOf("s2") == .normal)
    }

    @Test("会话没了，优先级跟着清掉")
    func forgettingClearsPriority() {
        var layout = SidebarLayout()
        layout.setPriority(.low, for: "s1")
        layout.forget(session: "s1")
        #expect(layout.priorityOf("s1") == .none)
        #expect(layout.priority.isEmpty, "最后一个清掉之后不该留零值")
    }
}

@Suite("从 GUI 起 agent 会话要走登录 shell")
struct LoginShellTests {
    @Test("login 为真时编进请求，为假时整个省略")
    func loginIsEncodedOnlyWhenTrue() throws {
        let withLogin = BrokerRequest
            .createSession(command: ["claude"], cwd: "/proj", title: nil, login: true)
            .json(seq: 1)
        #expect(withLogin["login"] as? Bool == true)

        let without = BrokerRequest
            .createSession(command: [], cwd: "/proj", title: nil, login: false)
            .json(seq: 2)
        #expect(without["login"] == nil)
    }

    @Test("解得开 broker 回来的 login 会话")
    func loginRoundTripsFromTheBroker() throws {
        let line = """
        {"res":"session","seq":7,"session":{"id":"a1","kind":"terminal",\
        "command":["claude"],"cwd":"/proj","login":true,"title":"claude",\
        "state":"idle","liveness":"hosted","socket":"/tmp/s.sock","pid":1,\
        "created_at":1}}
        """
        guard case let .response(_, .session(session)) = try BrokerDecoder.decode(line: line),
              case let .terminal(command, cwd, _, login) = session.kind
        else {
            Issue.record("该解出一个 terminal 会话")
            return
        }
        #expect(command == ["claude"])
        #expect(cwd == "/proj")
        #expect(login)
    }

    @Test("没有 login 字段就是 false")
    func missingLoginMeansFalse() throws {
        let line = """
        {"res":"session","seq":8,"session":{"id":"a2","kind":"terminal",\
        "command":["zsh"],"cwd":"/tmp","title":"zsh","state":"idle",\
        "liveness":"hosted","socket":"/tmp/s.sock","pid":1,"created_at":1}}
        """
        guard case let .response(_, .session(session)) = try BrokerDecoder.decode(line: line),
              case let .terminal(_, _, _, login) = session.kind
        else {
            Issue.record("该解出一个 terminal 会话")
            return
        }
        #expect(!login)
    }

    @Test("远端的目录和本机的各是各的——没绑就是没绑，不许拿本机那条去顶")
    func remoteCwdNeverFallsBackToTheLocalOne() {
        var layout = SidebarLayout()
        let proj = layout.addFolder(name: "项目")
        layout.setCwd("/Users/me/proj", for: proj)

        #expect(layout.resolvedCwd(of: proj) == "/Users/me/proj")

        #expect(layout.resolvedCwd(of: proj, on: "core") == nil)

        layout.setCwd("/workstation/proj", for: proj, on: "core")
        #expect(layout.resolvedCwd(of: proj, on: "core") == "/workstation/proj")
        #expect(layout.resolvedCwd(of: proj) == "/Users/me/proj", "绑远端不该动本机那条")
        #expect(layout.resolvedCwd(of: proj, on: "gpu") == nil, "别的机器还是没绑")
    }

    @Test("远端目录也按最近的祖先继承")
    func remoteCwdIsInherited() {
        var layout = SidebarLayout()
        let company = layout.addFolder(name: "公司")
        let proj = layout.addFolder(name: "项目", parent: company)
        let sub = layout.addFolder(name: "子", parent: proj)
        layout.setCwd("/workstation/company", for: company, on: "core")
        layout.setCwd("/workstation/proj", for: proj, on: "core")

        #expect(layout.resolvedCwd(of: sub, on: "core") == "/workstation/proj", "最近的那个赢")
        #expect(layout.resolvedCwd(of: company, on: "core") == "/workstation/company")
    }

    @Test("解除远端目录之后回到没绑的状态，而且不留空表")
    func clearingARemoteCwdLeavesNoResidue() {
        var layout = SidebarLayout()
        let proj = layout.addFolder(name: "项目")
        layout.setCwd("/workstation/proj", for: proj, on: "core")
        layout.setCwd(nil, for: proj, on: "core")
        #expect(layout.resolvedCwd(of: proj, on: "core") == nil)
        #expect(layout.folder(proj)?.remoteCwds == nil)
    }

    @Test("侧边栏要显示的绑定：本机排最前，远端按机器名排")
    func boundDirectoriesAreListedForEveryMachine() {
        var layout = SidebarLayout()
        let proj = layout.addFolder(name: "项目")
        layout.setCwd("/workstation/proj", for: proj, on: "core")
        layout.setCwd("/Users/me/proj", for: proj)
        layout.setCwd("/home/dev/proj", for: proj, on: "box")

        let bound = layout.folder(proj)?.bound ?? []
        #expect(bound.map(\.remote) == [nil, "box", "core"])
        #expect(bound.map(\.label) == ["proj", "box:proj", "core:proj"])
    }

    @Test("没绑过的文件夹不显示任何绑定，继承来的也不算")
    func inheritedDirectoriesAreNotShownOnTheChild() {
        var layout = SidebarLayout()
        let company = layout.addFolder(name: "公司")
        let sub = layout.addFolder(name: "子", parent: company)
        layout.setCwd("/workstation/company", for: company, on: "core")

        #expect(layout.folder(sub)?.bound.isEmpty == true)
        #expect(layout.resolvedCwd(of: sub, on: "core") == "/workstation/company", "继承本身不变")
    }

    @Test("解除之后那一条也从侧边栏上消失")
    func clearingRemovesItFromTheSidebar() {
        var layout = SidebarLayout()
        let proj = layout.addFolder(name: "项目")
        layout.setCwd("/workstation/proj", for: proj, on: "core")
        #expect(layout.folder(proj)?.bound.count == 1)
        layout.setCwd(nil, for: proj, on: "core")
        #expect(layout.folder(proj)?.bound.isEmpty == true)
    }

    @Test("旧的 layout.json 没有这一格也读得动")
    func anOlderLayoutStillDecodes() throws {
        let json = """
        {"folders":[{"id":"f1","name":"项目","order":0,"collapsed":false,"cwd":"/Users/me/proj"}],\
        "placement":{},"order":{},"priority":{}}
        """
        let layout = try JSONDecoder().decode(SidebarLayout.self, from: Data(json.utf8))
        #expect(layout.resolvedCwd(of: "f1") == "/Users/me/proj")
        #expect(layout.resolvedCwd(of: "f1", on: "core") == nil)
    }
}
