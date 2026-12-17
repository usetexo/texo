import Foundation
import Testing
@testable import TexoCore

struct TUIViewHelperTests {
    private func session(
        _ id: String, kind: String = "terminal", command: [String], env: [[String]] = [],
        archived: Bool = false, parent: String? = nil, remote: String? = nil
    ) throws -> Session {
        var body: [String: Any] = ["id": id, "title": "t-\(id)", "kind": kind, "command": command,
            "cwd": "/project", "state": "idle", "liveness": "hosted", "socket": "/run/\(id).sock",
            "pid": 7, "created_at": 1, "archived": archived]
        if !env.isEmpty { body["env"] = env }
        if let parent { body["parent"] = parent }
        let decoded = try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: body))
        return remote.map { decoded.tagged(origin: .init(name: $0, socket: "/tmp/\($0).sock")) } ?? decoded
    }

    @Test func helpersAreRecognisedByMarkerOrLegacyCommand() throws {
        let marked = try session("h1", command: ["/opt/texo", "claude-tmux-app", "--attach", "p1"],
                                 env: [[Session.tuiViewEnvKey, "p1"]])
        #expect(marked.isTUIViewHelper && marked.tuiViewTarget == "p1")
        let legacy = try session("h2", command: ["texo", "claude-tmux-app", "--attach", "p2"])
        #expect(legacy.isTUIViewHelper && legacy.tuiViewTarget == "p2")
        let markerOnly = try session("h3", command: ["anything"], env: [[Session.tuiViewEnvKey, "p3"]])
        #expect(markerOnly.isTUIViewHelper && markerOnly.tuiViewTarget == "p3")

        #expect(try !session("s", command: ["claude"]).isTUIViewHelper)
        #expect(try !session("s", command: ["texo", "claude-tmux-app"]).isTUIViewHelper)
        let stream = try session("p", kind: "agent_stream", command: ["texo", "claude-tmux-app", "--attach", "x"],
                                 env: [[Session.tuiViewEnvKey, "x"]])
        #expect(!stream.isTUIViewHelper && stream.tuiViewTarget == nil)
    }

    @Test func onlyTmuxHostedClaudePanelsOfferAView() throws {
        let panel = try session("ab12", kind: "agent_stream", command: ["/opt/texo", "claude-tmux-app"])
        #expect(panel.offersTUIView)
        #expect(panel.tuiViewCommand == ["/opt/texo", "claude-tmux-app", "--attach", "ab12"])
        let remote = try session("cd34", kind: "agent_stream", command: ["/srv/texo/bin/texo", "claude-tmux-app"],
                                 remote: "core")
        #expect(remote.id == "core/cd34")
        #expect(remote.tuiViewCommand == ["/srv/texo/bin/texo", "claude-tmux-app", "--attach", "cd34"])

        #expect(try !session("x", kind: "agent_stream", command: ["texo", "claude-app"]).offersTUIView)
        #expect(try !session("x", kind: "agent_stream", command: ["texo", "claude-tmux-app", "--stop"]).offersTUIView)
        #expect(try !session("x", kind: "agent_stream", command: ["texo", "claude-tmux-app", "--attach", "y"]).offersTUIView)
        #expect(try !session("x", command: ["texo", "claude-tmux-app"]).offersTUIView)
    }

    @Test func helpersNeverReachActiveOrArchiveLists() throws {
        let panel = try session("p1", kind: "agent_stream", command: ["texo", "claude-tmux-app"])
        let helper = try session("h1", command: ["texo", "claude-tmux-app", "--attach", "p1"],
                                 env: [[Session.tuiViewEnvKey, "p1"]], parent: "p1")
        let archivedHelper = try session("h2", command: ["texo", "claude-tmux-app", "--attach", "p1"],
                                         archived: true, parent: "p1")
        let shell = try session("s1", command: [])
        var index = ActiveSessionIndex()
        index.replace([panel, helper, archivedHelper, shell])
        #expect(index.sessions.map(\.id) == ["p1", "s1"])
        #expect(index.archives.isEmpty && index.archivedIDs.isEmpty && index.localArchivedIDs.isEmpty)
        #expect(index.positions["h1"] == 1 && index.positions["h2"] == 2)
        #expect(index.tuiViewHelperIDs == ["h1", "h2"])

        index.update(helper, position: 1)
        #expect(index.sessions.map(\.id) == ["p1", "s1"])
        index.replace([panel, shell])
        #expect(index.tuiViewHelperIDs.isEmpty, "库存里拿掉之后索引跟着清")

        let nodes = Tree.build(layout: SidebarLayout(), sessions: [panel, helper, shell])
        let ids = nodes.compactMap { node -> String? in if case let .session(s) = node { return s.id }; return nil }
        #expect(!ids.contains("h1") && ids.contains("p1"))
    }
}
