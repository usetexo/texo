import Foundation
import Testing
@testable import TexoCore

struct ResolvedWorkspaceSyncIdentityTests {
    @Test func unresolvedReadCannotGenerateIdentityButNormalPublicationEnablesCanonicalRead() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("resolved-identity-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        var publication=ResolvedWorkspaceSyncIdentity()
        for _ in 0..<3 {#expect(publication.snapshot(remoteMachines:["remote":"actual-source"])==nil)}
        #expect(try FileManager.default.contentsOfDirectory(atPath:root.path).isEmpty)
        // The explicit normal lifecycle, after the read-only negative, resolves
        // and creates its identity. The reader never calls this initializer.
        let machine=MachineIdentity.relayName(id:MachineIdentity.id(root:root.path))
        let file=root.appendingPathComponent("machine-id"),before=try Data(contentsOf:file)
        publication.remember(WorkspaceSyncIdentity(machine:machine))
        #expect(publication.snapshot(remoteMachines:["remote":"actual-source"])?.canonical("remote/id")=="actual-source/id")
        #expect(try Data(contentsOf:file)==before)
    }
    @Test func resolvedMachineUsesCurrentOriginalAliasValuesWithoutPersistingOrGuessing() {
        var publication=ResolvedWorkspaceSyncIdentity();publication.remember(WorkspaceSyncIdentity(machine:"actual-local"))
        #expect(publication.snapshot(remoteMachines:["remote":"source-a"])?.canonical("remote/id")=="source-a/id")
        #expect(publication.snapshot(remoteMachines:["remote":"source-b"])?.canonical("remote/id")=="source-b/id")
        #expect(publication.snapshot(remoteMachines:[:])?.canonical("remote/id")=="remote:remote/id")
        #expect(publication.snapshot(remoteMachines:[:])?.canonical("local-id")=="actual-local/local-id")
    }
}
