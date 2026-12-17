import Foundation
import Testing

@testable import TexoCore

@Suite("工作区")
struct WorkspacesTests {
    private func scratch() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("texo-workspaces-\(UUID().uuidString)")
            .appendingPathComponent("workspaces.json")
    }

    private func two() -> Workspaces {
        Workspaces(
            list: [Workspace(id: "a", name: "公司"), Workspace(id: "b", name: "个人")],
            currentID: "a"
        )
    }


    @Test("认领只发生一次：归置好的会话不会被当前工作区抢过去")
    func adoptingHappensOnce() {
        var ws = two()
        ws.adopt("s1")
        #expect(ws.owner(of: "s1") == "a")

        ws.currentID = "b"
        let claimedAgain = ws.adopt("s1")
        #expect(claimedAgain == false)
        #expect(ws.owner(of: "s1") == "a")
    }

    @Test("没主的落进当前工作区")
    func unownedGoesToCurrent() {
        var ws = two()
        ws.currentID = "b"
        ws.adopt("s1")
        #expect(ws.owner(of: "s1") == "b")
        #expect(ws.owns("s1"))
        #expect(ws.owns("s1", in: "a") == false)
    }

    @Test("会话没了，所有工作区里的位置都清掉")
    func forgettingSweepsEveryWorkspace() {
        var ws = two()
        ws.adopt("s1")
        ws.currentLayout.addFolder(name: "项目", id: "f1")
        ws.currentLayout.move("s1", kind: .session, to: "f1", index: 0, sessions: ["s1"])
        ws.currentLayout.setPriority(.high, for: "s1")
        ws.currentLayout.setPriority(.high, for: "s1")
        #expect(ws.currentLayout.placement["s1"] == "f1")

        ws.currentID = "b"
        ws.forget(session: "s1")
        #expect(ws.owner(of: "s1") == nil)
        #expect(ws["a"]?.layout.placement["s1"] == nil)
        #expect(ws["a"]?.layout.priorityOf("s1") == SidebarLayout.Priority.none)
        #expect(ws["a"]?.layout.priorityOf("s1") != .high)
    }

    @Test("换工作区：位置不跟着走，优先级跟着走")
    func movingCarriesPriorityNotPlacement() {
        var ws = two()
        ws.adopt("s1")
        ws.currentLayout.addFolder(name: "项目", id: "f1")
        ws.currentLayout.move("s1", kind: .session, to: "f1", index: 0, sessions: ["s1"])
        ws.currentLayout.setPriority(.high, for: "s1")
        ws.currentLayout.setPriority(.high, for: "s1")

        ws.move(session: "s1", to: "b")
        #expect(ws.owner(of: "s1") == "b")
        #expect(ws["b"]?.layout.placement["s1"] == nil)
        #expect(ws["a"]?.layout.placement["s1"] == nil)
        #expect(ws["b"]?.layout.priorityOf("s1") == .high)
        #expect(ws["b"]?.layout.priorityOf("s1") == .high)
        #expect(ws["a"]?.layout.priorityOf("s1") != .high, "原来那边不该还留着")
    }

    @Test("移到自己那个工作区是空操作")
    func movingHomeIsANoop() {
        var ws = two()
        ws.adopt("s1")
        ws.move(session: "s1", to: "a")
        #expect(ws.owner(of: "s1") == "a")
    }


    private func tree() -> Workspaces {
        var ws = two()
        ws.currentLayout.addFolder(name: "项目", id: "f1")
        ws.currentLayout.addFolder(name: "子目录", parent: "f1", id: "f2")
        for session in ["s1", "s2", "s3"] { ws.adopt(session) }
        ws.currentLayout.move("s1", kind: .session, to: "f1", index: 0, sessions: ["s1"])
        ws.currentLayout.move("s2", kind: .session, to: "f2", index: 0, sessions: ["s2"])
        ws.currentLayout.setPriority(.high, for: "s2")
        ws.currentLayout.setPriority(.high, for: "s2")
        return ws
    }

    @Test("搬文件夹：整棵子树跟着走")
    func movingAFolderTakesItsSubtree() {
        var ws = tree()
        ws.move(folder: "f1", to: "b")

        #expect(ws["a"]?.layout.folders.isEmpty == true, "原来那棵树上不该再有它们")
        #expect(ws["b"]?.layout.folder("f1") != nil)
        #expect(ws["b"]?.layout.folder("f2")?.parent == "f1", "子文件夹还挂在原来的上级下")
        #expect(ws["b"]?.layout.folder("f1")?.parent == nil)
    }

    @Test("搬文件夹：里面的会话跟着走，位置和优先级都在")
    func movingAFolderTakesItsSessions() {
        var ws = tree()
        ws.move(folder: "f1", to: "b")

        #expect(ws.owner(of: "s1") == "b")
        #expect(ws.owner(of: "s2") == "b")
        #expect(ws["b"]?.layout.placement["s1"] == "f1")
        #expect(ws["b"]?.layout.placement["s2"] == "f2")
        #expect(ws["b"]?.layout.priorityOf("s2") == .high)
        #expect(ws["b"]?.layout.priorityOf("s2") == .high)
        #expect(ws["a"]?.layout.placement["s1"] == nil, "原来那边不该留着位置")
        #expect(ws["a"]?.layout.priorityOf("s2") != .high, "原来那边不该留着优先级")
    }

    @Test("搬文件夹：外面的会话原地不动")
    func movingAFolderLeavesTheRestBehind() {
        var ws = tree()
        ws.move(folder: "f1", to: "b")
        #expect(ws.owner(of: "s3") == "a", "根级那个跟这棵树没关系，不该被顺走")
    }

    @Test("只搬子文件夹时，上级留在原地")
    func movingASubfolderLeavesTheParent() {
        var ws = tree()
        ws.move(folder: "f2", to: "b")

        #expect(ws["a"]?.layout.folder("f1") != nil)
        #expect(ws["a"]?.layout.folder("f2") == nil)
        #expect(ws["b"]?.layout.folder("f2")?.parent == nil, "到了新树上它是最外层")
        #expect(ws.owner(of: "s2") == "b")
        #expect(ws.owner(of: "s1") == "a", "留在 f1 里的那个不动")
    }

    @Test("搬到自己那个工作区是空操作")
    func movingAFolderHomeIsANoop() {
        var ws = tree()
        ws.move(folder: "f1", to: "a")
        #expect(ws["a"]?.layout.folder("f1") != nil)
        #expect(ws.owner(of: "s1") == "a")
    }

    @Test("搬过去排在最外层末尾，不跟已有的挤在一起")
    func aMovedFolderLandsLast() {
        var ws = tree()
        ws.currentID = "b"
        ws.currentLayout.addFolder(name: "已经在这儿的", id: "f9")
        ws.currentID = "a"
        ws.move(folder: "f1", to: "b")
        #expect(ws["b"]?.layout.children(of: nil).map(\.id) == ["f9", "f1"])
    }


    @Test("删工作区：里面的会话交给隔壁，不是跟着没")
    func removingHandsSessionsToTheNeighbor() {
        var ws = two()
        ws.adopt("s1")
        ws.currentLayout.setPriority(.high, for: "s1")
        ws.currentLayout.setPriority(.high, for: "s1")
        let removed = ws.remove("a")
        #expect(removed)
        #expect(ws.currentID == "b", "删掉的正是当前那个，得落到还在的那个上")
        #expect(ws.owner(of: "s1") == "b")
        #expect(ws["b"]?.layout.priorityOf("s1") == .high)
        #expect(ws["b"]?.layout.priorityOf("s1") == .high)
    }

    @Test("最后一个工作区删不掉")
    func theLastOneStays() {
        var ws = Workspaces()
        let removed = ws.remove(ws.currentID)
        #expect(removed == false)
        #expect(ws.list.count == 1)
    }

    @Test("改名去空白，全空白不算数")
    func renamingTrims() {
        var ws = two()
        ws.rename("a", to: "  客户  ")
        #expect(ws["a"]?.name == "客户")
        ws.rename("a", to: "   ")
        #expect(ws["a"]?.name == "客户")
    }

    @Test("相邻工作区到头不回绕")
    func neighborsDoNotWrap() {
        var ws = two()
        #expect(ws.neighbor(-1) == nil)
        #expect(ws.neighbor(1) == "b")
        ws.currentID = "b"
        #expect(ws.neighbor(1) == nil)
        #expect(ws.neighbor(-1) == "a")
    }

    @Test("currentID 指不到的工作区就不认，别让侧边栏整个空掉")
    func currentAlwaysPointsSomewhere() {
        var ws = two()
        ws.currentID = "根本不存在"
        #expect(ws.currentID == "a")
    }


    @Test("没有 workspaces.json 时，原来那棵树整个变成第一个工作区")
    func migratesTheSingleLayout() {
        var legacy = SidebarLayout()
        legacy.addFolder(name: "example-service", id: "f1")

        let ws = WorkspacesStore.loadMigrating(from: scratch(), legacy: legacy)
        #expect(ws.list.count == 1)
        #expect(ws.currentLayout.folder("f1")?.name == "example-service", "文件夹一个都不能丢")
        #expect(ws.current.members.isEmpty)
    }

    @Test("首次打开尚无会话时也保存工作区 ID，重开保持同一工作区身份")
    func initialIdentitySurvivesWithoutLayoutEdits() throws {
        let url = scratch()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let first = WorkspacesStore.loadMigrating(from: url, legacy: SidebarLayout())
        let reopened = WorkspacesStore.loadMigrating(from: url, legacy: SidebarLayout())
        #expect(reopened == first)
    }

    @Test("存了能读回来，当前是哪个也记着")
    func roundTrips() {
        let url = scratch()
        var ws = two()
        ws.currentID = "b"
        ws.adopt("s1")
        WorkspacesStore.save(ws, to: url)

        let loaded = WorkspacesStore.load(from: url)
        #expect(loaded == ws)
        #expect(loaded?.currentID == "b")
        #expect(loaded?.owner(of: "s1") == "b")
    }

    @Test("坏文件挪到一边、回落到 layout.json，不是一屏空白")
    func aCorruptFileFallsBackToTheOldLayout() throws {
        let url = scratch()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("{ 这不是 JSON".utf8).write(to: url)

        var legacy = SidebarLayout()
        legacy.addFolder(name: "example-service", id: "f1")
        let ws = WorkspacesStore.loadMigrating(from: url, legacy: legacy)

        #expect(ws.currentLayout.folder("f1") != nil, "回落到搬家那天那棵树")
        #expect(
            FileManager.default.fileExists(atPath: url.appendingPathExtension("corrupt").path),
            "坏文件要留证，不能静默丢掉"
        )
    }

    @Test("同一个会话在文件里出现两次，解码时只留第一个")
    func decodingKeepsOneOwner() throws {
        let ws = Workspaces(
            list: [
                Workspace(id: "a", name: "公司", members: ["s1"]),
                Workspace(id: "b", name: "个人", members: ["s1"]),
            ],
            currentID: "a"
        )
        let decoded = try JSONDecoder().decode(
            Workspaces.self, from: JSONEncoder().encode(ws)
        )
        #expect(decoded.owner(of: "s1") == "a")
        #expect(decoded["b"]?.members.isEmpty == true)
    }

    @Test("一个工作区都没有的文件，读回来补一个")
    func anEmptyFileGetsOneWorkspace() throws {
        let data = Data(#"{"list":[],"currentID":""}"#.utf8)
        let decoded = try JSONDecoder().decode(Workspaces.self, from: data)
        #expect(decoded.list.count == 1)
        #expect(decoded.index(of: decoded.currentID) != nil)
    }
}

