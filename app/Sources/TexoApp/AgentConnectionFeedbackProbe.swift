import TexoCore
import Foundation

/// Production model and composer with controlled network callbacks; no window or model API calls.
enum AgentConnectionFeedbackProbe {
    private final class Wire: AgentPanelConnection, @unchecked Sendable {
        let output: SessionConnection.OnOutput
        let close: @Sendable () -> Void
        var prompts = 0
        var sent: [[String: Any]] = []
        var detached = false
        init(output: @escaping SessionConnection.OnOutput, close: @escaping @Sendable () -> Void) {
            self.output = output; self.close = close
        }
        func send(_ object: [String: Any]) throws {
            sent.append(object)
            if object["type"] as? String == "prompt" { prompts += 1 }
        }
        func detach() { detached = true }
        func feed(_ event: [String: Any]) {
            output(try! JSONSerialization.data(withJSONObject: event) + Data([10]), .output)
        }
    }
    private final class Transport: AgentPanelTransport {
        var wires: [Wire] = []
        var fails = false
        func connect(target: AttachTarget, agentSync: AgentSyncRequest?, onOutput: @escaping SessionConnection.OnOutput,
                     onExit: @escaping SessionConnection.OnExit, onClose: @escaping @Sendable () -> Void,
                     onError: @escaping @Sendable (String) -> Void) throws -> any AgentPanelConnection {
            if fails { throw CocoaError(.fileNoSuchFile) }
            let wire = Wire(output: onOutput, close: onClose)
            wires.append(wire)
            return wire
        }
    }
    private struct Cache: AgentPanelCaching {
        func load<Value: Decodable & Sendable>(identity: String, as: Value.Type) async -> Value? { nil }
        func save<Value: Encodable & Sendable>(_ value: Value, identity: String) {}
    }

