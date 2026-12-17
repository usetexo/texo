import Foundation
import Testing
@testable import TexoCore

private actor ActivityCount {
    var count = 0
    func bump() { count += 1 }
}
struct FileActivityTests {
    private func wait(_ predicate: () async -> Bool) async -> Bool {
        for _ in 0..<250 {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
    @Test func appendAtomicReplacementDirectoryRecreationAndCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("activity-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("nested"), file = dir.appendingPathComponent("events.jsonl")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("initial".utf8).write(to: file)
        let activity = FileActivity(fallbackInterval: 60, latency: 0.02), count = ActivityCount()
        let events = activity.changes(files: [file], minimumInterval: 0.05)
        let observer = Task { for await _ in events { await count.bump() } }
        defer { observer.cancel() }
        // bufferingNewest may coalesce initial + registration-gap invalidations
        // before a busy executor drains them. Verify readiness, not two deliveries.
        #expect(await wait { let delivered = await count.count; return delivered >= 1 && activity.isSettled })
        var before = await count.count
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd(); try handle.write(contentsOf: Data("append".utf8)); try handle.close()
        #expect(await wait { await count.count > before })
        before = await count.count
        try Data("replacement".utf8).write(to: file, options: .atomic)
        #expect(await wait { await count.count > before })
        before = await count.count
        try FileManager.default.removeItem(at: dir)
        #expect(await wait { await count.count > before })
        before = await count.count
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("recreated".utf8).write(to: file)
        #expect(await wait { await count.count > before })
        observer.cancel(); await observer.value
        #expect(await wait { activity.subscriptionCount == 0 })
    }
    @Test func recursiveSubscribersShareEventsAndFallbackSurvivesMissingPaths() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("activity-tree-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let activity = FileActivity(fallbackInterval: 0.3, latency: 0.02)
        let a = ActivityCount(), b = ActivityCount()
        let one = activity.changes(trees: [root], minimumInterval: 0.05)
        let two = activity.changes(trees: [root], minimumInterval: 0.05)
        let first = Task { for await _ in one { await a.bump() } }
        let second = Task { for await _ in two { await b.bump() } }
        defer { first.cancel(); second.cancel() }
        #expect(await wait { let first = await a.count; let second = await b.count; return first >= 3 && second >= 3 })
        #expect(activity.subscriptionCount == 2)
        first.cancel(); await first.value
        #expect(await wait { activity.subscriptionCount == 1 })
        let before = await b.count
        let nested = root.appendingPathComponent("account/organization")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data().write(to: nested.appendingPathComponent("index.json"))
        #expect(await wait { await b.count > before })
        second.cancel(); await second.value
        #expect(await wait { activity.subscriptionCount == 0 })
    }
}
