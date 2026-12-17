import Foundation
import Testing
@testable import TexoApp

struct TranscriptHistoryPrefetchTests {
    @Test func normalScrollUsesViewportHeight() {
        var policy = TranscriptHistoryPrefetch()
        func request(_ distance: CGFloat, height: CGFloat) -> Bool {
            policy.shouldRequest(distance: distance, viewport: height, timestamp: nil)
        }
        #expect(!request(1_201, height: 600))
        #expect(request(1_200, height: 600))
        #expect(request(1_500, height: 900))
        #expect(request(240, height: 100))
        #expect(!request(-1, height: 600))
    }

    @Test func fastTravelIsBoundedAndDoesNotCarryOver() {
        var policy = TranscriptHistoryPrefetch()
        func request(_ distance: CGFloat, at time: TimeInterval) -> Bool {
            policy.shouldRequest(distance: distance, viewport: 600, timestamp: time)
        }
        #expect(!request(3_000, at: 1))
        #expect(!request(2_500, at: 1.01))
        #expect(request(2_300, at: 1.02))
        policy.reset()
        #expect(!request(1_850, at: 1.03))
        #expect(!request(1_820, at: 1.04))
        #expect(request(1_770, at: 1.05))
        #expect(!request(1_400, at: 1.05))
    }
}