@Suite("工作区的默认项目目录")
struct WorkspaceCwdTests {
    private func one(_ body: (inout SidebarLayout) -> Void = { _ in }) -> Workspaces {
        var layout = SidebarLayout()
        body(&layout)
        return Workspaces(list: [Workspace(id: "a", name: "默认", layout: layout)])
    }

    @Test("树上没人绑时落到工作区那一格")
    func theWorkspaceIsTheLastStop() {
        var ws = one { $0.addFolder(name: "随便看看", id: "f1") }
        ws.setCwd("/Users/me/proton", for: "a")

        #expect(ws.current.resolvedCwd(of: nil) == "/Users/me/proton", "最外层")
        #expect(ws.current.resolvedCwd(of: "f1") == "/Users/me/proton", "没绑的文件夹")
    }

    @Test("文件夹自己绑了就盖过工作区那一格")
    func aFolderWins() {
        var ws = one {
            $0.addFolder(name: "项目", id: "f1")
            $0.setCwd("/Users/me/proj", for: "f1")
            $0.addFolder(name: "子", parent: "f1", id: "f2")
        }
        ws.setCwd("/Users/me/proton", for: "a")

        #expect(ws.current.resolvedCwd(of: "f1") == "/Users/me/proj")
        #expect(ws.current.resolvedCwd(of: "f2") == "/Users/me/proj", "继承来的也盖得过")
        #expect(ws.current.resolvedCwd(of: nil) == "/Users/me/proton", "旁边的还是兜底那条")
    }

