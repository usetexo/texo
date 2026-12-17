import Foundation
import Testing
@testable import TexoApp

@MainActor
struct GoPoolTests {
    private final class Wire: AgentPanelConnection, @unchecked Sendable {
        var sent = [[String: Any]]()
        func send(_ object: [String: Any]) throws { sent.append(object) }
        func detach() {}
    }

    @Test func sharedRuntimeEventsAndScopedRequests() throws {
        let root = ProcessInfo.processInfo.environment["TEXO_TEST_SOURCE_ROOT"].map(URL.init(fileURLWithPath:))
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
        let path = root.appendingPathComponent("test-fixtures/go-pool-v1.jsonl")
        let lines = try String(contentsOf: path, encoding: .utf8).split(separator: "\n").map(String.init)
        let wire = Wire()
        let model = AgentStreamModel(probeSessionID: "fixture", connection: wire)
        defer { model.detach() }
        for line in lines.prefix(3) { model.ingestForProbe(line) }
        #expect(model.canChooseProfile)
        model.queryGoPool()
        #expect(wire.sent.last?["type"] as? String == "go_pool_query")
        let pool = try #require(model.goPool)
        #expect(pool.machine == "Automatic Pool · 套餐#0000000000000001")
        #expect(pool.fixed == pool.members[1].id && pool.last == pool.members[0].id)
        #expect(pool.members.map { $0.status(elapsed: 3) } == ["Cooling down · 4 sec", "Available", "Disabled"])
        #expect(pool.members[0].status(elapsed: 8) == "Waiting for update")
        #expect(pool.members[0].limitStatus == 429)
        model.chooseGoProfile("", save: false)
        let first = try #require(wire.sent.last)
        #expect(first["profile_id"] as? String == "" && first["save"] as? Bool == false)
        #expect(first["runtime_epoch"] as? String == "epoch")
        let id = try #require(first["request_id"] as? String)
        func receipt(_ epoch: String, seq: Int) {
            model.ingestForProbe(#"{"type":"configuration_receipt","seq":\#(seq),"runtime_epoch":"\#(epoch)","request_id":"\#(id)","session_id":"fixture","outcome":"rejected"}"#)
        }
        receipt("stale", seq: 4)
        #expect(model.ctxConfigurationPending)
        receipt("epoch", seq: 5)
        #expect(!model.ctxConfigurationPending && model.goPool?.fixed == pool.fixed)
        #expect(model.ctxConfigurationStatus == "The runtime rejected this account switch")
        model.chooseGoProfile(pool.members[0].id, save: true)
        let second = try #require(wire.sent.last)
        #expect(second["profile_id"] as? String == pool.members[0].id && second["save"] as? Bool == true)
        let savedID = try #require(second["request_id"] as? String)
        model.ingestForProbe(#"{"type":"configuration_receipt","seq":7,"runtime_epoch":"epoch","request_id":"\#(savedID)","session_id":"fixture","outcome":"applied"}"#)
        #expect(model.ctxConfigurationStatus == "Saved as machine default")
        model.ingestForProbe(lines[3])
        #expect(model.goPool?.machine == pool.members[0].id && model.goPool?.fixed == nil)
        #expect(model.goPool?.members.first?.status(elapsed: 0) == "Available")
        model.ingestForProbe(try #require(lines.last))
        #expect(!model.supportsGoPool && !model.canChooseProfile && model.goPool == nil)
        let count = wire.sent.count
        model.queryGoPool()
        model.chooseGoProfile("", save: true)
        #expect(wire.sent.count == count)
    }
}
