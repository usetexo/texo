import Testing
@testable import TexoCore

struct SidebarPresentationReadinessTests {
    @Test func neverReadyUntilInitializationCompletes() {
        var value = SidebarPresentationReadiness()
        #expect(value.state == .uninitialized)
        value.invalidate(); #expect(value.state == .uninitialized)
        let ticket = value.begin(); #expect(value.state == .loading)
        value.finish(ticket, succeeded: false); #expect(value.state == .failed)
        let retry = value.begin(); value.finish(retry, succeeded: true)
        #expect(value.state == .ready)
    }
    @Test func oldSuccessCannotResurrectAfterFailureOrABA() {
        var value = SidebarPresentationReadiness()
        let old = value.begin(); value.unavailable()
        value.finish(old, succeeded: true); #expect(value.state == .failed)
        let fresh = value.begin(); value.finish(old, succeeded: true)
        #expect(value.state == .loading)
        value.finish(fresh, succeeded: true); let revision = value.revision
        value.invalidate(); value.invalidate()
        #expect(value.state == .ready); #expect(value.revision == revision + 2)
        value.finish(old, succeeded: false); #expect(value.state == .ready)
    }
}
