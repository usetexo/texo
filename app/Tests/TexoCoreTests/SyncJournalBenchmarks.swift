import Darwin
import Foundation
import Testing
@testable import TexoCore

struct SyncJournalBenchmarks {
    @Test func batchedIncomingPages() throws {
        guard ProcessInfo.processInfo.environment["TEXO_ENERGY_BENCHMARK"] == "1" else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("journal-bench-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try VaultReplicaJournal(url: root.appendingPathComponent("queue.json"))
        func receive(_ i: Int, _ generation: Int) throws {
            let key = "key-\(i)", box = "box-\(generation)-" + String(repeating: "a", count: 128), hash = "hash-\(generation)"
            try journal.received(.init(id: key, heads: [.init(id: hash, box: box, retired: false)]),
                values: [key: box], semantic: [key: hash], remoteSemantic: [hash], retirement: { _ in "" })
        }
        try journal.batch { for i in 0..<2500 { try receive(i, 0) } }
        try journal.materialized()
        for trial in 0..<3 {
            let start = Date(), cpu = clock()
            for round in 0..<30 {
                let generation = trial * 30 + round + 1
                try journal.batch { for i in 0..<20 { try receive(i, generation) } }
                #if ENERGY_BASELINE
                try journal.materialized()
                try journal.commit(cursor: Int64(generation))
                #else
                try journal.materialized(cursor: Int64(generation))
                #endif
            }
            print("ENERGY_BENCH journal trial=\(trial) rounds=30 cpu_ms=\(Double(clock()-cpu)/Double(CLOCKS_PER_SEC)*1000) wall_ms=\(Date().timeIntervalSince(start)*1000)")
        }
    }
}
