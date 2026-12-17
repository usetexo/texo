import Foundation
import Testing
@testable import TexoCore

@Suite struct PruneWindowTests {
    private func names(_ count: Int) -> [String] {
        (0..<count).map { String(format: "%064x", $0) }.sorted()
    }

    @Test func oneRunCoversEveryHeadExactlyOnce() {
        let all = names(1213)
        var window = PruneWindow()
        var seen: [String] = []
        var passes = 0
        for _ in 0..<20 {
            let slice = window.take(from: all, maxCount: 200)
            seen.append(contentsOf: slice)
            if window.wrapped { passes += 1; if seen.count == all.count { break } }
        }
        #expect(passes == 1, "1213/200 应在一轮内扫完（实际 \(passes) 轮）")
        #expect(seen == all, "顺序覆盖且不重复")
    }

    @Test func sliceNeverExceedsMaxCount() {
        let all = names(50)
        var window = PruneWindow()
        let slice = window.take(from: all, maxCount: 8)
        #expect(slice.count == 8)
        #expect(!window.wrapped)
    }

    @Test func rewindResumesAfterLastDone() {
        let all = names(30)
        var window = PruneWindow()
        let first = window.take(from: all, maxCount: 10)
        let lastDone = first[3]
        window.rewind(to: lastDone)
        let second = window.take(from: all, maxCount: 10)
        #expect(Array(second).first == all[4])
        #expect(Set(first.prefix(4)).isDisjoint(with: Set(second)))
    }

    @Test func wrapRestartsFromTheBeginning() {
        let all = names(5)
        var window = PruneWindow()
        _ = window.take(from: all, maxCount: 5)
        #expect(window.wrapped)
        #expect(window.after == nil)
        let again = window.take(from: all, maxCount: 5)
        #expect(Array(again) == all)
    }

    @Test func cursorSurvivesHeadSetChanges() {
        let all = names(20)
        var window = PruneWindow()
        _ = window.take(from: all, maxCount: 10)
        let shifted = (all.filter { $0 != all[2] } + [String(format: "%064x", 999)]).sorted()
        let next = window.take(from: shifted, maxCount: 10)
        #expect(Array(next).first == all[10])
    }
}
