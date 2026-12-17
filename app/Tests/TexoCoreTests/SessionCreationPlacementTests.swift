import Foundation
import Testing
@testable import TexoCore

struct SessionCreationPlacementTests {
    private func workspaces() -> Workspaces {
        var result = Workspaces(list: [.init(id: "demo", name: "demo"), .init(id: "proton", name: "proton")],
                                currentID: "proton")
        result.updateLayout(of: "demo") { $0.addFolder(name: "项目", id: "project") }
        return result
    }

    @Test("终端和 Agent 的创建落点在请求、持久记录与广播中可往返，保留其他环境变量", arguments: [false, true])
    func requestRoundTrip(stream: Bool) throws {
        let placement = SessionCreationPlacement(workspace: "demo", folder: "project")
        let request = BrokerRequest.createSession(command: ["texo-agent"], cwd: "/same/path", title: nil,
                                                  stream: stream, env: [["KEEP", "value"]])
            .withCreationPlacement(placement)
        var json = request.json(seq: 1)
        #expect(json["env"] as? [[String]] == placement.adding(to: [["KEEP", "value"]]))
        json.merge(["id": "abc123", "title": "new", "renamed": false, "created_at": 1,
                    "state": "idle", "liveness": "restorable"]) { _, new in new }
        let session = try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(session.creationPlacement == placement)
        #expect(session.tagged(origin: .init(name: "remote", socket: "/tmp/absent")).creationPlacement == placement)
        var result = workspaces()
        #expect({ result.adopt(session.id, at: placement) }())
        #expect(result.owner(of: session.id) == "demo")
        #expect(result["demo"]?.layout.placement[session.id] == "project")
        #expect(result.currentID == "proton")
    }

    @Test("先到的创建意图等待工作区和分组，不落到当前工作区；同步后可重试")
    func targetArrivesLater() {
        let placement = SessionCreationPlacement(workspace: "demo", folder: "project")
        var result = Workspaces(list: [.init(id: "proton", name: "proton")])
        #expect({ !result.adopt("abc123", at: placement) }())
        #expect(result.owner(of: "abc123") == nil)
        result = Workspaces(list: result.list + [.init(id: "demo", name: "demo")], currentID: "proton")
        #expect({ !result.adopt("abc123", at: placement) }())
        #expect(result.owner(of: "abc123") == nil)
        result.updateLayout(of: "demo") { $0.addFolder(name: "项目", id: "project") }
        #expect({ result.adopt("abc123", at: placement) }())
        #expect(result.owner(of: "abc123") == "demo")
    }

    @Test("根级创建进入目标临时区，之后的显式移动不被旧创建意图覆盖")
    func subsequentMoveWins() {
        var result = workspaces()
        let placement = SessionCreationPlacement(workspace: "demo")
        #expect({ result.adopt("abc123", at: placement) }())
        #expect(result["demo"]?.layout.isTemporary("abc123") == true)
        result.move(session: "abc123", to: "proton")
        #expect({ !result.adopt("abc123", at: placement) }())
        #expect(result.owner(of: "abc123") == "proton")
    }

    @Test("重设落点只替换自己的提示，旧客户端请求形状保持兼容")
    func replaceHint() {
        let old = SessionCreationPlacement(workspace: "old").adding(to: [["KEEP", "value"]])
        let new = SessionCreationPlacement(workspace: "new")
        let env = new.adding(to: old)
        #expect(env.count == 2)
        #expect(SessionCreationPlacement.read(from: env) == new)
        #expect(BrokerRequest.createSession(command: [], cwd: "/tmp", title: nil).json(seq: 1)["env"] == nil)
    }

    @Test("共享 Mac 带显式创建落点时直接按落点认领，不抢占无落点会话也不覆盖已有同步归属")
    func sharedDesktopExplicitPlacementPrecedence() {
        let placement = SessionCreationPlacement(workspace: "demo", folder: "project")
        #expect(SessionCreationPlacement.adoptionDecision(
            ownedBySync: true, isSharedDesktopOrigin: true, placement: placement, hintedWorkspace: "proton"
        ) == .deferToRemote)
        #expect(SessionCreationPlacement.adoptionDecision(
            ownedBySync: false, isSharedDesktopOrigin: true, placement: placement, hintedWorkspace: nil
        ) == .adoptPlacement(placement))
        #expect(SessionCreationPlacement.adoptionDecision(
            ownedBySync: false, isSharedDesktopOrigin: true, placement: nil, hintedWorkspace: "demo"
        ) == .deferToRemote)
        #expect(SessionCreationPlacement.adoptionDecision(
            ownedBySync: false, isSharedDesktopOrigin: false, placement: nil, hintedWorkspace: "demo"
        ) == .adoptWorkspace("demo"))
        #expect(SessionCreationPlacement.adoptionDecision(
            ownedBySync: false, isSharedDesktopOrigin: false, placement: nil, hintedWorkspace: nil
        ) == .adoptDefaultInbox)
    }
}
