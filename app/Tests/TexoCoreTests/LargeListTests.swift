import Foundation
import Testing

@testable import TexoCore

@Suite("大列表：一行两兆的响应也要整条读完")
struct LargeListTests {
    private func largeListLine(
        sessions: Int, archivedEvery: Int, touched: Int
    ) -> String {
        var entries: [String] = []
        entries.reserveCapacity(sessions)
        for i in 0 ..< sessions {
            let paths = (0 ..< touched)
                .map { "\"/Users/x/proj/.work/build/target/debug/deps/artifact\($0).rlib\"" }
                .joined(separator: ",")
            let archived = i % archivedEvery == 0 ? "true" : "false"
            entries.append(
                """
                {"id":"s\(i)","kind":"terminal","command":["claude"],"cwd":"/Users/x/proj",\
                "login":true,"archived":\(archived),"title":"claude","content_title":"Claude Code",\
                "state":"exited","code":0,"liveness":"restorable","created_at":1786289765574,\
                "agent":{"tool":"claude","id":"df9915da-cfaa-4f7b-9507-b249e16c600c","cwd":"/Users/x/proj"},\
                "touched":[\(paths)]}
                """
            )
        }
        return #"{"seq":1,"res":"sessions","sessions":[\#(entries.joined(separator: ","))]}"#
    }

    ///
    @Test("两兆的单行响应分块喂进去，989 条会话一条不少")
    func decodesEverySessionFromSingleLargeLine() throws {
        let line = largeListLine(sessions: 989, archivedEvery: 6, touched: 32) + "\n"
        let payload = Data(line.utf8)
        #expect(payload.count > 2 * 1024 * 1024)

        var buffer = LineBuffer()
        var decoded: [Session] = []
        var offset = 0
        while offset < payload.count {
            let end = min(offset + 64 * 1024, payload.count)
            buffer.append(payload.subdata(in: offset ..< end))
            offset = end
            for line in buffer.takeLines() {
                guard case let .response(seq, .sessions(list)) = try BrokerDecoder.decode(line: line)
                else {
                    Issue.record("解出来不是 sessions 响应")
                    return
                }
                #expect(seq == 1)
                decoded = list
            }
        }
        #expect(decoded.count == 989)
        #expect(decoded.filter { !$0.archived }.count == 989 - 165)
        #expect(decoded.first?.touched.count == 32)
        #expect(buffer.pendingByteCount == 0)
    }

    @Test("要归档时不写这个字段，不要归档时才写")
    func archivedSwitchOnlyAppearsWhenExcluding() throws {
        let keep = BrokerRequest.listSessions(includeArchived: true).json(seq: 3)
        #expect(keep["include_archived"] == nil)
        #expect(keep["req"] as? String == "list_sessions")

        let drop = BrokerRequest.listSessions(includeArchived: false).json(seq: 3)
        #expect(drop["include_archived"] as? Bool == false)

        let encoded = try JSONSerialization.data(withJSONObject: drop)
        let text = try #require(String(data: encoded, encoding: .utf8))
        #expect(text.contains(#""include_archived":false"#))
    }
}