    @MainActor static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("agent-connection-feedback")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = true
        func check(_ name: String, _ value: Bool) {
            print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok
        }
        func users(_ model: AgentStreamModel) -> [AgentStreamMessage] {
            model.rows.flatMap { row -> [AgentStreamMessage] in
                if case .user(let message) = row { return [message] }; return []
            }
        }
        let transport = Transport()
        let model = AgentStreamModel(sessionID: "connection", hostIdentity: "isolated", target: .direct(socket: "unused"),
            agentRemote: "test-machine", transport: transport, panelCache: Cache(),
            connectionWait: .milliseconds(150), deliveryWait: .milliseconds(150))
        defer { model.detach() }
        check("fixture attaches", ProbeSupport.waitFor(timeout: 1) { transport.wires.count == 1 })
        let cached = AgentStreamModel(probeSessionID: "cache")
        cached.ingestForProbe("{\"type\":\"configuration_applied\",\"seq\":1,\"model\":\"cached\"}")
        try! model.restorePanelForProbe(cached.cachedPanelForProbe())
        cached.detach()
        model.composer.draft = "连接后再发送的草稿"
        check("cached readiness and an open forwarding socket do not permit sending", model.configurationReady
              && !model.connected && !model.canSubmit(model.composer.draft))
        check("offline submission retains draft without a local sending echo", !model.composer.submit(using: model.send)
              && model.composer.draft == "连接后再发送的草稿" && users(model).isEmpty)
        check("silent remote gets explicit timeout feedback", ProbeSupport.waitFor(timeout: 1) {
            model.composer.connectionError?.contains("连接超时") == true
        } && !model.connected && transport.wires[0].detached)
        model.error = "附件保存失败，请重新选择位置。"
        model.reconnect()
        check("explicit reconnect retains unresolved connection feedback", transport.wires.count == 2
              && model.composer.connectionError != nil && !model.connected)
        transport.wires[0].feed(["type": "configuration_applied", "seq": 1])
        ProbeSupport.settle(0.03)
        check("a retired connection cannot clear current feedback", !model.connected && model.composer.connectionError != nil)
        let wire = transport.wires[1]
        wire.feed(["type": "configuration_applied", "seq": 2, "model": "test"])
        check("live response clears only connection feedback", ProbeSupport.waitFor(timeout: 1) { model.connected }
              && model.composer.connectionError == nil && model.composer.feedbackError?.contains("附件保存失败") == true)
        check("reconnecting never sends the draft", wire.prompts == 0 && model.composer.draft == "连接后再发送的草稿")
        check("ready submission is accepted once", model.composer.submit(using: model.send) && wire.prompts == 1)
        check("a missing receipt becomes unconfirmed with visible feedback", ProbeSupport.waitFor(timeout: 1) {
            users(model).last?.deliveryStatus == .unconfirmed && model.composer.connectionError?.contains("尚未确认送达") == true
        })
        check("receipt timeout does not falsely declare a network disconnect", model.connected && wire.prompts == 1)
        wire.feed(["type": "user_message", "seq": 3, "text": "连接后再发送的草稿"])
        check("late receipt confirms exactly one message and clears delivery feedback", ProbeSupport.waitFor(timeout: 1) {
            users(model).count == 1 && users(model).first?.deliveryStatus == nil && model.composer.connectionError == nil
        } && model.composer.feedbackError?.contains("附件保存失败") == true)
        check("a second prompt is accepted", model.send("断线前发送的消息"))
        wire.close()
        check("disconnect immediately replaces sending with an honest status", ProbeSupport.waitFor(timeout: 1) {
            !model.connected && users(model).last?.deliveryStatus == .unconfirmed
                && model.composer.connectionError?.contains("连接已断开") == true
        })
        model.reconnect()
        let reconnected = transport.wires.last!
        reconnected.feed(["type": "configuration_applied", "seq": 4, "model": "test"])
        check("recovery retains the outstanding delivery warning", ProbeSupport.waitFor(timeout: 1) { model.connected }
              && model.composer.connectionError?.contains("尚未确认送达") == true)
        check("connection recovery never resends execution input", reconnected.prompts == 0 && wire.prompts == 2)
        reconnected.feed(["type": "user_message", "seq": 5, "text": "断线前发送的消息"])
        check("replayed receipt resolves retained input without duplication", ProbeSupport.waitFor(timeout: 1) {
            users(model).count == 2 && users(model).allSatisfy { $0.deliveryStatus == nil } && model.composer.connectionError == nil
        })
        let other = AgentStreamModel(probeSessionID: "other-window")
        defer { other.detach() }
        check("connection errors stay with their originating session", other.composer.feedbackError == nil)
        transport.fails = true
        model.reconnect()
        check("a rejected connection has immediate feedback and blocks sending", !model.connected
              && model.composer.connectionError?.contains("无法连接远端") == true && !model.canSubmit("不得发送"))
        let configuration = AgentStreamModel(probeSessionID: "configuration")
        defer { configuration.detach() }
        configuration.ingestForProbe("{\"type\":\"configuration_required\",\"seq\":1,\"message\":\"请配置模型\"}")
        check("configuration failures still expose their own feedback", configuration.composer.feedbackError == "请配置模型")
        configuration.ingestForProbe("{\"type\":\"configuration_applied\",\"seq\":2}")
        check("a confirmed configuration change clears its own error", configuration.composer.feedbackError == nil)

