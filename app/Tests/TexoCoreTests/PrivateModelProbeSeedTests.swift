import Foundation
import Testing
@testable import TexoCore

@Suite("Private Model probe bootstrap",.serialized)
struct PrivateModelProbeSeedTests {
    private func root() throws -> URL {let value=URL(fileURLWithPath:"/tmp").appendingPathComponent("texo-model-seed-"+UUID().uuidString);try FileManager.default.createDirectory(at:value,withIntermediateDirectories:true);return value}
    @Test func realStoresEstablishEverySeedBeforeModelAndNeverResetAnExistingWorkspace() throws {
        let root=try root();defer{try? FileManager.default.removeItem(at:root)}
        let initial=Workspaces(list:[Workspace(id:"private",name:"private")],currentID:"private")
        try PrivateModelProbeSeed.prepare(root:root.path,initial:initial);try PrivateModelProbeSeed.validateExisting(root:root.path)
        let before=WorkspacesStore.load(from:root.appendingPathComponent("workspaces.json"))
        #expect(before?.currentID == "private")
        #expect(FileManager.default.fileExists(atPath:root.appendingPathComponent("workspaces.sqlite3").path))
        try PrivateModelProbeSeed.prepare(root:root.path)
        #expect(WorkspacesStore.load(from:root.appendingPathComponent("workspaces.json"))==before)
    }
    @Test func standbyRefusesMissingSeedsAndBusyOwnerWithoutCreatingBusinessFiles() throws {
        let root=try root();defer{try? FileManager.default.removeItem(at:root)}
        #expect(throws:(any Error).self){try PrivateModelProbeSeed.validateExisting(root:root.path)}
        let lease=try WorkspaceCommandServer.OwnerLease(root:root.path)
        withExtendedLifetime(lease){ () -> Void in #expect(throws:(any Error).self){try PrivateModelProbeSeed.prepare(root:root.path)}}
        for name in ["workspaces.json","settings.json","web-vault.key","web-credentials.sqlite3"] {#expect(!FileManager.default.fileExists(atPath:root.appendingPathComponent(name).path))}
    }
    @Test func malformedExistingWorkspaceIsPreservedAndNoOtherSeedIsCreated() throws {
        let root=try root();defer{try? FileManager.default.removeItem(at:root)}
        let file=root.appendingPathComponent("workspaces.json"),bytes=Data("broken existing private workspace".utf8);try bytes.write(to:file)
        #expect(throws:(any Error).self){try PrivateModelProbeSeed.prepare(root:root.path)}
        #expect(try Data(contentsOf:file)==bytes)
        #expect(!FileManager.default.fileExists(atPath:root.appendingPathComponent("settings.json").path))
    }
}
