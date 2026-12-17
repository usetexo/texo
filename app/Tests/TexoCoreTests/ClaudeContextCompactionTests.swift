import Foundation
import Testing
@testable import TexoCore

@Suite("Claude 上下文压缩摘要")
struct ClaudeContextCompactionTests {
    @Test("各端共用的续聊封套与误识别边界")
    func sharedCases() throws {
        struct Case: Decodable { let name: String; let text: String; let notice: String? }
        let path = TestSources.directory.appendingPathComponent("Fixtures/ClaudeContextCompaction/cases.json")
        for item in try JSONDecoder().decode([Case].self, from: Data(contentsOf: path)) {
            #expect(ClaudeContextCompaction.notice(item.text) == item.notice, "\(item.name)")
        }
    }
}
