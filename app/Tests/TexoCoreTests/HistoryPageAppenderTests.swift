import CryptoKit
import Foundation
import Testing
@testable import TexoCore

struct HistoryPageAppenderTests {
    @Test func appendProducesTheExistingJSONAndDigestAcrossChunkBoundaries() throws {
        var stored: [String: Data] = [:]
        var writes = 0
        func store(_ bytes: Data) -> String {
            writes += 1
            let key = Data(SHA256.hash(data: bytes)).base64EncodedString()
            stored[key] = bytes
            return key
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var page = AgentHistoryPage(epoch: "e\"\\/中\n", sequence: 1, lower: 0, upper: 2, frames: [])
        var appender = try HistoryPageAppender(page: page, store: store)
        for frame in ["", "\"\\/\n\r\t\u{0}😀", String(repeating: "x", count: 262_090),
                      String(repeating: "中", count: 200_000), "last"] {
            page.frames.append(frame); page.sequence += 1; page.upper += 1
            try appender.appendFrame(frame, store: store)
            appender.sequence = page.sequence; appender.upper = page.upper
            let result = try appender.finish(store: store)
            let actual = result.chunks.reduce(into: Data()) { $0.append(stored[$1]!) }
            #expect(actual == (try encoder.encode(page)))
            #expect(result.digest == Data(SHA256.hash(data: actual)))
            #expect(try JSONDecoder().decode(AgentHistoryPage.self, from: actual) == page)
            #expect(appender.frameCount == page.frames.count)
            let before = writes
            _ = try appender.finish(store: store)
            #expect(writes - before <= 2, "finishing never rewrites the full prefix")
        }
        let before = writes
        try appender.appendFrame("one more", store: store)
        _ = try appender.finish(store: store)
        #expect(writes - before <= 2)
    }
}
