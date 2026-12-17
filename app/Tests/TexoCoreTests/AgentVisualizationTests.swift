import Foundation
import Testing
@testable import TexoCore

@Suite("Agent HTML 预览")
struct AgentVisualizationTests {
    private func directive(_ json: String) -> String { "\u{e200}visualize\u{e202}\(json)\u{e201}" }

    @Test func references() throws {
        let source = try #require(AgentVisualization.parse(directive(#"{"path":"/tmp/中文 空格.html","mode":"wide"}"#)))
        #expect(source.path == "/tmp/中文 空格.html")
        #expect(source.wide)
        #expect(source.url.path == source.path)
        #expect(AgentVisualization.parse(directive(#"{"path":"/tmp/a.htm"}"#))?.wide == false)
    }

    @Test func invalidReferencesRemainText() {
        for json in [#"{}"#, #"{"path":42}"#, #"{"path":"https://example.com/a.html"}"#,
                     #"{"path":"a.html"}"#, #"{"path":"/tmp/key.txt"}"#,
                     #"{"path":"/tmp/a\u0000.html"}"#, #"{"path":"/tmp/a.html""#] {
            #expect(AgentVisualization.parse(directive(json)) == nil)
        }
        let valid = directive(#"{"path":"/tmp/a.html"}"#)
        #expect(AgentVisualization.parse(String(valid.dropLast())) == nil)
        #expect(AgentVisualization.parse("`" + valid + "`") == nil)
        #expect(AgentVisualization.parse("before " + valid) == nil)
        #expect(AgentVisualization.parse(valid + " after") == nil)
    }

    @Test func readsCurrentFileAndReportsFailures() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("预览.html")
        let json = String(data: try JSONSerialization.data(withJSONObject: ["path": file.path]), encoding: .utf8)!
        let source = try #require(AgentVisualization.parse(directive(json)))
        #expect(throws: (any Error).self) { try source.readHTML() }
        try "<button>一</button>".write(to: file, atomically: true, encoding: .utf8)
        #expect(try source.readHTML() == "<button>一</button>")
        try "<button>二</button>".write(to: file, atomically: true, encoding: .utf8)
        #expect(try source.readHTML() == "<button>二</button>")
        try Data([0xff, 0xfe]).write(to: file)
        #expect(throws: (any Error).self) { try source.readHTML() }
        try Data(repeating: 65, count: 8 * 1024 * 1024 + 1).write(to: file)
        #expect(throws: (any Error).self) { try source.readHTML() }
    }
}
