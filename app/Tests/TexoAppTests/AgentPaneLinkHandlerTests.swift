import AppKit
import Foundation
import Testing
@testable import TexoApp
import TexoCore

@MainActor
struct AgentPaneLinkHandlerTests {
    private func feed(_ model: AgentStreamModel, _ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        model.ingestForProbe(String(decoding: data, as: UTF8.self))
    }

    private func proseViews(in root: NSView) -> [AgentProseTextView] {
        var found: [AgentProseTextView] = []
        if let prose = root as? AgentProseTextView {
            found.append(prose)
        }
        for child in root.subviews {
            found.append(contentsOf: proseViews(in: child))
        }
        return found
    }

    private func linkAttributes(in view: AgentProseTextView) -> [(url: URL, location: Int)] {
        guard let storage = view.textStorage, storage.length > 0 else { return [] }
        var links: [(URL, Int)] = []
        storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if let url = value as? URL {
                links.append((url, range.location))
            } else if let raw = value as? String, let url = URL(string: raw) {
                links.append((url, range.location))
            }
        }
        return links
    }

    @Test func relativeLinksReachOpenURLHandlerAssignedAfterPaneInitAndReassignment() async throws {
        _ = NSApplication.shared
        let model = AgentStreamModel(probeSessionID: "pane-link-handler", agentTool: "codex")
        defer { model.detach() }
        model.paneGate.setVisible(true)

        let mixedMarkdown = """
        | 检查项 | 实测结果 |
        |---|---|
        | 布局 | 全部通过 |

        [渲染快照总览](./texo-site/.astro/gallery-qa/webkit-offline/approved/index.html) · [验收报告](./texo-site/.astro/gallery-qa/webkit-offline/approved/REPORT.md) · [逐组数据](./texo-site/.astro/gallery-qa/webkit-offline/approved/evidence/matrix.tsv)
        """
        try feed(model, ["seq": 1, "type": "session_started", "agent": "codex", "cwd": "/tmp", "capabilities": ["prompt"]])
        try feed(model, ["seq": 2, "type": "assistant_message", "item": "m1", "text": mixedMarkdown])
        try feed(model, ["seq": 3, "type": "assistant_message", "item": "m2", "text": "单段链接 [说明](./notes.md)"])

        let frame = NSRect(x: -14000, y: -14000, width: 760, height: 640)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let pane = AgentStreamPaneNSView(model: model)
        defer { pane.stop() }
        pane.frame = NSRect(origin: .zero, size: frame.size)
        window.contentView = pane
        window.setFrameOrigin(frame.origin)
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        var firstBatch: [String] = []
        pane.openURLHandler = { url in
            firstBatch.append(url.absoluteString)
        }

        pane.layoutSubtreeIfNeeded()
        pane.displayIfNeeded()
        for _ in 0..<100 where proseViews(in: pane).isEmpty {
            try await Task.sleep(for: .milliseconds(25))
            pane.layoutSubtreeIfNeeded()
            pane.displayIfNeeded()
        }
        try #require(!proseViews(in: pane).isEmpty, "entries=\(model.transcriptEntries.count) messages=\(model.messages.count)")

        let views = proseViews(in: pane)
        let links = views.flatMap { view in
            linkAttributes(in: view).map { (view: view, url: $0.url, location: $0.location) }
        }
        let expected = [
            "./texo-site/.astro/gallery-qa/webkit-offline/approved/index.html",
            "./texo-site/.astro/gallery-qa/webkit-offline/approved/REPORT.md",
            "./texo-site/.astro/gallery-qa/webkit-offline/approved/evidence/matrix.tsv",
            "./notes.md",
        ]
        try #require(links.map(\.url.absoluteString) == expected)

        for item in links {
            item.view.clicked(onLink: item.url, at: item.location)
        }
        #expect(firstBatch == expected)

        var secondBatch: [String] = []
        pane.openURLHandler = { url in
            secondBatch.append(url.absoluteString)
        }
        for item in links {
            item.view.clicked(onLink: item.url, at: item.location)
        }
        #expect(secondBatch == expected)
    }

    @Test func dynamicRemoteFilesForwardsToUpdatedReader() async throws {
        struct StubRemoteFiles: RemoteFileReading {
            let payload: Data
            func data(remote: String, path: String, limit: Int) async throws -> Data { payload }
            func attachment(remote: String, session: String, name: String, limit: Int) async throws -> Data { payload }
        }

        let proxy = DynamicRemoteFiles()
        await #expect(throws: (any Error).self) {
            _ = try await proxy.data(remote: "demo-agent", path: "/tmp/a.png", limit: 64)
        }
        proxy.current = StubRemoteFiles(payload: Data("ok".utf8))
        let bytes = try await proxy.data(remote: "demo-agent", path: "/tmp/a.png", limit: 64)
        #expect(bytes == Data("ok".utf8))
    }
}
