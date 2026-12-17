import Combine
import Foundation
import Testing
@testable import TexoCore

@Suite("Committed presentation projections", .serialized)
@MainActor
struct PresentationProjectionTests {
    private final class Source: ObservableObject {
        @Published var visible = 0
        @Published var unrelated = 0
    }
    private func drain() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test func capturesCommittedValuesAfterWillSetAndCoalescesBurst() async {
        let source = Source()
        var captures = 0
        let projection = PresentationProjection { captures += 1; return source.visible }
        projection.observe(source.objectWillChange.eraseToAnyPublisher())
        var publications = 0
        let subscription = projection.objectWillChange.sink { publications += 1 }
        for value in 1...100 { source.visible = value }
        #expect(projection.value == 0)
        await drain()
        #expect(projection.value == 100)
        #expect(captures == 2)
        #expect(publications == 1)
        withExtendedLifetime(subscription) {}
    }

    @Test func equalDerivedValuesDoNotPublish() async {
        let source = Source()
        let projection = PresentationProjection { source.visible }
        projection.observe(source.objectWillChange.eraseToAnyPublisher())
        var publications = 0
        let subscription = projection.objectWillChange.sink { publications += 1 }
        source.unrelated = 9
        source.visible = 0
        await drain()
        #expect(publications == 0)
        source.visible = 1
        projection.refresh()
        #expect(projection.value == 1)
        await drain()
        #expect(publications == 1)
        withExtendedLifetime(subscription) {}
    }

    @Test func sourceChangesDuringPublicationAreNotLost() async {
        let source = Source()
        let projection = PresentationProjection { source.visible }
        projection.observe(source.objectWillChange.eraseToAnyPublisher())
        let subscription = projection.objectWillChange.sink { source.visible = 2 }
        source.visible = 1
        await drain()
        await drain()
        #expect(projection.value == 2)
        withExtendedLifetime(subscription) {}
    }

    @Test func queuedWorkAndSubscriptionDoNotRetainProjection() async {
        let source = Source()
        var projection: PresentationProjection<Int>? = PresentationProjection { source.visible }
        projection?.observe(source.objectWillChange.eraseToAnyPublisher())
        let isReleased = { [weak projection] in projection == nil }
        #expect(!isReleased())
        source.visible = 1
        projection = nil
        #expect(isReleased())
        await drain()
        #expect(isReleased())
    }
}
