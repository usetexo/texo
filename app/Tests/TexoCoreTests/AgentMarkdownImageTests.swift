import Foundation
import Testing
@testable import TexoCore

@Suite("Agent Markdown 图片")
struct AgentMarkdownImageTests {
    @Test func parsesMarkdownDestinations() throws {
        let source = try #require(AgentMarkdownImage.parse("![飞书授权二维码](/tmp/qr.png)"))
        #expect(source.name == "飞书授权二维码")
        #expect(try source.resolvedURL(directory: nil, remote: nil).path == "/tmp/qr.png")
        let spaced = try #require(AgentMarkdownImage.parse("![中文](</tmp/中文 空格.png> \"标题\")"))
        #expect(try spaced.resolvedURL(directory: nil, remote: nil).path == "/tmp/中文 空格.png")
        let brackets = try #require(AgentMarkdownImage.parse("![图](/tmp/a_(b).png)"))
        #expect(try brackets.resolvedURL(directory: nil, remote: nil).path == "/tmp/a_(b).png")
        #expect(AgentMarkdownImage.parse("![](/tmp/qr.png)")?.name == "qr.png")
        #expect(AgentMarkdownImage.parse("![图](file:///tmp/a%20b.png)")?.destination.path == "/tmp/a b.png")
    }

    @Test func incompleteAndInlineTextStayText() {
        for text in ["![图](/tmp/qr.png", "`![图](/tmp/qr.png)`", "前文 ![图](/tmp/qr.png)",
                     "![图](/tmp/qr.png) 后文", "![图](/tmp/qr.png) ![图](/tmp/qr.png)", "[链接](/tmp/qr.png)"] {
            #expect(AgentMarkdownImage.parse(text) == nil)
        }
    }

    @Test func resolvesRelativePathsWithoutReadingAnotherMachine() throws {
        let relative = try #require(AgentMarkdownImage.parse("![图](./images/qr.png)"))
        #expect(try relative.resolvedURL(directory: "/tmp/project", remote: nil).path == "/tmp/project/images/qr.png")
        #expect(throws: (any Error).self) { try relative.resolvedURL(directory: nil, remote: nil) }
        let local = try #require(AgentMarkdownImage.parse("![图](/tmp/qr.png)"))
        #expect(throws: (any Error).self) { try local.resolvedURL(directory: nil, remote: "build-host") }
        let network = try #require(AgentMarkdownImage.parse("![图](https://example.com/qr.png)"))
        #expect(try network.resolvedURL(directory: nil, remote: "build-host").scheme == "https")
        let invalid = try #require(AgentMarkdownImage.parse("![图](javascript:alert)"))
        #expect(throws: (any Error).self) { try invalid.resolvedURL(directory: nil, remote: nil) }
    }

    @Test func readsRegularFilesWithSizeLimit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("qr.png")
        #expect(throws: (any Error).self) { try AgentMarkdownImage.readLocalData(file) }
        #expect(throws: (any Error).self) { try AgentMarkdownImage.readLocalData(root) }
        let small = Data([1, 2, 3])
        try small.write(to: file)
        #expect(try AgentMarkdownImage.readLocalData(file) == small)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(AgentMarkdownImage.byteLimit + 1))
        try handle.close()
        #expect(throws: (any Error).self) { try AgentMarkdownImage.readLocalData(file) }
    }
}
