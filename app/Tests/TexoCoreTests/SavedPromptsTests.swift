import Foundation
import Testing
@testable import TexoCore

@Suite("常用 prompt", .serialized)
@MainActor
struct SavedPromptsTests {
    private func withLibrary(_ body: (SavedPromptLibrary, URL) throws -> Void) throws {
        // Foundation can return the login volume even when a headless runner supplies
        // a private, unlocked test volume in TMPDIR. Keep all generated prompts there.
        let temporaryDirectory = ProcessInfo.processInfo.environment["TMPDIR"]
            .flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
            ?? FileManager.default.temporaryDirectory
        let root = temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("saved-prompts.json")
        try body(SavedPromptLibrary(url: url), url)
    }

    @Test func roundTripEditAndDeleteKeepIdentityAndExactMultilineContent() throws {
        try withLibrary { library, url in
            #expect(library.loadError == nil && library.prompts.isEmpty)
            let text = "  检查代码\n\n```swift\nprint(\"你好\")\n```\n"
            let id = try library.save(title: "  代码检查  ", text: text)
            let other = try library.save(title: "总结", text: "总结本轮改动")
            #expect(try library.save(title: "代码检查", text: text) == id)
            let restored = SavedPromptLibrary(url: url)
            #expect(restored.loadError == nil && restored.prompts.map(\.id) == [other, id])
            #expect(restored.prompts.last?.text == text)
            try restored.save(id: id, title: "Review", text: "先检查\n再修改\n")
            #expect(restored.prompts.last == SavedPrompt(id: id, title: "Review", text: "先检查\n再修改\n"))
            try restored.delete(other)
            #expect(SavedPromptLibrary(url: url).prompts == restored.prompts)
        }
    }

    @Test func reusePreservesDraftAndPromptWhitespace() {
        let prompt = SavedPrompt(title: "检查", text: "  review\n")
        #expect(prompt.appending(to: "") == "  review\n")
        #expect(prompt.appending(to: "已有草稿") == "已有草稿\n\n  review\n")
        #expect(prompt.appending(to: "已有草稿\n") == "已有草稿\n\n  review\n")
        #expect(prompt.appending(to: "已有草稿\n\n") == "已有草稿\n\n  review\n")
    }

    @Test func unnamedPromptsDeriveLabelsAndKeepTheExistingFormat() throws {
        try withLibrary { library, url in
            let opening = String(repeating: "🎯", count: 45)
            let body = " \n  " + opening + "\n\n  保留原始缩进\n"
            let id = try library.save(text: body)
            #expect(library.prompts.first?.title == String(repeating: "🎯", count: 40))
            #expect(library.prompts.first?.text == body)
            #expect(try library.save(title: " \n", text: body) == id)
            #expect(SavedPromptLibrary(url: url).prompts == library.prompts)
            let document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            #expect(document["version"] as? Int == 1)
            try library.save(id: id, title: "", text: "新的开头\n第二段")
            #expect(library.prompts.first?.title == "新的开头")
            #expect(library.prompts.first?.id == id)
        }
    }

    @Test func failedWritesNeverPublishOrLoseSavedValues() throws {
        try withLibrary { library, url in
            let id = try library.save(title: "保留", text: "原始内容")
            let before = library.prompts
            var publications = 0
            let subscription = library.changes.sink { publications += 1 }
            defer { subscription.cancel() }
            try FileManager.default.removeItem(at: url.deletingLastPathComponent())
            try Data("block".utf8).write(to: url.deletingLastPathComponent())
            #expect(throws: (any Error).self) { try library.save(id: id, title: "修改", text: "新内容") }
            #expect(throws: (any Error).self) { try library.delete(id) }
            #expect(library.prompts == before && publications == 0)
            try FileManager.default.removeItem(at: url.deletingLastPathComponent())
            try library.save(id: id, title: "重试", text: "新内容")
            #expect(publications == 1 && SavedPromptLibrary(url: url).prompts == library.prompts)
        }
    }

    @Test func corruptedLibraryIsPreservedUntilExplicitSuccessfulReload() throws {
        try withLibrary { library, url in
            let id = try library.save(title: "保留", text: "内容")
            let valid = try Data(contentsOf: url)
            let invalid = Data("{broken".utf8)
            try invalid.write(to: url)
            #expect(throws: (any Error).self) { try library.reload() }
            #expect(library.prompts.first?.id == id && library.loadError != nil)
            #expect(throws: (any Error).self) { try library.save(title: "新建", text: "新内容") }
            let reopened = SavedPromptLibrary(url: url)
            #expect(reopened.loadError != nil)
            #expect(throws: (any Error).self) { try reopened.delete(id) }
            #expect(try Data(contentsOf: url) == invalid)
            try valid.write(to: url)
            try reopened.reload()
            #expect(reopened.loadError == nil && reopened.prompts == library.prompts)
        }
    }

    @Test func invalidValuesAndStaleEditsCannotCreateOrResurrectPrompts() throws {
        try withLibrary { library, _ in
            #expect(throws: (any Error).self) { try library.save(title: " \n", text: " \n") }
            #expect(throws: (any Error).self) { try library.save(title: "名字", text: "\n \t") }
            #expect(library.prompts.isEmpty)
            let id = try library.save(title: "名字", text: "内容")
            try library.delete(id)
            #expect(throws: (any Error).self) { try library.save(id: id, title: "迟到修改", text: "内容") }
            #expect(library.prompts.isEmpty)
        }
    }

    @Test func unsupportedSchemaAndDuplicateIDsAreRejected() throws {
        try withLibrary { library, url in
            _ = try library.save(title: "原始", text: "内容")
            var document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            document["version"] = 2
            try JSONSerialization.data(withJSONObject: document).write(to: url)
            #expect(SavedPromptLibrary(url: url).loadError != nil)
            document["version"] = 1
            let prompts = try #require(document["prompts"] as? [[String: Any]])
            document["prompts"] = prompts + prompts
            try JSONSerialization.data(withJSONObject: document).write(to: url)
            #expect(SavedPromptLibrary(url: url).loadError != nil)
        }
    }
}
