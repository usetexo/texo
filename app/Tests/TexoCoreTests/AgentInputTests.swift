import Foundation
import Testing
@testable import TexoCore

@Suite("Agent 附件输入")
struct AgentInputTests {
    @Test("3.2 MB、6 MiB 单图和 12 MiB 多图保持原始数据与单条消息", arguments: [
        [3_200_000], [6 * 1024 * 1024], [6 * 1024 * 1024, 6 * 1024 * 1024],
    ])
    func attachmentBudget(sizes: [Int]) throws {
        // 0xff produces slash-heavy Base64, the worst case for JSON escaping.
        let images = sizes.enumerated().map { index, size in
            ["name": "图片\(index).jpg", "mime": "image/jpeg",
             "base64": Data(repeating: 0xff, count: size).base64EncodedString()]
        }
        let bytes = try AgentInput.encoded(["type": "prompt", "text": "看看这些图片\n保留正文", "images": images])
        #expect(bytes.count > 4 * 1024 * 1024)
        #expect(bytes.count < 18 * 1024 * 1024)
        #expect(bytes.filter { $0 == 0x0a }.count == 1)
        let parsed = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(parsed["text"] as? String == "看看这些图片\n保留正文")
        let received = try #require(parsed["images"] as? [[String: String]])
        #expect(received == images)
        for (image, size) in zip(received, sizes) {
            #expect(Data(base64Encoded: image["base64"]!) == Data(repeating: 0xff, count: size))
        }
    }
}
