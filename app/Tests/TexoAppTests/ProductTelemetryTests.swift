import Testing
@testable import TexoApp

@MainActor
@Test func telemetryConsentRequiresAnEligibleBuildWithAnEndpoint() {
    let id = "com.usetexo.app"
    let endpoint = ["TEXO_TELEMETRY_ENDPOINT": "https://example.org/events"]
    #expect(!ProductTelemetry.eligible(bundleID: id, info: [:], env: [:], build: "abcdef1"))
    #expect(ProductTelemetry.eligible(bundleID: id, info: endpoint, env: [:], build: "abcdef1"))
    #expect(!ProductTelemetry.eligible(bundleID: id, info: endpoint, env: ["TEXO_TELEMETRY_DISABLED": "1"], build: "abcdef1"))
}
