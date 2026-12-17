import TexoCore
import Foundation
import Testing

@Suite("Markdown Editor Core")
struct MarkdownEditorTests {
    @Test("Syntax highlighter classifies headings, lists, tasks, quotes, code fences and rules")
    func syntaxHighlighterBlocks() {
        let doc = """
        # Title One
        ## Subtitle
        > Quoted line
        - Bullet item
        1. Ordered item
        - [ ] Open task
        - [x] Done task
        ```swift
        # not a heading inside code
        **not bold**
        ```
        ---
        | Col A | Col B |
        """
        let plan = MarkdownSyntaxHighlighter.parse(doc)
        #expect(plan.blocks.count == 13)

        if case let .heading(level, _) = plan.blocks[0].kind {
            #expect(level == 1)
        } else { Issue.record("Expected H1") }

        if case let .heading(level, _) = plan.blocks[1].kind {
            #expect(level == 2)
        } else { Issue.record("Expected H2") }

        if case .blockquote = plan.blocks[2].kind {} else { Issue.record("Expected blockquote") }
        if case .bulletList = plan.blocks[3].kind {} else { Issue.record("Expected bulletList") }
        if case .orderedList = plan.blocks[4].kind {} else { Issue.record("Expected orderedList") }

        if case let .taskList(_, _, checked, _) = plan.blocks[5].kind {
            #expect(checked == false)
        } else { Issue.record("Expected unchecked task") }

        if case let .taskList(_, _, checked, _) = plan.blocks[6].kind {
            #expect(checked == true)
        } else { Issue.record("Expected checked task") }

        if case let .codeFence(opening, lang) = plan.blocks[7].kind {
            #expect(opening == true)
            #expect(lang == "swift")
        } else { Issue.record("Expected opening fence") }

        #expect(plan.blocks[8].kind == .codeLine)
        #expect(plan.blocks[9].kind == .codeLine)
        if case let .codeFence(opening, _) = plan.blocks[10].kind {
            #expect(opening == false)
        } else { Issue.record("Expected closing fence") }

        #expect(plan.blocks[11].kind == .horizontalRule)
        #expect(plan.blocks[12].kind == .tableRow)

        // Code block lines must not generate inline markdown spans.
        #expect(plan.inlines.isEmpty)
        #expect(plan.decorations.contains { $0.kind == .codeBlock })
        #expect(plan.decorations.contains { $0.kind == .blockquote })
        #expect(plan.decorations.contains { $0.kind == .horizontalRule })
    }

    @Test("Syntax highlighter parses inline styles with CJK and emoji UTF-16 ranges")
    func syntaxHighlighterInlines() {
        let text = "你好 **加粗** 和 *斜体* 以及 ~~删除~~、`code`、==高亮==、[链接](https://example.com) 🚀 foo_bar_baz"
        let ns = text as NSString
        let plan = MarkdownSyntaxHighlighter.parse(text)

        let kinds = plan.inlines.map(\.kind)
        #expect(kinds.contains(.bold))
        #expect(kinds.contains(.italic))
        #expect(kinds.contains(.strikethrough))
        #expect(kinds.contains(.inlineCode))
        #expect(kinds.contains(.highlight))
        #expect(kinds.contains(.link(url: "https://example.com")))
        // foo_bar_baz must not be treated as italic
        #expect(plan.inlines.count == 6)

        for span in plan.inlines {
            #expect(NSMaxRange(span.fullRange) <= ns.length)
            #expect(NSMaxRange(span.contentRange) <= ns.length)
        }
        let link = plan.inlines.first { if case .link = $0.kind { true } else { false } }!
        #expect(ns.substring(with: link.contentRange) == "链接")
    }

    @Test("Inline formatting commands wrap and unwrap cleanly")
    func inlineFormattingToggle() {
        let source = "hello world"
        let sel = NSRange(location: 6, length: 5) // "world"
        let bolded = MarkdownEditorCommands.apply(.bold, to: source, selection: sel)
        #expect(bolded.text == "hello **world**")
        #expect((bolded.text as NSString).substring(with: bolded.selectedRange) == "world")

        // Applying again unwraps surrounding markers
        let unbolded = MarkdownEditorCommands.apply(.bold, to: bolded.text, selection: bolded.selectedRange)
        #expect(unbolded.text == "hello world")
        #expect(unbolded.selectedRange == sel)

        // Empty selection inserts pair and centers cursor
        let emptyCode = MarkdownEditorCommands.apply(.inlineCode, to: "abc", selection: NSRange(location: 3, length: 0))
        #expect(emptyCode.text == "abc``")
        #expect(emptyCode.selectedRange == NSRange(location: 4, length: 0))
    }

