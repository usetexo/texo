import CryptoKit
import Darwin
import Foundation
import Testing
@testable import TexoCore

@Suite(.serialized) struct HistoryLiveCacheTests {
    private func frame(_ type: String, sequence: UInt64, text: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "type": type, "version": 1, "epoch": "cache-test", "sequence": sequence,
            "events": [["type": "assistant_delta", "item": "answer", "seq": sequence, "text": text]],
            "state": [],
        ], options: [.sortedKeys])
    }

    private func cpuTime() -> Double {
        var value = timespec()
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &value)
        return Double(value.tv_sec) + Double(value.tv_nsec) / 1_000_000_000
    }

    @Test(arguments: [4, 32]) func interleavedLiveHistoriesKeepIncrementalWrites(pageLimit: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("history-live-cache-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let replica = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: root, account: "test",
                                          liveCacheLimits: .init(pages: pageLimit))
        let seed = try frame("panel_snapshot", sequence: 1, text: String(repeating: "中", count: 350_000))
        for i in 0..<8 { try await replica.record(identity: "session-\(i)", envelope: seed) }
        let encodedBefore = await replica.historyFramesEncoded
        let cpuStart = cpuTime(), wallStart = ProcessInfo.processInfo.systemUptime
        for sequence in UInt64(2)...21 {
            let delta = try frame("panel_delta", sequence: sequence, text: "继续输出 \(sequence)")
            for i in 0..<8 {
                try await replica.record(identity: "session-\(i)", envelope: delta, after: sequence - 1)
            }
        }
        let cpu = cpuTime() - cpuStart, wall = ProcessInfo.processInfo.systemUptime - wallStart
        let decodes = await replica.historyPageDecodes
        let encoded = await replica.historyFramesEncoded - encodedBefore
        print("METRIC history-interleaved cachePages=\(pageLimit) sessions=8 deltas=160 pageDecodes=\(decodes) encodedFrames=\(encoded) cpuMS=\(cpu * 1000) wallMS=\(wall * 1000)")
        #expect(decodes == (pageLimit == 4 ? 160 : 0))
        #expect(encoded == (pageLimit == 4 ? 1840 : 160))
        let stats = await replica.liveCacheStatistics
        #expect(stats.hits == (pageLimit == 4 ? 0 : 160))
        #expect(stats.absent == decodes)
        #expect(stats.pageChanged == 0 && stats.chunksChanged == 0 && stats.unavailableChunks == 0)
        for i in 0..<8 {
            let page = try #require(try await replica.cachedLatest(identity: "session-\(i)"))
            #expect(page.sequence == 21 && page.upper == 22 && page.frames.count == 21)
            #expect(page.frames.last == String(decoding: try frame("panel_delta", sequence: 21, text: "继续输出 21"), as: UTF8.self))
        }
    }

    @Test func entryLimitEvictsTheLeastRecentlyUsedPageAndStopDropsDerivedState() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("history-lru-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let replica = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: root, account: "test")
        let seed = try frame("panel_snapshot", sequence: 1, text: "stable")
        for i in 0..<32 { try await replica.record(identity: "s\(i)", envelope: seed) }
        try await replica.record(identity: "s0", envelope: frame("panel_delta", sequence: 2, text: "hot"), after: 1)
        try await replica.record(identity: "s32", envelope: seed)
        #expect(await replica.liveCacheUsage.pages == 32)
        #expect(await replica.liveCacheStatistics.evictions == 1)
        try await replica.record(identity: "s0", envelope: frame("panel_delta", sequence: 3, text: "hot again"), after: 2)
        #expect(await replica.historyPageDecodes == 0)
        try await replica.record(identity: "s1", envelope: frame("panel_delta", sequence: 2, text: "reloaded"), after: 1)
        #expect(await replica.historyPageDecodes == 1)
        #expect(try await replica.cachedLatest(identity: "s0")?.frames.count == 3)
        #expect(try await replica.cachedLatest(identity: "s1")?.frames.count == 2)
        await replica.stop()
        let stoppedUsage = await replica.liveCacheUsage
        #expect(stoppedUsage.pages == 0 && stoppedUsage.chunkReferences == 0)
    }

    @Test func totalChunkBudgetEvictsWithoutLosingHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("history-chunks-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let replica = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: root, account: "test",
                                          liveCacheLimits: .init(pages: 32, chunkReferences: 6))
        let seed = try frame("panel_snapshot", sequence: 1, text: String(repeating: "x", count: 540_000))
        for id in ["a", "b", "c"] { try await replica.record(identity: id, envelope: seed) }
        let usage = await replica.liveCacheUsage
        #expect(usage.pages == 2 && usage.chunkReferences == 6)
        try await replica.record(identity: "b", envelope: frame("panel_delta", sequence: 2, text: "hit"), after: 1)
        #expect(await replica.historyPageDecodes == 0)
        try await replica.record(identity: "a", envelope: frame("panel_delta", sequence: 2, text: "reload"), after: 1)
        #expect(await replica.historyPageDecodes == 1)
        #expect(await replica.liveCacheStatistics.evictions == 2)
        #expect(await replica.liveCacheUsage.chunkReferences <= 6)
        #expect(try await replica.cachedLatest(identity: "a")?.frames.count == 2)
        #expect(try await replica.cachedLatest(identity: "c")?.sequence == 1)
    }

    @Test func oversizedPagesBypassCacheWithoutEvictingSmallActivePages() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("history-admission-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let replica = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: root, account: "test",
                                          liveCacheLimits: .init(pages: 32, chunkReferences: 2))
        try await replica.record(identity: "small", envelope: frame("panel_snapshot", sequence: 1, text: "small"))
        try await replica.record(identity: "big", envelope: frame("panel_snapshot", sequence: 1,
            text: String(repeating: "x", count: 540_000)))
        try await replica.record(identity: "small", envelope: frame("panel_delta", sequence: 2, text: "hit"), after: 1)
        #expect(await replica.historyPageDecodes == 0)
        try await replica.record(identity: "big", envelope: frame("panel_delta", sequence: 2, text: "cold"), after: 1)
        #expect(await replica.historyPageDecodes == 1)
        #expect(await replica.liveCacheStatistics.admissionSkips == 2)
        #expect(await replica.liveCacheStatistics.evictions == 0)
        #expect(await replica.liveCacheUsage.pages == 1)
        #expect(try await replica.cachedLatest(identity: "big")?.frames.count == 2)
    }
}
