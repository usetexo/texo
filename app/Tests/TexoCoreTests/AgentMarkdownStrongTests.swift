import Foundation
import Testing
@testable import TexoCore

@Suite("CJK Markdown strong emphasis")
struct AgentMarkdownStrongTests {
    private func parse(_ source: String) throws -> AttributedString {
        let parsed = try AttributedString(
            markdown: source,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                           failurePolicy: .returnPartiallyParsedIfPossible))
        return AgentMarkdownStrong.repair(parsed, source: source)
    }

    private func strong(_ text: AttributedString) -> String {
        text.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
            .map { String(text[$0.range].characters) }.joined()
    }

    @Test func screenshotDateWithBothParenthesisStyles() throws {
        for date in ["昨天（11 月 2 日，北京时间）", "昨天 (11 月 2 日，北京时间)"] {
            let result = try parse("按**\(date)**归类，最明显的结果是：")
            #expect(String(result.characters) == "按\(date)归类，最明显的结果是：")
            #expect(strong(result) == date)
        }
    }

    @Test func openingAndClosingPunctuation() throws {
        for body in ["“昨天”", "（北京时间）", "《西游记》", "**普通粗体**"] {
            let result = try parse("按**\(body)**归类")
            if body == "**普通粗体**" {
                // Four-star runs stay under the standard parser's rules.
                #expect(strong(result) == "普通粗体")
            } else {
                #expect(String(result.characters) == "按\(body)归类")
                #expect(strong(result) == body)
            }
        }
        let quoted = try parse("按**“昨天”**和**“今天”**归类")
        #expect(String(quoted.characters) == "按“昨天”和“今天”归类")
        #expect(strong(quoted) == "“昨天”“今天”")
    }

    @Test func preservesNestedInlineStylesAndLinks() throws {
        let result = try parse("按**昨天（`代码`和*斜体*）**归类")
        #expect(String(result.characters) == "按昨天（代码和斜体）归类")
        #expect(strong(result) == "昨天（代码和斜体）")
        #expect(result.runs.contains { result[$0.range].characters.elementsEqual("代码")
            && $0.inlinePresentationIntent?.contains(.code) == true })
        #expect(result.runs.contains { result[$0.range].characters.elementsEqual("斜体")
            && $0.inlinePresentationIntent?.contains(.emphasized) == true })

        let linked = try parse("按**[昨天](https://example.com/a?x=1&y=2)**归类")
        #expect(String(linked.characters) == "按昨天归类")
        #expect(strong(linked) == "昨天")
        #expect(linked.runs.contains { $0.link?.absoluteString == "https://example.com/a?x=1&y=2" })
    }

    @Test func codeEscapesAndEntitiesRemainLiteral() throws {
        for source in [#"按\*\*昨天）\*\*归类"#, "`按**昨天）**归类`",
                       "``按**昨天）**归类``", "按&#42;&#42;昨天）&#42;&#42;归类"] {
            let result = try parse(source)
            #expect(String(result.characters) == "按**昨天）**归类")
            #expect(strong(result).isEmpty)
        }
        let mixed = try parse(#"\*\*字面\*\*，按**昨天）**归类"#)
        #expect(String(mixed.characters) == "**字面**，按昨天）归类")
        #expect(strong(mixed) == "昨天）")
        let escapedClosing = try parse(#"按**昨天）\*\*归类"#)
        #expect(String(escapedClosing.characters) == "按**昨天）**归类")
        #expect(strong(escapedClosing).isEmpty)
    }

    @Test func incompleteAndWhitespaceDelimitedMarkupStaysLiteral() throws {
        for source in ["按**（昨天）归类", "按** 昨天）**归类", "按**昨天） **归类",
                       "按__昨天）__归类", "a**(word)**b", "昨天）**归类"] {
            let result = try parse(source)
            #expect(String(result.characters) == source)
            #expect(strong(result).isEmpty)
        }
    }

    @Test func ordinaryEmphasisAndPrivateUseCharactersArePreserved() throws {
        let source = "**普通粗体** 和 *斜体*，按**“昨天\u{E000}”**归类\n下一行"
        let result = try parse(source)
        #expect(String(result.characters) == "普通粗体 和 斜体，按“昨天\u{E000}”归类\n下一行")
        #expect(strong(result) == "普通粗体“昨天\u{E000}”")
        #expect(!String(result.characters).unicodeScalars.contains("\u{E001}"))
    }

    @Test func destinationAndAutolinkBytesAreUnchanged() throws {
        let source = "[链接](https://example.com/按**昨天）**归类) 和 https://example.com/按**昨天）**归类"
        let native = try AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        let result = AgentMarkdownStrong.repair(native, source: source)
        #expect(result == native)
    }
}
