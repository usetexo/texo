import Foundation
import Testing
@testable import TexoCore

/// Real native socket + native Workspaces adapter and store, no App/window/account.
@Suite("Web layout through isolated native host", .serialized)
struct WebLayoutEditingTests {
    private actor Host {
        var state = Workspaces(list: [Workspace(id:"a",name:"A"),Workspace(id:"b",name:"B")],currentID:"a")
        let url:URL
        init(_ root:URL){url=root.appendingPathComponent("workspaces.json")}
        func handle(_ data:Data)->Data {
            var applied=false
            do {
                let input=try JSONSerialization.jsonObject(with:data) as? [String:Any]
                if input?["op"] as? String != "query" {
                    // The production account host carries this bounded deletion intent
                    // into WorkspacePersistence. Direct store fixtures must do the same;
                    // the accidental-empty-tree protection remains enabled.
                    var removedFolders = Set<String>()
                    if input?["op"] as? String == "delete_folder_tree",
                       let workspace = input?["workspace"] as? String,
                       let id = input?["folder"] as? String, let layout = state[workspace]?.layout {
                        removedFolders = Set(layout.folders.filter { layout.isWithin($0.id, id) }.map(\.id))
                    }
                    state=try state.applying(command:data);applied=true
                    guard WorkspacesStore.save(state,to:url,intentionallyRemovedFolders:removedFolders) else {throw CocoaError(.fileWriteUnknown)}
                }
                return try JSONSerialization.data(withJSONObject:["version":1,"value":JSONSerialization.jsonObject(with:JSONEncoder().encode(state))])
            }catch{return try! JSONSerialization.data(withJSONObject:["version":1,"error":error.localizedDescription,"outcome":applied ? "unknown":"rejected"])}
        }
    }
    @Test(.enabled(if:ProcessInfo.processInfo.environment["TEXO_LAYOUT_NODE_SCRIPT"] != nil))
    func bridgeAndCorePersistAndProjectEdits() async throws {
        let env0=ProcessInfo.processInfo.environment
        let script=try #require(env0["TEXO_LAYOUT_NODE_SCRIPT"]),bin=try #require(env0["TEXO_CLI_TEST_BIN"])
        let root=URL(fileURLWithPath:"/tmp/texo-web-layout-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:root)}
        let host=Host(root),server=try WorkspaceCommandServer(root:root.path){await host.handle($0)}
        defer{server.stop()}
        var env=env0;env["TEXO_HOME"]=root.path;env["TEXO_TEST_BIN"]=bin
        for key in ["TEXO_SESSION","TEXO_WORKSPACE","TEXO_FOLDER"]{env.removeValue(forKey:key)}
        let result=try await Task.detached { [env] in
            let process=Process();process.executableURL=URL(fileURLWithPath:"/opt/homebrew/bin/node");process.arguments=["--experimental-strip-types",script];process.environment=env
            let log=root.appendingPathComponent("validation.log");FileManager.default.createFile(atPath:log.path,contents:nil)
            let output=try FileHandle(forWritingTo:log);defer{try? output.close()}
            process.standardOutput=output;process.standardError=output;try process.run()
            let timeout=DispatchWorkItem{if process.isRunning{process.terminate()}}
            DispatchQueue.global().asyncAfter(deadline:.now()+90,execute:timeout);process.waitUntilExit();timeout.cancel()
            return (process.terminationStatus,String(decoding:try Data(contentsOf:log),as:UTF8.self))
        }.value
        print(result.1)
        #expect(result.0==0,"\(result.1)")
        let saved=try #require(WorkspacesStore.load(from:root.appendingPathComponent("workspaces.json")))
        #expect(saved.list.count==2)
    }
}
