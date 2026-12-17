import Dispatch
import Foundation
import Testing
@testable import TexoCore

@Suite("Local endpoint discovery")
struct SSHTargetAsyncTests {
    @Test @MainActor
    func lookupAllowsMainActorToRun() async {
        let heartbeat = DispatchSemaphore(value: 0)
        let main = Task { @MainActor in _ = heartbeat.signal() }
        let endpoint = await SSHTarget.localEndpoint(using: {
            let onMain = Thread.isMainThread
            let serviced = heartbeat.wait(timeout: .now() + 1) == .success
            return .init(target: onMain ? "main" : serviced ? "responsive" : "starved", resolved: nil)
        })
        await main.value
        #expect(endpoint.target == "responsive")
    }

    @Test
    func failedResolutionRetainsTheOriginalTarget() async {
        let endpoint = await SSHTarget.localEndpoint(using: {
            .init(target: "reader@example.local", resolved: nil)
        })
        #expect(endpoint.target == "reader@example.local")
        #expect(endpoint.resolved == nil)
    }
}