        let receiptTransport = Transport()
        let receiptModel = AgentStreamModel(sessionID: "receipt", hostIdentity: "isolated-receipt", target: .direct(socket: "unused"),
            transport: receiptTransport, panelCache: Cache(), connectionWait: .seconds(2), deliveryWait: .milliseconds(80))
        defer { receiptModel.detach() }
        check("receipt fixture attaches", ProbeSupport.waitFor(timeout: 1) { receiptTransport.wires.count == 1 })
        let receiptWire = receiptTransport.wires[0]
        receiptWire.feed(["type": "session_started", "seq": 1, "agent": "claude", "prompt_instance": "runtime-a", "capabilities": ["prompt_receipts_v1"]])
        receiptWire.feed(["type": "configuration_applied", "seq": 2])
        check("receipt-capable runtime is ready", ProbeSupport.waitFor(timeout: 1) { receiptModel.connected && receiptModel.configurationReady })
        check("identified message sends once", receiptModel.send("同一句话"))
        let first = receiptWire.sent.first { $0["type"] as? String == "prompt" }!
        let requestID = first["request_id"] as! String
        receiptWire.feed(["type": "user_message", "seq": 3, "request_id": "someone-elses-message", "text": "同一句话"])
        check("another identical message cannot acknowledge this request", ProbeSupport.waitFor(timeout: 1) {
            users(receiptModel).count == 2 && users(receiptModel).contains { $0.deliveryStatus != nil }
        })
        check("receipt timeout automatically queries the original ID", ProbeSupport.waitFor(timeout: 1) {
            receiptWire.sent.contains { $0["type"] as? String == "prompt_status" && $0["request_id"] as? String == requestID }
        } && receiptWire.prompts == 1)
        receiptWire.feed(["type": "prompt_delivery", "request_id": requestID, "status": "unknown"])
        ProbeSupport.settle(0.03)
        check("unknown delivery cannot replay execution", receiptWire.prompts == 1)
        receiptWire.feed(["type": "prompt_delivery", "request_id": requestID, "status": "not_received", "instance": "runtime-a"])
        check("confirmed absence retries the same ID once", ProbeSupport.waitFor(timeout: 1) { receiptWire.prompts == 2 }
              && receiptWire.sent.filter { $0["type"] as? String == "prompt" }.allSatisfy { $0["request_id"] as? String == requestID })
        receiptWire.feed(["type": "prompt_delivery", "request_id": requestID, "status": "not_received", "instance": "runtime-a"])
        ProbeSupport.settle(0.03)
        check("repeated negative receipts do not loop", receiptWire.prompts == 2)
        let accepted: [String: Any] = ["type": "prompt_delivery", "request_id": requestID, "status": "accepted",
            "event": ["type": "user_message", "seq": 4, "request_id": requestID, "text": "同一句话"]]
        receiptWire.feed(accepted)
        check("original runtime receipt clears the warning and merges once", ProbeSupport.waitFor(timeout: 1) {
            users(receiptModel).count == 2 && users(receiptModel).allSatisfy { $0.deliveryStatus == nil }
                && receiptModel.composer.connectionError == nil
        })
        receiptWire.feed(accepted)
        ProbeSupport.settle(0.03)
        check("repeated receipts remain idempotent", users(receiptModel).count == 2)
        receiptModel.composer.draft = "保留草稿"
        check("a pending message retains its sending runtime", receiptModel.send("恢复时尚未确认的消息"))
        let pendingID = receiptWire.sent.last { $0["type"] as? String == "prompt" }!["request_id"] as! String
        receiptWire.feed(["type": "runtime_recovery", "serial": 1, "phase": "retrying", "message": "正在恢复会话，1/3"])
        check("recovery retains the draft and disables submission", ProbeSupport.waitFor(timeout: 1) {
            receiptModel.recoveryLabel != nil && receiptModel.canEditDraft && !receiptModel.canSubmit(receiptModel.composer.draft)
        } && receiptModel.composer.draft == "保留草稿")
        receiptWire.feed(["type": "session_started", "seq": 5, "agent": "claude", "prompt_instance": "runtime-b", "capabilities": ["prompt_receipts_v1"]])
        receiptWire.feed(["type": "configuration_applied", "seq": 6])
        receiptWire.feed(["type": "runtime_recovery", "serial": 2, "phase": "restored"])
        check("restored runtime reopens the same composer", ProbeSupport.waitFor(timeout: 1) {
            receiptModel.recoveryLabel == nil && receiptModel.canSubmit(receiptModel.composer.draft)
        } && receiptWire.prompts == 3)
        receiptWire.feed(["type": "prompt_delivery", "request_id": pendingID, "status": "not_received", "instance": "runtime-b"])
        ProbeSupport.settle(0.03)
        check("a replacement runtime cannot authorize replay of an old message", receiptWire.prompts == 3)
        receiptWire.feed(["type": "runtime_recovery", "serial": 1, "phase": "retrying"])
        ProbeSupport.settle(0.03)
        check("old recovery updates cannot replace restored state", receiptModel.recoveryLabel == nil)
        receiptModel.endDeliveryWait()
        check("ending local delivery wait retains draft and the uncertain message without sending", receiptModel.composer.draft == "保留草稿"
            && users(receiptModel).contains { $0.requestID == pendingID && $0.deliveryStatus == .unconfirmed }
            && receiptWire.prompts == 3 && receiptModel.composer.connectionError == nil)
        let rowCount = receiptModel.rows.count
        receiptWire.feed(["type": "agent_message", "seq": 7, "origin": "texo_recovery", "text": "internal continuation instruction"])
        ProbeSupport.settle(0.03)
        check("internal recovery control does not become chat prose", receiptModel.rows.count == rowCount)
        let literal = "This session is being continued from a previous conversation that ran out of context. The summary below covers the earlier portion of the conversation. Summary: pasted by the user"
        receiptWire.feed(["type": "user_message", "seq": 8, "request_id": "literal-user-message", "tmux_source": "native-submit:user", "text": literal])
        check("identified user text cannot become a synthetic Claude notice", ProbeSupport.waitFor(timeout: 1) {
            users(receiptModel).contains { $0.requestID == "literal-user-message" && $0.text == literal }
        })
        let restoredLiteral = AgentStreamModel(probeSessionID: "literal-cache")
        defer { restoredLiteral.detach() }
        try! restoredLiteral.restorePanelForProbe(receiptModel.cachedPanelForProbe())
        check("cached identified user text preserves its receipt and prose", users(restoredLiteral).contains {
            $0.requestID == "literal-user-message" && $0.text == literal
        })

