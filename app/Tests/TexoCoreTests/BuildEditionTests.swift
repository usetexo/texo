import Foundation
import Testing
@testable import TexoCore

struct BuildEditionTests {
    @Test func packagedEditionDefaultsToExternal() {
        for value in [nil, "", " ", "public", "unknown", "Internal"] as [String?] {
            #expect(BuildEdition(packagedValue: value) == .external)
        }
        #expect(BuildEdition(packagedValue: " internal ") == .internal)
        #expect(!BuildEdition.external.agentDiagnosticsEnabled)
        #expect(BuildEdition.internal.agentDiagnosticsEnabled)
    }

    @Test func diagnosticsRequireBothInternalClientAndRuntimeCapability() throws {
        for session: [String: Any] in [
            ["protocol_version": 1, "agent": "texo-agent", "capabilities": ["diagnostic_export", "files"]],
            ["agent": "texo-agent", "capabilities": ["files"]]
        ] {
            let capabilities = AgentPanelCapabilities(session: session)
            // Cached or remote internal capabilities must obey the local edition too.
            let cached = try JSONDecoder().decode(AgentPanelCapabilities.self, from: JSONEncoder().encode(capabilities))
            for value in [capabilities, cached] {
                #expect(!value.supports(.diagnosticExport, edition: .external))
                #expect(value.supports(.diagnosticExport, edition: .internal))
                #expect(value.supports(.files, edition: .external))
            }
        }
        #expect(!AgentPanelCapabilities(["files"]).supports(.diagnosticExport, edition: .internal))
    }

    @Test func distributionFlagsDistinguishOfficialExternalSourceAndInternalBuilds() {
        let sourceBuild = BuildDistribution(edition: .external, syncComingSoon: nil, autoUpdateEnabled: nil)
        #expect(!sourceBuild.syncComingSoon)
        #expect(!sourceBuild.autoUpdateEnabled)

        let officialExternal = BuildDistribution(edition: .external, syncComingSoon: true, autoUpdateEnabled: true)
        #expect(officialExternal.syncComingSoon)
        #expect(officialExternal.autoUpdateEnabled)

        let internalBuild = BuildDistribution(edition: .internal, syncComingSoon: nil, autoUpdateEnabled: nil)
        #expect(!internalBuild.syncComingSoon)
        #expect(internalBuild.autoUpdateEnabled)
    }
}