    @Test("Block formatting commands handle headings, lists, links, and checkboxes")
    func blockFormattingAndCheckboxes() {
        let h1 = MarkdownEditorCommands.apply(.heading(1), to: "Intro", selection: NSRange(location: 2, length: 0))
        #expect(h1.text == "# Intro")
        // Re-applying same heading level clears it back to paragraph
        let cleared = MarkdownEditorCommands.apply(.heading(1), to: h1.text, selection: NSRange(location: 3, length: 0))
        #expect(cleared.text == "Intro")

        // Ordered list across multiple lines
        let lines = "first\nsecond"
        let ordered = MarkdownEditorCommands.apply(.orderedList, to: lines, selection: NSRange(location: 0, length: (lines as NSString).length))
        #expect(ordered.text == "1. first\n2. second")

        // Link with URL selected
        let urlText = "https://ctx.dev"
        let linked = MarkdownEditorCommands.apply(.link, to: urlText, selection: NSRange(location: 0, length: (urlText as NSString).length))
        #expect(linked.text == "[](https://ctx.dev)")
        #expect(linked.selectedRange == NSRange(location: 1, length: 0))

        // Task toggle
        let task = "- [ ] ship editor"
        let toggled = MarkdownEditorCommands.toggleTaskAtOffset(2, in: task)
        #expect(toggled?.text == "- [x] ship editor")
        let untoggled = MarkdownEditorCommands.toggleTaskAtOffset(2, in: toggled!.text)
        #expect(untoggled?.text == "- [ ] ship editor")
    }

    @Test("Smart Enter continues lists, increments ordered lists, and exits on empty item")
    func smartNewlineAndIndent() {
        let bullet = "- item one"
        let nextBullet = MarkdownEditorCommands.handleNewline(
            in: bullet, selection: NSRange(location: (bullet as NSString).length, length: 0))
        #expect(nextBullet?.text == "- item one\n- ")

        let emptyBullet = "- "
        let exited = MarkdownEditorCommands.handleNewline(
            in: emptyBullet, selection: NSRange(location: 2, length: 0))
        #expect(exited?.text == "")

        let ordered = "1. alpha"
        let nextOrdered = MarkdownEditorCommands.handleNewline(
            in: ordered, selection: NSRange(location: (ordered as NSString).length, length: 0))
        #expect(nextOrdered?.text == "1. alpha\n2. ")

        let task = "  - [x] done"
        let nextTask = MarkdownEditorCommands.handleNewline(
            in: task, selection: NSRange(location: (task as NSString).length, length: 0))
        #expect(nextTask?.text == "  - [x] done\n  - [ ] ")

        // Indent and outdent
        let indented = MarkdownEditorCommands.handleIndent(in: "- a\n- b", selection: NSRange(location: 0, length: 7), outdent: false)
        #expect(indented?.text == "  - a\n  - b")
        let outdented = MarkdownEditorCommands.handleIndent(in: indented!.text, selection: indented!.selectedRange, outdent: true)
        #expect(outdented?.text == "- a\n- b")
    }

    @Test("EditorDocumentStore persists ledger atomically and reads/writes local files")
    func documentStoreRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-editor-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = EditorDocumentStore(url: dir.appendingPathComponent("editor-documents.json"))
        #expect(try store.loadLedger().documents.isEmpty)

        var doc = EditorDocument(content: "# Hello\n\nBody text", mode: .livePreview)
        #expect(doc.displayTitle == "Hello")
        #expect(doc.isDirty == true)
        #expect(doc.hasUnsavedFileChanges == false)

        let localFile = dir.appendingPathComponent("notes.md").path
        try store.writeLocalFile(doc.content, to: localFile)
        #expect(try store.readLocalFile(at: localFile) == doc.content)

        doc.filePath = localFile
        doc.savedContent = doc.content
        #expect(doc.displayTitle == "notes.md")
        #expect(doc.hasUnsavedFileChanges == false)

        let ledger = EditorLedger(documents: [doc], selectedID: doc.id)
        try store.saveLedger(ledger)
        let reloaded = try store.loadLedger()
        #expect(reloaded.documents.count == 1)
        #expect(reloaded.selectedID == doc.id)
        #expect(reloaded.documents.first?.content == doc.content)
        #expect(reloaded.documents.first?.filePath == localFile)
    }

    @Test("Editor stats count CJK characters and Latin words accurately")
    func editorStats() {
        let stats = MarkdownEditorStats.compute("Hello 世界\n第二行 test")
        #expect(stats.words == 7) // Count Hello and test once each, plus each of the five CJK characters (1 + 2 + 3 + 1).
        #expect(stats.lines == 2)
        #expect(stats.characters == 17)
    }
}