        let queuedTransport = Transport()
        let queuedModel = AgentStreamModel(sessionID: "receipt-queue", hostIdentity: "isolated-receipt-queue", target: .direct(socket: "unused"),
            transport: queuedTransport, panelCache: Cache(), deliveryWait: .milliseconds(40))
        defer { queuedModel.detach() }
        check("delivery queue fixture attaches", ProbeSupport.waitFor(timeout: 1) { queuedTransport.wires.count == 1 })
        let queuedWire = queuedTransport.wires[0]
        queuedWire.feed(["type": "session_started", "seq": 1, "agent": "claude", "prompt_instance": "runtime-queue", "capabilities": ["prompt_receipts_v1", "steer"]])
        queuedWire.feed(["type": "configuration_applied", "seq": 2])
        check("first queue message begins verification", ProbeSupport.waitFor(timeout: 1) { queuedModel.connected && queuedModel.configurationReady }
            && queuedModel.send("第一条") && ProbeSupport.waitFor(timeout: 1) { queuedWire.sent.contains { $0["type"] as? String == "prompt_status" } })
        check("second queue message sends during the first verification", queuedModel.send("第二条"))
        let secondID = queuedWire.sent.last { $0["type"] as? String == "prompt" }?["request_id"] as? String
        check("a later pending message gets its own bounded verification", secondID != nil && ProbeSupport.waitFor(timeout: 16) {
            queuedWire.sent.contains { $0["type"] as? String == "prompt_status" && $0["request_id"] as? String == secondID }
        } && queuedWire.prompts == 2)

