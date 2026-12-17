import Foundation
import Testing
@testable import TexoCore

@Suite("CLI management through the account host", .serialized)
struct CLIManagementTests {
    private func initial() -> Workspaces {
        var pm = Workspace(id: "pm", name: "proton")
        pm.layout.addFolder(name: "资料", id: "docs")
        pm.layout.addFolder(name: "workspace", id: "work")
        return Workspaces(list: [pm, Workspace(id: "ui", name: "another")], currentID: "ui")
    }

    @Test func nativeAdapterKeepsOwnerGuardAndAtomicMove() throws {
        var state = initial()
        state.adopt("session", into: "pm")
        let command = Data(#"{"op":"manage_session","session":"session","expected_workspace":"pm","action":{"kind":"move","workspace":"ui","folder":"missing"}}"#.utf8)
        #expect(throws: (any Error).self) { try state.applying(command: command) }
        #expect(state.owner(of: "session") == "pm")
        let set = Data(#"{"op":"manage_session","session":"session","expected_workspace":"pm","action":{"kind":"set","tags":["项目=coai-context"],"priority":3,"status":"doing"}}"#.utf8)
        state = try state.applying(command: set)
        #expect(state["pm"]?.layout.priorityOf("session") == .high)
        #expect(state["pm"]?.layout.statusOf("session") == .doing)
        let move = Data(#"{"op":"manage_session","session":"session","expected_workspace":"pm","action":{"kind":"move","workspace":"ui","folder":null}}"#.utf8)
        state = try state.applying(command: move)
        #expect(state.owner(of: "session") == "ui")
        #expect(state["ui"]?.layout.tags(of: "session") == ["项目=coai-context"])
        #expect(throws: (any Error).self) { try state.applying(command: set) }
    }

    private actor Host {
        var state: Workspaces
        let url: URL
        init(_ state: Workspaces, root: URL) { self.state = state; url = root.appendingPathComponent("workspaces.json") }
        func adopt(_ id: String, folder: String? = nil) throws {
            state.adopt(id, into: "pm")
            if let folder { state = try state.applying(command: JSONSerialization.data(withJSONObject: ["op":"move_to_folder","workspace":"pm","session":id,"folder":folder])) }
        }
        func handle(_ command: Data) -> Data {
            do {
                let request = try JSONSerialization.jsonObject(with: command) as? [String: Any]
                if request?["op"] as? String != "query" {
                    state = try state.applying(command: command)
                    guard WorkspacesStore.save(state, to: url) else { throw CocoaError(.fileWriteUnknown) }
                }
                return try JSONSerialization.data(withJSONObject: ["version":1,"value":JSONSerialization.jsonObject(with: JSONEncoder().encode(state))])
            } catch { return try! JSONSerialization.data(withJSONObject: ["version":1,"error":error.localizedDescription]) }
        }
        func saved() -> Workspaces? { WorkspacesStore.load(from: url) }
    }
    private struct Output: Sendable { var status: Int32; var out: String; var err: String }
    private func run(_ binary: String, _ args: [String], _ env: [String: String]) async throws -> Output {
        try await Task.detached { try self.runSync(binary, args, env) }.value
    }
    private func runSync(_ binary: String, _ args: [String], _ env: [String: String]) throws -> Output {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("texo-cli-output-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let stdout = directory.appendingPathComponent("out"), stderr = directory.appendingPathComponent("err")
            FileManager.default.createFile(atPath: stdout.path, contents: nil)
            FileManager.default.createFile(atPath: stderr.path, contents: nil)
            let out = try FileHandle(forWritingTo: stdout), err = try FileHandle(forWritingTo: stderr)
            defer { try? out.close(); try? err.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary); process.arguments = args
            process.environment = env; process.standardOutput = out; process.standardError = err
            try process.run()
            let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: deadline)
            process.waitUntilExit()
            deadline.cancel()
            return Output(status: process.terminationStatus,
                          out: String(decoding: try Data(contentsOf: stdout), as: UTF8.self),
                          err: args.joined(separator: " ") + "\n" + String(decoding: try Data(contentsOf: stderr), as: UTF8.self))
    }
    private func object(_ output: Output) throws -> [String: Any] {
        #expect(output.status == 0, "\(output.err)")
        return try #require(JSONSerialization.jsonObject(with: Data(output.out.utf8)) as? [String: Any])
    }

    @Test func delayedAndFragmentedRequestsStayConnected() async throws {
        let root = URL(fileURLWithPath: "/tmp/texo-ipc-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try WorkspaceCommandServer(root: root.path) { _ in Data(#"{"version":1,"value":{"list":[]}}"#.utf8) }
        defer { server.stop() }
        let script = """
        import socket,time,json,sys
        for _ in range(5):
            with socket.socket(socket.AF_UNIX) as s:
                s.settimeout(2);s.connect(sys.argv[1]);time.sleep(.05)
                s.sendall(b'{"op":');time.sleep(.05);s.sendall(b'"query"}\\n')
                assert json.loads(s.makefile().readline())['version']==1
        """
        let output = try await run("/usr/bin/python3", ["-c", script, root.appendingPathComponent("run/layout.sock").path], ProcessInfo.processInfo.environment)
        #expect(output.status == 0, "\(output.err)")
    }

    /// Opt-in: builds are supplied by the caller, never install or touch the real TEXO_HOME.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TEXO_CLI_TEST_BIN"] != nil))
    func realCLIAndBrokerUseTheNativeSocketAndStableIDs() async throws {
        let binary = try #require(ProcessInfo.processInfo.environment["TEXO_CLI_TEST_BIN"])
        let root = URL(fileURLWithPath: "/tmp/texo-cli-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var env = ProcessInfo.processInfo.environment
        for key in ["TEXO_SESSION", "TEXO_WORKSPACE", "TEXO_REMOTE"] { env.removeValue(forKey: key) }
        env["TEXO_HOME"] = root.path
        let broker = Process()
        broker.executableURL = URL(fileURLWithPath: binary).deletingLastPathComponent().appendingPathComponent("texo-broker")
        broker.environment = env; broker.standardOutput = FileHandle.nullDevice; broker.standardError = FileHandle.nullDevice
        try broker.run()
        defer { if broker.isRunning { broker.terminate() } }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("run/broker.sock").path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let host = Host(initial(), root: root)
        let server = try WorkspaceCommandServer(root: root.path) { await host.handle($0) }
        defer { server.stop() }
        let pm = try await run(binary, ["files", "--workspace", "pm", root.path], env)
        #expect(pm.status == 0, "\(pm.err)")
        let pmID = pm.out.trimmingCharacters(in: .whitespacesAndNewlines)
        try await host.adopt(pmID, folder: "docs")
        env["TEXO_SESSION"] = pmID
        let ui = try object(await run(binary, ["workspace", "current", "--json"], env))
        #expect((ui["workspace"] as? [String: Any])?["id"] as? String == "ui")
        let owned = try object(await run(binary, ["workspace", "of", "--json"], env))
        #expect((owned["workspace"] as? [String: Any])?["id"] as? String == "pm")
        let groups = try object(await run(binary, ["folder", "ls", "--workspace", "pm", "--json"], env))
        #expect((groups["folders"] as? [[String: Any]])?.contains { $0["id"] as? String == "work" } == true)
        // Keep the successful legacy /layout/op → native account-host route
        // covered as well as the no-host rejection in Android's stdio fixture.
        let stdioScript = """
        import json,struct,subprocess,sys
        p=subprocess.Popen([sys.argv[1],'serve','--stdio'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
        def read(n):
            out=b''
            while len(out)<n:
                chunk=p.stdout.read(n-len(out))
                assert chunk,'stdio closed'
                out+=chunk
            return out
        try:
            body=json.dumps({'op':'set_tag_color','workspace':'pm','tag':'发布','color':'red'})
            request=json.dumps({'op':'post','path':'/layout/op','body':body}).encode()
            p.stdin.write(struct.pack('>IBI',1,1,len(request))+request);p.stdin.flush()
            seq,tag,n=struct.unpack('>IBI',read(9));assert (seq,tag)==(1,129) and n<16777216
            response=read(n);assert struct.unpack('>H',response[:2])[0]==200,response
            state=json.loads(response[2:])
            assert next(w for w in state['list'] if w['id']=='pm')['layout']['tagColors']['发布']=='red'
        finally:
            p.terminate();p.wait(timeout=5)
        """
        let legacy = try await run("/usr/bin/python3", ["-c", stdioScript, binary], env)
        #expect(legacy.status == 0, "\(legacy.err)")
        let requestID = UUID().uuidString
        let created = try await run(binary, ["files", "--request-id", requestID, root.path], env)
        #expect(created.status == 0, "\(created.err)")
        let child = created.out.trimmingCharacters(in: .whitespacesAndNewlines)
        let receipt = try object(await run(binary, ["creation", requestID], env))
        let intent = (receipt["receipt"] as? [String: Any])?["intent"] as? [String: Any]
        #expect(intent?["workspace"] as? String == "pm")
        #expect(intent?["folder"] as? String == "docs")
        try await host.adopt(child, folder: "docs")
        let moved = try object(await run(binary, ["session", "move", child, "--workspace", "pm", "--folder", "work", "--json"], env))
        #expect((moved["session"] as? [String: Any])?["folder_id"] as? String == "work")
        let marked = try object(await run(binary, ["session", "set", child, "--tag", "项目=coai-context", "--tag", "模块=ctx CLI", "--priority", "high", "--status", "doing", "--json"], env))
        #expect((marked["session"] as? [String: Any])?["priority"] as? String == "high")
        _ = try object(await run(binary, ["session", "rename", child, "执行任务", "--json"], env))
        let show = try object(await run(binary, ["session", "show", child, "--json"], env))
        #expect((show["session"] as? [String: Any])?["title"] as? String == "执行任务")
        #expect((show["session"] as? [String: Any])?["item_status"] as? String == "doing")
        let listed = try object(await run(binary, ["session", "ls", "--workspace", "pm", "--folder", "work", "--json"], env))
        #expect((listed["sessions"] as? [[String: Any]])?.count == 1)
        let flat = try object(await run(binary, ["ls", "--json"], env))
        #expect((flat["sessions"] as? [[String: Any]])?.count == 2)
        let invalid = try await run(binary, ["session", "move", child, "--workspace", "ui", "--folder", "work", "--json"], env)
        #expect(invalid.status != 0)
        #expect(await host.saved()?.owner(of: child) == "pm")
        _ = try object(await run(binary, ["session", "set", child, "--clear-tags", "--priority", "none", "--status", "none", "--json"], env))
        #expect(await host.saved()?["pm"]?.layout.tags(of: child).isEmpty == true)
        _ = try object(await run(binary, ["session", "rename", child, "--auto", "--json"], env))
        var noCaller = env; noCaller.removeValue(forKey: "TEXO_SESSION")
        #expect(try await run(binary, ["session", "show", "--json"], noCaller).status != 0)
        #expect(try await run(binary, ["--remote", "other", "workspace", "ls", "--json"], env).status != 0)
        // A stale compatibility projection must never become a successful query
        // or a creation fallback when the authoritative host is unavailable.
        #expect(WorkspacesStore.save(initial(), to: root.appendingPathComponent("workspaces.json")))
        server.stop()
        // An absent socket now selects the headless Core host (9e77d1dc).
        // A stale native socket must still fail closed instead of using a cache.
        try Data().write(to: root.appendingPathComponent("run/layout.sock"))
        let unavailable = try await run(binary, ["workspace", "ls", "--json"], env)
        #expect(unavailable.status != 0 && unavailable.out.isEmpty)
        let refusedCreation = try await run(binary, ["files", root.path], env)
        #expect(refusedCreation.status != 0 && refusedCreation.out.isEmpty)
    }
}
