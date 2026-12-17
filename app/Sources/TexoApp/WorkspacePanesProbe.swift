import AppKit
import TexoCore
import Foundation

///
/// ```sh
/// TEXO_PROBE=wspanes app/.build/debug/Context
/// ```
///
///
///
/// See [`WorkspaceModel.residentPanes(among:limit:spare:in:)`].
///
///
enum WorkspacePanesProbe {
    @MainActor
    static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(root) }

        var ok = true
        func check(_ what: String, _ passed: Bool, _ saw: @autoclosure () -> String = "") {
            let detail = saw()
            print(passed ? "✓ \(what)" : "✗ \(what)" + (detail.isEmpty ? "" : " —— \(detail)"))
            ok = ok && passed
        }

        let model = WorkspaceModel()
        model.workspaces = Workspaces(list: [
            Workspace(id: "ws-a", name: "甲"),
            Workspace(id: "ws-b", name: "乙"),
        ])
        let w1 = WindowState()
        model.register(w1)
        check("首扇窗钉在甲上", model.workspaceID(of: w1) == "ws-a", model.workspaceID(of: w1))

        let a = (1...4).compactMap { session(id: "wsa00\($0)", title: "甲 \($0)") }
        model.ingestForProbe(a)
        for one in a { model.open(one) }
        check("甲的四条都建了面板", deck(model, w1).count == 4, "\(deck(model, w1))")

        model.switchTo(workspace: "ws-b", in: w1)
        check("窗切到了乙", model.workspaceID(of: w1) == "ws-b", model.workspaceID(of: w1))
        let b = (1...4).compactMap { session(id: "wsb00\($0)", title: "乙 \($0)") }
        model.ingestForProbe(b)
        for one in b { model.open(one) }

        let afterSwitch = deck(model, w1)
        check("切走之后甲那边不是一块都不剩",
              !afterSwitch.filter { $0.hasPrefix("wsa") }.isEmpty,
              "名单里甲的是 \(afterSwitch.filter { $0.hasPrefix("wsa") })")
        check("留下的正是甲最后看的那两块",
              Set(afterSwitch.filter { $0.hasPrefix("wsa") }) == ["wsa003", "wsa004"],
              "\(afterSwitch.filter { $0.hasPrefix("wsa") })")
        check("在屏幕上的乙拿满额，四条都在",
              Set(afterSwitch.filter { $0.hasPrefix("wsb") }).count == 4,
              "\(afterSwitch.filter { $0.hasPrefix("wsb") })")

        model.switchTo(workspace: "ws-a", in: w1)
        let back = deck(model, w1)
        check("切回甲，四块都在名单里",
              Set(back.filter { $0.hasPrefix("wsa") }).count == 4,
              "\(back.filter { $0.hasPrefix("wsa") })")
        check("这回轮到乙留两块", Set(back.filter { $0.hasPrefix("wsb") }) == ["wsb003", "wsb004"],
              "\(back.filter { $0.hasPrefix("wsb") })")

        let w2 = WindowState(workspaceID: "ws-b")
        model.register(w2)
        check("第二扇窗钉在乙上", model.workspaceID(of: w2) == "ws-b", model.workspaceID(of: w2))
        let left = deck(model, w1)
        let right = deck(model, w2)
        check("乙的面板不再挂在首扇窗里", left.allSatisfy { $0.hasPrefix("wsa") }, "\(left)")
        check("它们挂到了第二扇窗", Set(right) == ["wsb001", "wsb002", "wsb003", "wsb004"], "\(right)")
        check("甲的面板没跟着跑过去", right.allSatisfy { $0.hasPrefix("wsb") }, "\(right)")

        model.unregister(w2)
        let afterClose = deck(model, w1)
        check("第二扇窗关掉之后，乙那几块不会自己跑回首扇窗",
              afterClose.allSatisfy { $0.hasPrefix("wsa") }, "\(afterClose)")
        return ok
    }

    @MainActor
    private static func deck(_ model: WorkspaceModel, _ window: WindowState) -> [String] {
        model.liveAgentPanes(in: window).map(\.session.id).sorted()
    }

    private static func session(id: String, title: String) -> Session? {
        let json = """
        {"id":"\(id)","title":"\(title)","kind":"agent_stream",
         "command":["texo","claude-app"],"cwd":"/tmp","state":"idle",
         "liveness":"hosted","socket":"/tmp/texo-probe-wspanes-\(id).sock"}
        """
        return try? JSONDecoder().decode(Session.self, from: Data(json.utf8))
    }
}
