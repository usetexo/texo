import Foundation
import Testing
@testable import TexoCore

@Suite("Claude 后台任务通知")
struct ClaudeTaskNotificationTests {
    @Test("与桥接器共用的真实格式、状态和误识别边界")
    func sharedCases() throws {
        struct Case: Decodable { let name: String; let text: String; let notice: String? }
        let path = TestSources.directory
            .appendingPathComponent("Fixtures/ClaudeTaskNotification/cases.json")
        for item in try JSONDecoder().decode([Case].self, from: Data(contentsOf: path)) {
            #expect(ClaudeTaskNotification.notice(item.text) == item.notice, "\(item.name)")
        }
    }
}