    @Test("每个工作区各绑各的")
    func eachWorkspaceHasItsOwn() {
        var ws = Workspaces(
            list: [Workspace(id: "a", name: "公司"), Workspace(id: "b", name: "个人")],
            currentID: "a"
        )
        ws.setCwd("/work", for: "a")
        ws.setCwd("/play", for: "b")

        #expect(ws["a"]?.resolvedCwd(of: nil) == "/work")
        #expect(ws["b"]?.resolvedCwd(of: nil) == "/play")
    }

    @Test("远端那格和本机各是各的——本机那条绝不许顶上去")
    func theRemoteSlotNeverFallsBackToTheLocalOne() {
        var ws = one()
        ws.setCwd("/Users/me/proton", for: "a")
        #expect(ws.current.resolvedCwd(of: nil, on: "core") == nil)

        ws.setCwd("/workstation/proton", for: "a", on: "core")
        #expect(ws.current.resolvedCwd(of: nil, on: "core") == "/workstation/proton")
        #expect(ws.current.resolvedCwd(of: nil) == "/Users/me/proton", "绑远端不该动本机那条")
        #expect(ws.current.resolvedCwd(of: nil, on: "gpu") == nil, "别的机器还是没绑")
    }

    @Test("文件夹在那台机器上绑了，就盖过工作区在那台机器上那一格")
    func aFolderWinsPerMachine() {
        var ws = one {
            $0.addFolder(name: "项目", id: "f1")
            $0.setCwd("/workstation/proj", for: "f1", on: "core")
        }
        ws.setCwd("/workstation/proton", for: "a", on: "core")

        #expect(ws.current.resolvedCwd(of: "f1", on: "core") == "/workstation/proj")
        #expect(ws.current.resolvedCwd(of: nil, on: "core") == "/workstation/proton")
        ws.setCwd("/Users/me/proton", for: "a")
        #expect(ws.current.resolvedCwd(of: "f1") == "/Users/me/proton")
    }

