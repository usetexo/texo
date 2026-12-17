import Foundation
import Testing
@testable import TexoCore

struct PanelSyncTests {
    @Test func fragmentsAreAtomicAndPreserveUnicode() throws {
        let payload = "{\"type\":\"panel_snapshot\",\"text\":\"中文🦀\"}"
        var decoder = PanelSyncDecoder()
        #expect(!decoder.isStaging)
        #expect(try decoder.accept(Data("{\"type\":\"panel_sync_begin\"}".utf8)) == nil)
        #expect(decoder.isStaging)
        let part = try JSONSerialization.data(withJSONObject: ["type":"panel_sync_part", "data":payload])
        #expect(try decoder.accept(part) == nil)
        #expect(decoder.isStaging)
        #expect(try decoder.accept(Data("{\"type\":\"panel_sync_end\"}".utf8)) == Data(payload.utf8))
        #expect(!decoder.isStaging)
    }
    @Test func newTransferDiscardsAnInterruptedSnapshot() throws {
        var decoder = PanelSyncDecoder()
        let begin = Data("{\"type\":\"panel_sync_begin\"}".utf8)
        _ = try decoder.accept(begin)
        _ = try decoder.accept(Data("{\"type\":\"panel_sync_part\",\"data\":\"broken\"}".utf8))
        _ = try decoder.accept(begin)
        _ = try decoder.accept(Data("{\"type\":\"panel_sync_part\",\"data\":\"{}\"}".utf8))
        #expect(try decoder.accept(Data("{\"type\":\"panel_sync_end\"}".utf8)) == Data("{}".utf8))
    }
    @Test func cursorRequestsKeepHistoryAndResumeSeparate() {
        let live = AgentSyncRequest(after: 42, epoch: "e").json(session: "s")
        #expect(live["req"] as? String == "attach_agent")
        #expect(live["after"] as? UInt64 == 42)
        #expect(live["before"] == nil)
        let history = AgentSyncRequest(epoch: "e", before: 10).json(session: "s")
        #expect(history["after"] == nil)
        #expect(history["before"] as? UInt64 == 10)
    }
    @Test func acceptParsedDecodesChunkedAndSingleLineOnce() throws {
        let payload = "{\"type\":\"panel_snapshot\",\"sequence\":7,\"text\":\"中文🦀\"}"
        var decoder = PanelSyncDecoder()
        #expect(try decoder.acceptParsed(Data("{\"type\":\"panel_sync_begin\"}".utf8)) == nil)
        let part = try JSONSerialization.data(withJSONObject: ["type": "panel_sync_part", "data": payload])
        #expect(try decoder.acceptParsed(part) == nil)
        let chunked = try decoder.acceptParsed(Data("{\"type\":\"panel_sync_end\"}".utf8))
        #expect(chunked?.data == Data(payload.utf8))
        #expect(chunked?.object["type"] as? String == "panel_snapshot")
        #expect((chunked?.object["sequence"] as? NSNumber)?.uint64Value == 7)
        #expect(chunked?.object["text"] as? String == "中文🦀")

        let delta = Data("{\"type\":\"panel_delta\",\"sequence\":8,\"events\":[]}".utf8)
        let single = try decoder.acceptParsed(delta)
        #expect(single?.data == delta)
        #expect(single?.object["type"] as? String == "panel_delta")
        #expect((single?.object["sequence"] as? NSNumber)?.uint64Value == 8)
    }
}
