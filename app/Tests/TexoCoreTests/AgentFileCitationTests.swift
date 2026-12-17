import Foundation
import Testing
@testable import TexoCore

@Suite("Agent 文件引用")
struct AgentFileCitationTests {
    @Test func screenshotReference() throws {
        let path = "/Users/demo/projects/demo/workstation/.work-state/evidence/update-data-service-mapping-20261015/石墨表格数据冲突说明.docx"
        let citation = try #require(AgentFileCitation.parse(":codex-file-citation{path=\"\(path)\" purpose=\"output\"}"))
        #expect(citation.path == path)
        #expect(citation.name == "石墨表格数据冲突说明.docx")
        #expect(citation.url.isFileURL && citation.url.path == path)
        let rendered = try AttributedString(markdown: citation.markdown)
        #expect(String(rendered.characters) == citation.name)
        #expect(rendered.runs.first?.link == citation.url)
    }

    @Test func escapedPathsAndAttributeOrder() throws {
        let path = "/tmp/中文 空格_[核对](v2_&amp;\"\\.DOCX"
        let encoded = String(decoding: try JSONEncoder().encode(path), as: UTF8.self)
        let citation = try #require(AgentFileCitation.parse(":codex-file-citation{purpose=\"output\" path = \(encoded)}"))
        #expect(citation.path == path)
        let rendered = try AttributedString(markdown: citation.markdown)
        #expect(String(rendered.characters) == citation.name)
        #expect(rendered.runs.first?.link?.path == path)
    }

    @Test func incompleteOrInvalidReferencesStayText() {
        for text in [
            ":codex-file-citation{path=\"/tmp/a.docx\"",
            ":codex-file-citation{path=\"/tmp/a.docx}",
            ":codex-file-citation{path=\"https://example.com/a.docx\"}",
            ":codex-file-citation{path=\"relative.docx\"}",
            ":codex-file-citation{path=\"/tmp/a\\u0000.docx\"}",
            ":codex-file-citation{path=\"/tmp/a\\n.docx\"}",
            ":codex-file-citation{path=\"/tmp/a.docx\" path=\"/tmp/b.docx\"}",
            ":codex-file-citation{path=\"/tmp/a.docx\"purpose=\"output\"}",
            "`:codex-file-citation{path=\"/tmp/a.docx\"}`",
            ":codex-file-citation{path=\"/tmp/a.docx\"} tail",
        ] { #expect(AgentFileCitation.parse(text) == nil, "\(text)") }
    }
}