    @Test("解绑之后回到没绑，而且不留空表")
    func clearingLeavesNoResidue() {
        var ws = one()
        ws.setCwd("/Users/me/proton", for: "a")
        ws.setCwd("/workstation/proton", for: "a", on: "core")

        ws.setCwd(nil, for: "a")
        ws.setCwd(nil, for: "a", on: "core")

        #expect(ws.current.cwd == nil)
        #expect(ws.current.resolvedCwd(of: nil) == nil, "回落到哪由调用方说了算")
        #expect(ws.current.remoteCwds == nil)
    }

    @Test("空白路径当成没设，不是设成空字符串")
    func blankIsTreatedAsUnset() {
        var ws = one()
        ws.setCwd("   ", for: "a")
        #expect(ws.current.cwd == nil)
        #expect(ws.current.resolvedCwd(of: nil) == nil)
    }

    @Test("编出去读回来，两格都还在")
    func itRoundTrips() throws {
        var ws = one()
        ws.setCwd("/Users/me/proton", for: "a")
        ws.setCwd("/workstation/proton", for: "a", on: "core")

        let back = try JSONDecoder().decode(Workspaces.self, from: JSONEncoder().encode(ws))
        #expect(back["a"]?.cwd == "/Users/me/proton")
        #expect(back["a"]?.remoteCwds?["core"] == "/workstation/proton")
    }

    @Test("上一版的 workspaces.json 没有这两格也读得动")
    func anOlderFileStillDecodes() throws {
        let json = """
        {"list":[{"id":"a","name":"默认","members":[],\
        "layout":{"folders":[],"placement":{},"order":{},"priority":{}}}],"currentID":"a"}
        """
        let ws = try JSONDecoder().decode(Workspaces.self, from: Data(json.utf8))
        #expect(ws["a"]?.cwd == nil)
        #expect(ws["a"]?.remoteCwds == nil)
        #expect(ws.current.resolvedCwd(of: nil) == nil, "没这一格就是原来的行为")
    }

    @Test("删掉一个工作区不会把隔壁那格带走")
    func removingOneLeavesTheOtherAlone() {
        var ws = Workspaces(
            list: [Workspace(id: "a", name: "公司"), Workspace(id: "b", name: "个人")],
            currentID: "a"
        )
        ws.setCwd("/work", for: "a")
        ws.setCwd("/play", for: "b")
        ws.remove("a")
        #expect(ws["b"]?.cwd == "/play")
    }
}
