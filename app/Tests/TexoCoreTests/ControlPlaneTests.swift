import Foundation
import Testing
@testable import TexoCore

struct ControlPlaneTests {
    @Test func queryEnvelope() throws {
        let json = BrokerRequest.controlPlaneQuery(op: "task.list", args: ["workspace": .string("ws")]).json(seq: 7)
        let expected = #"{"seq":7,"req":"control_plane_query","query":{"v":1,"op":"task.list","args":{"workspace":"ws"}}}"#
        #expect(try JSONSerialization.data(withJSONObject: json, options: .sortedKeys) == JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: Data(expected.utf8)), options: .sortedKeys))
    }
    @Test func commandEnvelope() throws {
        let json = BrokerRequest.controlPlaneCommand(requestId: "mac:click-1", op: "task.cancel", args: ["id": .string("a")]).json(seq: 2)
        let c = try #require(json["command"] as? [String: Any])
        #expect(json["req"] as? String == "control_plane_command")
        #expect(c["v"] as? Int == 1); #expect(c["request_id"] as? String == "mac:click-1")
        #expect(c["op"] as? String == "task.cancel"); #expect((c["args"] as? [String: String]) == ["id": "a"])
    }
    @Test func replyAndEventPreserveLargeFence() throws {
        let value = ControlPlaneValue.object(["fencing_token": .integer(9007199254740993)])
        #expect(try BrokerDecoder.decode(line: #"{"res":"control_plane_reply","seq":3,"reply":{"fencing_token":9007199254740993}}"#) == .response(seq: 3, .controlPlaneReply(value)))
        #expect(try BrokerDecoder.decode(line: #"{"event":"control_plane_changed","scope":"control_plane","seq":9007199254740993}"#) == .event(.controlPlaneChanged(scope: "control_plane", seq: 9007199254740993)))
    }
    @Test func legacyAndUnknownCompatibility() throws {
        #expect(try BrokerDecoder.decode(line: #"{"res":"ok","seq":1}"#) == .response(seq: 1, .ok))
        #expect(try BrokerDecoder.decode(line: #"{"res":"error","seq":4,"message":"unknown variant control_plane_query"}"#) == .response(seq: 4, .error("unknown variant control_plane_query")))
        #expect(throws: BrokerProtocolError.self) { try BrokerDecoder.decode(line: #"{"event":"future_event"}"#) }
        let task = try JSONDecoder().decode(ControlPlaneTask.self, from: Data(#"{"entity_id":"t","status":"future_status","new_field":true}"#.utf8))
        #expect(task.status == .unknown); #expect(task.historySessions.isEmpty)
    }
    @Test func taskWireRoundTrip() throws {
        let json = #"{"entity_id":"t","task_id":"t","workspace":"w","title":"test","prompt":"p","status":"needs_attention","priority":0,"runner_node":"mac","session_id":"s","fencing_token":9007199254740993,"summary":"review","evidence_refs":["path",{"url":"file"}],"history_sessions":["s","old"],"attention_reason":"lost_lease","review_note":"check","created_ms":5,"updated_ms":8,"constraints":{"agent":"codex","tags":["a"]}}"#
        let task = try JSONDecoder().decode(ControlPlaneTask.self, from: Data(json.utf8))
        #expect(task.entityId == "t" && task.taskId == "t" && task.status.label == "Pending")
        #expect(task.fencingToken == 9007199254740993 && task.historySessions == ["s", "old"])
        #expect(task.constraints["agent"] == .string("codex"))
        #expect(try JSONDecoder().decode(ControlPlaneTask.self, from: JSONEncoder().encode(task)) == task)
    }
    @Test func approvalWireRoundTrip() throws {
        let json = #"{"entity_id":"a","title":"review","summary":"s","severity":"high","status":"resolved","raised_by":"node","options":[{"id":"yes","effect":"reopen_cycle"}],"decision":{"option_id":"yes","effect":"reopen_cycle","note":"ok","head":"abc","decided_by":"human","decided_ms":4,"fencing_token":1},"evidence_refs":["commit"],"created_ms":1,"updated_ms":4}"#
        let a = try JSONDecoder().decode(ControlPlaneApproval.self, from: Data(json.utf8))
        #expect(a.options.first?.label == "" && a.options.first?.effect == "reopen_cycle")
        #expect(a.decision?.decidedBy == "human" && a.decision?.head == "abc")
        #expect(try JSONDecoder().decode(ControlPlaneApproval.self, from: JSONEncoder().encode(a)) == a)
    }
    @Test(arguments: [#"{"role":"leader","fencing_token":5,"expires_at":99}"#, #"{"role":"standby","leader_node":"n","fencing_token":5,"expires_at":99}"#, #"{"role":"standby","leader_node":null,"fencing_token":0,"expires_at":0}"#, #"{"role":"local_only"}"#])
    func haWireRoundTrip(json: String) throws {
        let v = try JSONDecoder().decode(ControlPlaneHaRole.self, from: Data(json.utf8))
        #expect(try JSONDecoder().decode(ControlPlaneHaRole.self, from: JSONEncoder().encode(v)) == v)
    }
    @Test func summaryAndLocks() throws {
        let summary = try JSONDecoder().decode(ControlPlaneTaskSummary.self, from: Data(#"{"queued":3,"running":2,"needs_attention":1,"in_review":4,"done":5,"open_escalations":6,"active_locks":7}"#.utf8))
        #expect(summary.queued == 3 && summary.cancelled == 0 && summary.openEscalations == 6)
        let lock = try JSONDecoder().decode(ControlPlaneResourceLock.self, from: Data(#"{"entity_id":"device:x","kind":"device","resource_id":"x","holder_node":"mac","session_id":"s","fencing_token":10,"expires_ms":9000,"reason":null}"#.utf8))
        #expect(lock.resourceId == "x" && lock.holderNode == "mac" && lock.expiresMs == 9000)
        #expect(try JSONDecoder().decode(ControlPlaneResourceLock.self, from: JSONEncoder().encode(lock)) == lock)
    }
    @Test func allQueriesAndCommands() async throws {
        let spy = ControlPlaneCoreSpy()
        let client = ControlPlaneClient { await spy.respond($0) }
        _ = try await client.listTasks(status: .running, workspace: "w")
        _ = try await client.getTask(id: "t"); _ = try await client.taskSummary(workspace: "w")
        _ = try await client.listApprovals(status: "open", workspace: "w")
        _ = try await client.haStatus(scopeId: "s"); _ = try await client.listLocks(all: true)
        _ = try await client.createTask(requestId: "create-1", title: "t", prompt: "p", workspace: "w", priority: 3, role: "dev", agent: "codex", tags: ["a"])
        _ = try await client.approveTask(requestId: "approve-1", id: "t", note: "ok")
        _ = try await client.rejectTask(requestId: "reject-1", id: "t", note: "redo")
        _ = try await client.cancelTask(requestId: "cancel-1", id: "t")
        _ = try await client.resolveApproval(requestId: "resolve-1", id: "a", optionId: "o", note: "n", head: "h")
        _ = try await client.haStepDown(requestId: "step-1", scopeId: "s")
        let requests = await spy.requests
        #expect(requests.count == 12)
        let commands = requests.compactMap { req -> (String, String, [String: ControlPlaneValue])? in
            if case .controlPlaneCommand(let id, let op, let args) = req { return (id, op, args) }; return nil
        }
        #expect(commands.map { $0.0 } == ["create-1", "approve-1", "reject-1", "cancel-1", "resolve-1", "step-1"])
        #expect(commands.map { $0.1 } == ["task.create", "task.approve", "task.reject", "task.cancel", "approval.resolve", "ha.step_down"])
        #expect(commands[0].2["constraints"] == .object(["role": .string("dev"), "agent": .string("codex"), "tags": .array([.string("a")])]))
        #expect(commands[4].2 == ["id": .string("a"), "option_id": .string("o"), "note": .string("n"), "head": .string("h")])
        if case .controlPlaneQuery(let op, let args) = requests[0] { #expect(op == "task.list" && args == ["status": .string("running"), "workspace": .string("w")]) }
        else { Issue.record("missing query") }
    }
    @Test func unsupportedBrokerProducesClearDegradation() async {
        let client = ControlPlaneClient { _ in .error("unknown variant control_plane_query") }
        do { _ = try await client.listTasks(); Issue.record("should fail") }
        catch { #expect(error.localizedDescription.contains("升级 Core")) }
    }
    @Test func validationDoesNotSendCommands() async {
        let spy = ControlPlaneCoreSpy(), client = ControlPlaneClient { await spy.respond($0) }
        do { _ = try await client.createTask(requestId: "id", title: " ", prompt: "p", workspace: "w"); Issue.record("invalid title") } catch {}
        do { _ = try await client.rejectTask(requestId: "id", id: "t", note: " "); Issue.record("invalid note") } catch {}
        #expect(await spy.requests.isEmpty)
    }
    @Test func offlineReadsAndRejectsMutation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = ControlPlaneClient.localReadOnly(root: root.path)
        #expect(try await client.listTasks().isEmpty); #expect(try await client.listApprovals().isEmpty)
        do { _ = try await client.cancelTask(requestId: "cancel", id: "t"); Issue.record("offline mutation") }
        catch { #expect(error.localizedDescription.contains("只读")) }
    }
    @Test func autoDispatchTaskFieldsAndDispatchStatusRoundTrip() throws {
        let taskJson = #"{"entity_id":"t2","workspace":"w","folder":"fld-1","title":"Auto","prompt":"Do work","status":"running","priority":1,"runner_node":"mac","session_id":"s2","fencing_token":3,"creation_request_id":"550e8400-e29b-41d4-a716-446655440000","effective_agent":"codex","effective_model":"gpt-5.4","effective_cwd":"/tmp/cow-s2","isolation_mode":"cow","waiting_reason":"approval_required","dispatch_error":"none","created_ms":1,"updated_ms":2}"#
        let task = try JSONDecoder().decode(ControlPlaneTask.self, from: Data(taskJson.utf8))
        #expect(task.folder == "fld-1")
        #expect(task.creationRequestId == "550e8400-e29b-41d4-a716-446655440000")
        #expect(task.effectiveAgent == "codex" && task.effectiveModel == "gpt-5.4")
        #expect(task.effectiveCwd == "/tmp/cow-s2" && task.isolationMode == "cow")
        #expect(task.waitingReason == "approval_required" && task.dispatchError == "none")
        #expect(try JSONDecoder().decode(ControlPlaneTask.self, from: JSONEncoder().encode(task)) == task)

        let statusJson = #"{"enabled":true,"accept_remote_dispatch":true,"scope_id":"global","max_concurrent_tasks":2,"daily_dispatch_cap":10,"daily_dispatched":4,"default_agent":"antigravity","default_isolation":"cow","ha_role":"leader","dormant":false,"active_tracked":1,"tracked_tasks":[],"deferred":[]}"#
        let status = try JSONDecoder().decode(ControlPlaneDispatchStatus.self, from: Data(statusJson.utf8))
        #expect(status.enabled && status.acceptRemoteDispatch && !status.dormant)
        #expect(status.maxConcurrentTasks == 2 && status.dailyDispatchCap == 10 && status.dailyDispatched == 4)
        #expect(status.haRole == "leader" && status.activeTracked == 1)
    }
    @Test func extendedCreateTaskAndAutoDispatchTogglePreserveSiblingSettings() async throws {
        let spy = ControlPlaneCoreSpy()
        let client = ControlPlaneClient { await spy.respond($0) }
        _ = try await client.createTask(
            requestId: "c-ext", title: "Title", prompt: "Prompt", workspace: "ws-1", priority: 0,
            role: nil, agent: "codex", tags: [], folder: "fld-9", model: "gpt-5.4",
            machine: "demo-agent", isolation: "worktree", cwd: "/srv/repo", routerPolicy: "codex_fast"
        )
        _ = try await client.dispatchStatus()
        _ = try await client.dispatchTick(requestId: "tick-1")
        try await client.setAutoDispatchEnabled(true)

        let reqs = await spy.requests
        #expect(reqs.count == 5)
        if case .controlPlaneCommand(let id, let op, let args) = reqs[0] {
            #expect(id == "c-ext" && op == "task.create" && args["folder"] == .string("fld-9"))
            #expect(args["constraints"] == .object([
                "agent": .string("codex"),
                "model": .string("gpt-5.4"),
                "machine": .string("demo-agent"),
                "isolation": .string("worktree"),
                "cwd": .string("/srv/repo"),
                "router_policy": .string("codex_fast"),
            ]))
        } else { Issue.record("missing task.create") }
        if case .controlPlaneQuery(let op, _) = reqs[1] { #expect(op == "dispatch.status") }
        else { Issue.record("missing dispatch.status") }
        if case .controlPlaneCommand(_, let op, _) = reqs[2] { #expect(op == "dispatch.tick") }
        else { Issue.record("missing dispatch.tick") }
        if case .engineSettingsPatch(let data) = reqs[4] {
            let patch = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let ad = try #require(patch["auto_dispatch"] as? [String: Any])
            #expect(ad["enabled"] as? Bool == true)
            #expect(ad["max_concurrent_tasks"] as? Int == 2)
            #expect(ad["daily_dispatch_cap"] as? Int == 10)
        } else { Issue.record("missing engineSettingsPatch") }
    }
}

private actor ControlPlaneCoreSpy {
    var requests: [BrokerRequest] = []
    func respond(_ req: BrokerRequest) -> BrokerResponse {
        requests.append(req)
        switch req {
        case .controlPlaneQuery(let op, _):
            if op == "ha.status" { return .controlPlaneReply(.object(["role": .string("local_only")])) }
            if op.hasSuffix("list") { return .controlPlaneReply(.array([])) }
            return .controlPlaneReply(.object([:]))
        case .engineSettingsGet:
            let data = Data(#"{"auto_dispatch":{"enabled":false,"max_concurrent_tasks":2,"daily_dispatch_cap":10}}"#.utf8)
            return .engineSettings(value: data, revision: 1)
        case .engineSettingsPatch(let patchJSON):
            return .engineSettings(value: patchJSON, revision: 2)
        default: return .controlPlaneReply(.object([:]))
        }
    }
}
