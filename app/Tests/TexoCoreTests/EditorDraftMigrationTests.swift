import Foundation
import TexoCore
import Testing

@Suite("Editor draft migration")
struct EditorDraftMigrationTests {
    private func sandbox() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-draft-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("Drafts and unsaved edits become files; saved files and empty drafts are left alone")
    func migratesDirtyDocuments() throws {
        let root = try sandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EditorDocumentStore(url: root.appendingPathComponent("editor-documents.json"))
        let documents = root.appendingPathComponent("documents", isDirectory: true)
        let original = root.appendingPathComponent("notes.md")
        try "磁盘上的".write(to: original, atomically: true, encoding: .utf8)
        let saved = root.appendingPathComponent("saved.md")
        try "存过的".write(to: saved, atomically: true, encoding: .utf8)
        try store.saveLedger(EditorLedger(documents: [
            EditorDocument(content: "# 周报草稿\n正文"),
            EditorDocument(content: ""),
            EditorDocument(content: "手上改的", filePath: original.path, savedContent: "磁盘上的"),
            EditorDocument(content: "存过的", filePath: saved.path, savedContent: "存过的"),
        ]))

        let outcome = EditorDraftMigration.run(store: store, documents: documents)
        #expect(outcome.error == nil)
        #expect(outcome.written.map { ($0 as NSString).lastPathComponent } == ["周报草稿.md", "notes（未保存的修改）.md"])
        #expect(try String(contentsOf: documents.appendingPathComponent("周报草稿.md"), encoding: .utf8) == "# 周报草稿\n正文")
        #expect(try String(contentsOf: documents.appendingPathComponent("notes（未保存的修改）.md"), encoding: .utf8) == "手上改的")
        #expect(try String(contentsOf: original, encoding: .utf8) == "磁盘上的")
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
        #expect(outcome.ledgerMovedTo.map { FileManager.default.fileExists(atPath: $0) } == true)

        #expect(EditorDraftMigration.run(store: store, documents: documents) == .init())
    }

    @Test("Existing names get a number instead of being overwritten")
    func keepsExistingFiles() throws {
        let root = try sandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EditorDocumentStore(url: root.appendingPathComponent("editor-documents.json"))
        let documents = root.appendingPathComponent("documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try "早就有的".write(to: documents.appendingPathComponent("未命名.md"), atomically: true, encoding: .utf8)
        try store.saveLedger(EditorLedger(documents: [EditorDocument(title: "未命名", content: "随手记"), EditorDocument(content: "   \n")]))

        let outcome = EditorDraftMigration.run(store: store, documents: documents)
        #expect(outcome.written.map { ($0 as NSString).lastPathComponent } == ["未命名 2.md"])
        #expect(try String(contentsOf: documents.appendingPathComponent("未命名.md"), encoding: .utf8) == "早就有的")
        #expect(try String(contentsOf: documents.appendingPathComponent("未命名 2.md"), encoding: .utf8) == "随手记")
    }

    @Test("A ledger that cannot be read is left in place")
    func leavesUnreadableLedger() throws {
        let root = try sandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EditorDocumentStore(url: root.appendingPathComponent("editor-documents.json"))
        try Data("{坏的".utf8).write(to: store.url)
        let outcome = EditorDraftMigration.run(store: store, documents: root.appendingPathComponent("documents"))
        #expect(outcome.error != nil)
        #expect(outcome.written.isEmpty)
        #expect(FileManager.default.fileExists(atPath: store.url.path))
    }
}