        func errorTexts(_ model: AgentStreamModel) -> [String] {
            model.rows.compactMap { row in
                if case .error(let m) = row { return m.text }
                return nil
            }
        }
        let exitModel = AgentStreamModel(probeSessionID: "recoverable-exit")
        defer { exitModel.detach() }
        exitModel.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"claude"}"#)
        exitModel.ingestForProbe(#"{"type":"assistant_message","seq":2,"text":"previous reply"}"#)
        exitModel.ingestForProbe(#"{"type":"turn_completed","seq":3}"#)
        exitModel.ingestForProbe(#"{"type":"turn_failed","seq":4,"message":"Claude Code 已退出。"}"#)
        check("active runtime exit banner stays visible before recovery", errorTexts(exitModel) == ["Claude Code 已退出。"] && exitModel.error == "Claude Code 已退出。")
        exitModel.ingestForProbe(#"{"type":"turn_completed","seq":5,"cancelled":true}"#)
        check("in-place restart clears stale exit banner and composer error", errorTexts(exitModel).isEmpty && exitModel.error == nil)
        exitModel.ingestForProbe(#"{"type":"turn_failed","seq":6,"reason":"runtime_exited","message":"Claude Code 已退出。"}"#)
        check("subsequent exit reappears when still unrecovered", errorTexts(exitModel) == ["Claude Code 已退出。"])
        exitModel.ingestForProbe(#"{"type":"user_message","seq":7,"text":"很多会话都推退出了"}"#)
        exitModel.ingestForProbe(#"{"type":"turn_started","seq":8}"#)
        check("resumed turn hides stale exit banner while retaining canonical history", errorTexts(exitModel).isEmpty && exitModel.error == nil && exitModel.messages.contains { $0.id == 6 && $0.role == .error })
        exitModel.ingestForProbe(#"{"type":"turn_failed","seq":9,"message":"Selected model is at capacity."}"#)
        exitModel.ingestForProbe(#"{"type":"turn_started","seq":10}"#)
        check("non-disconnect turn failures remain visible in transcript", errorTexts(exitModel) == ["Selected model is at capacity."])
        let restoredExit = AgentStreamModel(probeSessionID: "recoverable-exit-cache")
        defer { restoredExit.detach() }
        try! restoredExit.restorePanelForProbe(exitModel.cachedPanelForProbe())
        check("restored cache keeps superseded exit hidden and model error visible", errorTexts(restoredExit) == ["Selected model is at capacity."])

        let interruptModel = AgentStreamModel(probeSessionID: "recoverable-interrupted")
        defer { interruptModel.detach() }
        interruptModel.ingestForProbe(#"{"type":"turn_failed","seq":10,"reason":"turn_interrupted","message":"Recovered an interrupted turn; unrecorded actions will not be replayed."}"#)
        interruptModel.ingestForProbe(#"{"type":"session_started","seq":11,"agent":"texo-agent"}"#)
        check("turn_interrupted warning survives startup session_started", errorTexts(interruptModel).count == 1)
        interruptModel.ingestForProbe(#"{"type":"user_message","seq":12,"text":"继续"}"#)
        interruptModel.ingestForProbe(#"{"type":"turn_started","seq":13}"#)
        check("turn_interrupted warning hides once a newer turn resumes", errorTexts(interruptModel).isEmpty)

        let authModel = AgentStreamModel(probeSessionID: "recoverable-auth")
        defer { authModel.detach() }
        let legacyAuth = #"{"type":"configuration_error","seq":2,"message":"Antigravity：Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session."}"#
        authModel.ingestForProbe(legacyAuth)
        authModel.ingestForProbe(#"{"type":"configuration_error","seq":3,"reason":"auth_required","message":"Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session."}"#)
        authModel.ingestForProbe(#"{"type":"user_message","seq":4,"text":"如何了"}"#)
        authModel.ingestForProbe(#"{"type":"session_started","seq":5,"agent":"antigravity"}"#)
        authModel.ingestForProbe(#"{"type":"configuration_applied","seq":6,"source":"antigravity","provisional":true}"#)
        check("duplicate auth errors collapse and stay visible until confirmed recovery", errorTexts(authModel).count == 1 && authModel.error != nil)
        authModel.ingestForProbe(#"{"type":"configuration_applied","seq":7,"source":"antigravity","model":"gemini-test"}"#)
        check("confirmed configuration_applied hides stale auth banner and clears composer error", errorTexts(authModel).isEmpty && authModel.error == nil)

        return ok
    }
}
