import Foundation
import Testing
@testable import TexoCore

@Suite struct RetentionPruneScheduleTests {
    private func stamp(workspaces: UInt64 = 1, remotes: UInt64 = 1, tabs: UInt64 = 1) -> VaultChangeStamp {
        var value = VaultChangeStamp()
        value.key = 7
        value.workspaces = workspaces
        value.remotes = remotes
        value.tabs = tabs
        return value
    }

    private func legacyDue(stamp current: VaultChangeStamp, since pruned: VaultChangeStamp?) -> Bool {
        !current.changes(since: pruned).intersection([.workspaces, .remotes]).isEmpty
    }

    @Test func firstRoundAlwaysPrunes() {
        let schedule = RetentionPruneSchedule(interval: 600)
        #expect(schedule.due(stamp: stamp(), now: Date()))
    }

    @Test func workspaceWriteInsideIntervalDoesNotPruneAgain() {
        var schedule = RetentionPruneSchedule(interval: 600)
        let t0 = Date()
        let first = stamp(workspaces: 1)
        #expect(schedule.due(stamp: first, now: t0))
        schedule.record(stamp: first, now: t0)
        let t1 = t0.addingTimeInterval(30)
        let bumped = stamp(workspaces: 2)
        #expect(legacyDue(stamp: bumped, since: first), "对照组前提不成立：旧判定本该重扫")
        #expect(!schedule.due(stamp: bumped, now: t1))
    }

    @Test func workspaceWriteAfterIntervalPrunes() {
        var schedule = RetentionPruneSchedule(interval: 600)
        let t0 = Date()
        let first = stamp(workspaces: 1)
        schedule.record(stamp: first, now: t0)
        let later = stamp(workspaces: 5)
        #expect(!schedule.due(stamp: later, now: t0.addingTimeInterval(599)))
        #expect(schedule.due(stamp: later, now: t0.addingTimeInterval(600)))
    }

    @Test func unrelatedDomainChangeNeverPrunes() {
        var schedule = RetentionPruneSchedule(interval: 600)
        let t0 = Date()
        let first = stamp(tabs: 1)
        schedule.record(stamp: first, now: t0)
        let tabsOnly = stamp(tabs: 2)
        #expect(!schedule.due(stamp: tabsOnly, now: t0.addingTimeInterval(3600)))
        #expect(!legacyDue(stamp: tabsOnly, since: first))
    }

    @Test func keyRotationPrunesEvenInsideIntervalWhenReset() {
        var schedule = RetentionPruneSchedule(interval: 600)
        let t0 = Date()
        let first = stamp()
        schedule.record(stamp: first, now: t0)
        var rotated = stamp()
        rotated.key = 9
        #expect(!schedule.due(stamp: rotated, now: t0.addingTimeInterval(1)), "间隔优先")
        schedule.reset()
        #expect(schedule.due(stamp: rotated, now: t0.addingTimeInterval(2)))
    }

    @Test func thirtySecondTicksWithLayoutWritesStopRescanning() {
        var schedule = RetentionPruneSchedule(interval: 600)
        var legacyPruned: VaultChangeStamp?
        var legacyRuns = 0
        var runs = 0
        let start = Date()
        for tick in 0..<100 {
            let now = start.addingTimeInterval(Double(tick) * 30)
            let current = stamp(workspaces: UInt64(tick + 1))
            if legacyDue(stamp: current, since: legacyPruned) {
                legacyRuns += 1
                legacyPruned = current
            }
            if schedule.due(stamp: current, now: now) {
                runs += 1
                schedule.record(stamp: current, now: now)
            }
        }
        #expect(legacyRuns == 100, "对照组：旧判定每轮都重扫（\(legacyRuns)）")
        #expect(runs == 5, "50 分钟内应只扫首轮 + 每 10 分钟一次（实际 \(runs)）")
    }
}
