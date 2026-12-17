import Foundation
import Testing

@testable import TexoCore

@Suite("Session 乐观改名与默认标题")
struct SessionRenameTests {
    private func decodeSession(_ json: [String: Any]) throws -> Session {
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(Session.self, from: data)
    }

    @Test("sanitizeTitle 过滤控制字符、截断 200 字符并去首尾空白")
    func sanitizeTitleMatchesRustContract() {
        #expect(Session.sanitizeTitle("  侧边栏\nTab\t改名  ") == "侧边栏Tab改名")
        let long = String(repeating: "测", count: 240)
        #expect(Session.sanitizeTitle(long).count == 200)
        #expect(Session.sanitizeTitle(" \n\t ").isEmpty)
    }

    @Test("defaultTitle 覆盖五类 SessionKind 并与 Rust Workspace::default_title 一致")
    func defaultTitleMatchesAllKinds() {
        #expect(Session.defaultTitle(for: .terminal(command: ["/bin/zsh"], cwd: "/tmp", env: [], login: true)) == "zsh")
        #expect(Session.defaultTitle(for: .terminal(command: [], cwd: "/tmp", env: [], login: true)) == "shell")
        #expect(Session.defaultTitle(for: .web(url: "https://example.com/docs", profile: nil)) == "https://example.com/docs")
        #expect(Session.defaultTitle(for: .file(path: "/Users/test/workspace")) == "workspace")
        #expect(Session.defaultTitle(for: .file(path: "/")) == "/")
        #expect(Session.defaultTitle(for: .page(page: "playlist")) == "playlist")
        #expect(Session.defaultTitle(for: .agentStream(command: ["/usr/local/bin/texo-agent", "--stdio"], cwd: "/tmp", env: [], login: true)) == "texo-agent")
    }

    @Test("applyingRename 在手动命名与恢复自动命名间切换")
    func applyingRenameTransitionsCleanly() throws {
        let session = try decodeSession([
            "id": "s1",
            "kind": "agent_stream",
            "command": ["/opt/bin/texo-agent", "--stdio"],
            "cwd": "/tmp",
            "title": "texo-agent",
            "renamed": false,
            "task": "实现乐观更新",
            "state": "idle",
            "liveness": "restorable",
            "created_at": 1,
        ])
        #expect(session.displayName == "实现乐观更新")

        let manual = session.applyingRename("侧边栏优化")
        #expect(manual.renamed)
        #expect(manual.title == "侧边栏优化")
        #expect(manual.displayName == "侧边栏优化")

        let automatic = manual.applyingRename(nil)
        #expect(!automatic.renamed)
        #expect(automatic.title == "texo-agent")
        #expect(automatic.displayName == "实现乐观更新")
    }
}
