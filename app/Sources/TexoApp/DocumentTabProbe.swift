import AppKit
import TexoCore

///
enum DocumentTabProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }
        func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-doctab-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let notes = directory.appendingPathComponent("notes.md")
        try? "# 旧\n".write(to: notes, atomically: true, encoding: .utf8)
        guard let document = MarkdownDocumentModel.document(for: notes.path) else {
            check(false, "能写的 Markdown 文件进就地编辑", "拿到 nil")
            return false
        }
        check(document.mode == .livePreview, "Markdown 默认按排好的样子编辑", "\(document.mode)")
        document.update("# 新\n正文")
        check(document.status == .editing, "改了之后标成编辑中", "\(document.status)")
        document.flush()
        check(read(notes) == "# 新\n正文", "存盘后文件就是新内容", read(notes) ?? "读不到")
        check(document.status == .saved, "存完标成已保存", "\(document.status)")
        check(MarkdownDocumentModel.document(for: notes.path) === document, "同一条路径拿到同一份（切 tab 不丢光标和撤销）")

        let big = directory.appendingPathComponent("big.md")
        let text = String(repeating: "一行正文 0123456789\n", count: 20_000)
        try? text.write(to: big, atomically: true, encoding: .utf8)
        let bigDocument = MarkdownDocumentModel.document(for: big.path)
        check(text.utf8.count > Files.previewLimit, "样本比预览上限大", "\(text.utf8.count)")
        check(bigDocument?.content.utf8.count == text.utf8.count, "比预览上限大的文件读的是全文",
              "\(bigDocument?.content.utf8.count ?? -1) / \(text.utf8.count)")
        bigDocument?.update(text + "末尾")
        bigDocument?.flush()
        check(read(big)?.utf8.count == (text + "末尾").utf8.count, "写回去不截断", "\(read(big)?.utf8.count ?? -1)")

        try? "# 别人改的\n".write(to: notes, atomically: true, encoding: .utf8)
        document.reloadFromDiskIfClean()
        check(document.content == "# 别人改的\n", "手上没有没存的改动时，收下磁盘上的新内容", document.content)
        document.update("我在打字")
        try? "# 又被改了\n".write(to: notes, atomically: true, encoding: .utf8)
        document.reloadFromDiskIfClean()
        check(document.content == "我在打字", "手上有没存的改动时，不被磁盘上的内容盖掉", document.content)
        document.flush()
        check(read(notes) == "我在打字", "存盘以手上的为准", read(notes) ?? "读不到")

        let locked = directory.appendingPathComponent("locked.md")
        try? "只读".write(to: locked, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: locked.path)
        check(MarkdownDocumentModel.document(for: locked.path) == nil, "只读文件不进就地编辑（退回只读预览）")
        let plain = directory.appendingPathComponent("plain.txt")
        try? "纯文本".write(to: plain, atomically: true, encoding: .utf8)
        check(MarkdownDocumentModel.document(for: plain.path)?.mode == .source, "非 Markdown 文本用源码模式")
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path)

        let store = EditorDocumentStore(url: directory.appendingPathComponent("editor-documents.json"))
        let documents = directory.appendingPathComponent("documents", isDirectory: true)
        let bound = directory.appendingPathComponent("bound.md")
        try? "磁盘上的".write(to: bound, atomically: true, encoding: .utf8)
        try? FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try? "早就有的".write(to: documents.appendingPathComponent("周报草稿.md"), atomically: true, encoding: .utf8)
        try? store.saveLedger(EditorLedger(documents: [
            EditorDocument(content: "# 周报草稿\n正文"),
            EditorDocument(content: "  \n"),
            EditorDocument(content: "手上改的", filePath: bound.path, savedContent: "磁盘上的"),
            EditorDocument(content: "存过的", filePath: notes.path, savedContent: "存过的"),
        ]))
        let outcome = EditorDraftMigration.run(store: store, documents: documents)
        let names = outcome.written.map { ($0 as NSString).lastPathComponent }
        check(outcome.error == nil && names == ["周报草稿 2.md", "bound（未保存的修改）.md"],
              "浮窗草稿和没存的改动各写成一份文件，同名不覆盖、空白草稿不占文件", "\(names) \(outcome.error ?? "")")
        check(read(documents.appendingPathComponent("周报草稿 2.md")) == "# 周报草稿\n正文"
                && read(documents.appendingPathComponent("周报草稿.md")) == "早就有的",
              "草稿内容原样落盘，原有同名文件不动")
        check(read(bound) == "磁盘上的", "绑了文件的草稿不写回原文件")
        check(!FileManager.default.fileExists(atPath: store.url.path)
                && outcome.ledgerMovedTo.map { FileManager.default.fileExists(atPath: $0) } == true,
              "账本改名留底，不删")
        check(EditorDraftMigration.run(store: store, documents: documents) == .init(), "迁过一次，再跑什么都不做")

        check(FleetQuotaLevel.of(remaining: 41, fresh: true) == .normal
                && FleetQuotaLevel.of(remaining: 40, fresh: true) == .near
                && FleetQuotaLevel.of(remaining: 10, fresh: true) == .low
                && FleetQuotaLevel.of(remaining: 90, fresh: false) == .stale,
              "额度三档：已用 <60% 主色、60–90% 接近上限、≥90% 快用完，过期灰")
        return ok
    }
}
