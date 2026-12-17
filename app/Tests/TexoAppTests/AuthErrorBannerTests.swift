import Foundation
import Testing
@testable import TexoApp

@MainActor
struct AuthErrorBannerTests {
    private func feed(_ model: AgentStreamModel, _ event: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: event)
        model.ingestForProbe(String(decoding: data, as: UTF8.self))
    }

    private func errorRows(_ model: AgentStreamModel) -> [AgentStreamMessage] {
        model.rows.compactMap { row in
            if case .error(let m) = row { return m }
            return nil
        }
    }

    @Test func sixDuplicateAuthErrorsCollapseToOneAndIgnoreUserMessageAndProvisionalConfig() throws {
        let model = AgentStreamModel(probeSessionID: "auth-collapse")
        defer { model.detach() }
        try feed(model, ["seq": 1, "type": "session_started", "agent": "antigravity"])
        let legacyMessage = "Antigravity：Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session."
        for seq in 2...7 {
            try feed(model, ["seq": seq, "type": "configuration_error", "message": legacyMessage])
        }
        #expect(errorRows(model).map(\.text) == [legacyMessage])
        #expect(errorRows(model).map(\.id) == [7])
        #expect(model.error == legacyMessage)

        // User message + restart + provisional configuration_applied while still signed out must NOT hide the auth banner.
        try feed(model, ["seq": 8, "type": "user_message", "text": "如何了"])
        try feed(model, ["seq": 9, "type": "session_started", "agent": "antigravity"])
        try feed(model, ["seq": 10, "type": "configuration_applied", "source": "antigravity", "provisional": true])
        #expect(errorRows(model).map(\.text) == [legacyMessage])
        #expect(model.error == legacyMessage)
        #expect(!model.configurationReady)

        // Upgrade mid-outage to clean structured auth_required still collapses with adjacent auth error.
        let cleanMessage = "Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session."
        try feed(model, ["seq": 11, "type": "configuration_error", "reason": "auth_required", "message": cleanMessage])
        #expect(errorRows(model).map(\.text) == [cleanMessage])
        #expect(model.error == cleanMessage)

        // Confirmed configuration_applied hides stale auth banners and clears composer error while keeping canonical history.
        try feed(model, ["seq": 12, "type": "configuration_applied", "source": "antigravity", "model": "gemini-test", "thread_id": "agy-1"])
        #expect(errorRows(model).isEmpty)
        #expect(model.error == nil)
        #expect(model.configurationReady)
        #expect(model.messages.filter { $0.role == .error }.count == 7)
    }

    @Test func subsequentTurnOrAssistantReplyClearsLegacyAuthErrorAndPersistsAcrossCacheRestore() throws {
        let model = AgentStreamModel(probeSessionID: "auth-turn-clear")
        defer { model.detach() }
        let legacyMessage = "Antigravity：Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session."
        try feed(model, ["seq": 1, "type": "configuration_error", "message": legacyMessage])
        try feed(model, ["seq": 2, "type": "configuration_error", "message": legacyMessage])
        #expect(errorRows(model).count == 1)

        try feed(model, ["seq": 3, "type": "turn_started"])
        try feed(model, ["seq": 4, "type": "assistant_message", "text": "已恢复"])
        try feed(model, ["seq": 5, "type": "turn_completed"])
        #expect(errorRows(model).isEmpty)
        #expect(model.error == nil)

        // Even if a legacy cache still carried the stale composer error string, restore clears it when hidden in transcript.
        var cache = try JSONSerialization.jsonObject(with: model.cachedPanelForProbe()) as! [String: Any]
        cache["error"] = legacyMessage
        let cacheData = try JSONSerialization.data(withJSONObject: cache)
        let restored = AgentStreamModel(probeSessionID: "auth-turn-restored")
        defer { restored.detach() }
        try restored.restorePanelForProbe(cacheData)
        #expect(errorRows(restored).isEmpty)
        #expect(restored.error == nil)
    }

    @Test func panelSnapshotCollapsesUnresolvedAuthErrorsAndHidesRecoveredOnes() throws {
        let legacyMessage = "Antigravity：Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session."
        let unrecovered = AgentStreamModel(probeSessionID: "auth-snapshot-unrecovered")
        defer { unrecovered.detach() }
        try feed(unrecovered, [
            "type": "panel_snapshot",
            "version": 1,
            "epoch": "e1",
            "sequence": 7,
            "events": [
                ["seq": 1, "type": "session_started", "agent": "antigravity"],
                ["seq": 2, "type": "configuration_error", "message": legacyMessage],
                ["seq": 3, "type": "configuration_error", "message": legacyMessage],
                ["seq": 4, "type": "configuration_error", "message": legacyMessage],
                ["seq": 5, "type": "user_message", "text": "如何了"],
                ["seq": 6, "type": "configuration_applied", "source": "antigravity"],
            ],
            "state": [
                ["seq": 1, "type": "session_started", "agent": "antigravity"],
                ["seq": 4, "type": "configuration_error", "message": legacyMessage],
            ],
        ])
        #expect(errorRows(unrecovered).count == 1)
        #expect(unrecovered.error == legacyMessage)

        let recovered = AgentStreamModel(probeSessionID: "auth-snapshot-recovered")
        defer { recovered.detach() }
        try feed(recovered, [
            "type": "panel_snapshot",
            "version": 1,
            "epoch": "e1",
            "sequence": 8,
            "events": [
                ["seq": 1, "type": "session_started", "agent": "antigravity"],
                ["seq": 2, "type": "configuration_error", "message": legacyMessage],
                ["seq": 3, "type": "configuration_error", "message": legacyMessage],
                ["seq": 4, "type": "configuration_error", "message": legacyMessage],
            ],
            "state": [
                ["seq": 1, "type": "session_started", "agent": "antigravity"],
                ["seq": 8, "type": "configuration_applied", "source": "antigravity", "model": "gemini-test"],
            ],
        ])
        #expect(errorRows(recovered).isEmpty)
        #expect(recovered.error == nil)
    }

    @Test func consecutiveIdenticalNonAuthErrorsCollapseWhileDistinctErrorsStayVisible() throws {
        let model = AgentStreamModel(probeSessionID: "non-auth-collapse")
        defer { model.detach() }
        try feed(model, ["seq": 1, "type": "model_selection_error", "message": "Model unavailable"])
        try feed(model, ["seq": 2, "type": "model_selection_error", "message": "Model unavailable"])
        try feed(model, ["seq": 3, "type": "permission_mode_error", "message": "Mode unavailable"])
        #expect(errorRows(model).map(\.text) == ["Model unavailable", "Mode unavailable"])
        #expect(errorRows(model).map(\.id) == [2, 3])
    }

    @Test func transientProviderErrorSurvivesSessionAndUserPromptThenHidesAfterRecovery() throws {
        let netMsg = "There was a network issue connecting to the server, please try again."
        let model = AgentStreamModel(probeSessionID: "transient-recovery")
        defer { model.detach() }

        try feed(model, ["seq": 1, "type": "session_started", "agent": "antigravity"])
        try feed(model, ["seq": 2, "type": "user_message", "text": "继续"])
        try feed(model, ["seq": 3, "type": "turn_failed", "code": "network_error", "reason": "transient_error", "message": netMsg])
        #expect(errorRows(model).map(\.text) == [netMsg])
        #expect(model.error == netMsg)

        // Reconnect session_started and an unanswered user_message do NOT hide the banner in transcript.
        try feed(model, ["seq": 4, "type": "session_started", "agent": "antigravity"])
        try feed(model, ["seq": 5, "type": "user_message", "text": "重试"])
        #expect(errorRows(model).map(\.text) == [netMsg])

        // Resuming with turn_started hides the stale transient banner while keeping canonical history.
        try feed(model, ["seq": 6, "type": "turn_started"])
        #expect(errorRows(model).isEmpty)
        #expect(model.error == nil)
        #expect(model.messages.contains { $0.id == 3 && $0.role == .error })

        // Cache restore preserves hidden state even if stale composer error remained in an older cache.
        var cache = try JSONSerialization.jsonObject(with: model.cachedPanelForProbe()) as! [String: Any]
        cache["error"] = netMsg
        let restored = AgentStreamModel(probeSessionID: "transient-cache-restored")
        defer { restored.detach() }
        try restored.restorePanelForProbe(try JSONSerialization.data(withJSONObject: cache))
        #expect(errorRows(restored).isEmpty)
        #expect(restored.error == nil)

        // Retrying and hitting another transient error shows the new error again, then background_started / assistant_message / turn_completed hides it.
        try feed(model, ["seq": 7, "type": "turn_failed", "code": "server_overloaded", "reason": "transient_error", "message": "Our servers are experiencing high traffic right now, please try again in a minute."])
        #expect(errorRows(model).count == 1)
        try feed(model, ["seq": 8, "type": "background_started"])
        #expect(errorRows(model).isEmpty)
        #expect(model.error == nil)

        // Assistant activity without turn_started also hides an earlier transient error.
        try feed(model, ["seq": 9, "type": "turn_failed", "code": "network_error", "reason": "transient_error", "message": netMsg])
        #expect(errorRows(model).map(\.text) == [netMsg])
        try feed(model, ["seq": 10, "type": "assistant_message", "text": "已恢复输出"])
        try feed(model, ["seq": 11, "type": "turn_completed"])
        #expect(errorRows(model).isEmpty)
        #expect(model.error == nil)

        // provider_error is not a recovery class and stays visible after later turns;
        // quota_exhausted hides once a newer turn actually runs.
        try feed(model, ["seq": 12, "type": "turn_failed", "code": "quota_exhausted", "message": "You have exhausted your quota on this model."])
        try feed(model, ["seq": 13, "type": "turn_failed", "code": "provider_error", "message": "Agent execution terminated due to error."])
        try feed(model, ["seq": 14, "type": "turn_started"])
        try feed(model, ["seq": 15, "type": "assistant_message", "text": "后续回复"])
        try feed(model, ["seq": 16, "type": "turn_completed"])
        #expect(errorRows(model).map(\.text) == ["Agent execution terminated due to error."])

        // Snapshot restore hides superseded transient error and keeps non-transient errors.
        let recoveredSnap = AgentStreamModel(probeSessionID: "transient-snapshot-recovered")
        defer { recoveredSnap.detach() }
        try feed(recoveredSnap, [
            "type": "panel_snapshot",
            "version": 1,
            "epoch": "e1",
            "sequence": 4,
            "events": [
                ["seq": 1, "type": "session_started", "agent": "antigravity"],
                ["seq": 2, "type": "turn_failed", "code": "network_error", "reason": "transient_error", "message": netMsg],
                ["seq": 3, "type": "assistant_message", "text": "恢复"],
            ],
            "state": [
                ["seq": 1, "type": "session_started", "agent": "antigravity"],
                ["seq": 4, "type": "turn_completed"],
            ],
        ])
        #expect(errorRows(recoveredSnap).isEmpty)
        #expect(recoveredSnap.error == nil)

        let mixedSnap = AgentStreamModel(probeSessionID: "transient-snapshot-mixed")
        defer { mixedSnap.detach() }
        try feed(mixedSnap, [
            "type": "panel_snapshot",
            "version": 1,
            "epoch": "e1",
            "sequence": 5,
            "events": [
                ["seq": 1, "type": "session_started", "agent": "antigravity"],
                ["seq": 2, "type": "turn_failed", "code": "network_error", "reason": "transient_error", "message": netMsg],
                ["seq": 3, "type": "turn_failed", "code": "provider_error", "message": "Agent execution terminated due to error."],
                ["seq": 4, "type": "assistant_message", "text": "恢复"],
            ],
            "state": [
                ["seq": 1, "type": "session_started", "agent": "antigravity"],
                ["seq": 5, "type": "turn_completed"],
            ],
        ])
        #expect(errorRows(mixedSnap).map(\.text) == ["Agent execution terminated due to error."])
        #expect(mixedSnap.error == "Agent execution terminated due to error.")
    }

    @Test func claudeLimitEchoShowsOnlyTheErrorAndPreservesHistory() throws {
        let model = AgentStreamModel(probeSessionID: "claude-limit", agentTool: "claude")
        defer { model.detach() }
        let text = "You've hit your 5-hour limit · resets 5:10pm (America/New_York)"
        try feed(model, ["seq": 1, "type": "session_started", "agent": "claude"])
        try feed(model, ["seq": 2, "type": "turn_started"])
        try feed(model, ["seq": 3, "type": "assistant_delta", "item": "terminal-limit", "text": text])
        try feed(model, ["seq": 4, "type": "assistant_message", "item": "terminal-limit",
                         "tmux_source": "transcript:limit", "text": text])
        #expect(model.rows.count == 1)
        try feed(model, ["seq": 5, "type": "turn_failed", "message": text])
        try feed(model, ["seq": 6, "type": "turn_completed"])
        #expect(model.rows.map(\.id) == [5])
        #expect(errorRows(model).map(\.text) == [text])
        #expect(model.messages.map(\.role) == [.assistant, .error])

        let restored = AgentStreamModel(probeSessionID: "claude-limit-restored", agentTool: "claude")
        defer { restored.detach() }
        try restored.restorePanelForProbe(model.cachedPanelForProbe())
        #expect(restored.rows.map(\.id) == [5])
        #expect(errorRows(restored).map(\.text) == [text])

        try feed(restored, ["seq": 7, "type": "user_message", "text": "继续"])
        #expect(errorRows(restored).map(\.id) == [5])
        try feed(restored, ["seq": 8, "type": "turn_started"])
        #expect(restored.rows.map(\.id) == [7])
        try feed(restored, ["seq": 9, "type": "assistant_message", "text": "下面是改前和改后的对照图。"])
        try feed(restored, ["seq": 10, "type": "turn_completed"])
        #expect(restored.rows.map(\.id) == [7, 9])
        #expect(restored.messages.filter { $0.text == text }.count == 2)
        #expect(restored.error == nil)

        let reopened = AgentStreamModel(probeSessionID: "claude-limit-reopened", agentTool: "claude")
        defer { reopened.detach() }
        try reopened.restorePanelForProbe(restored.cachedPanelForProbe())
        #expect(reopened.rows.map(\.id) == [7, 9])
    }

    @Test func claudeLimitSurvivesFailedStopAndLegacyCacheUntilNewActivity() throws {
        let text = "You've hit your 5-hour limit · resets 2:10am (America/New_York)"
        let model = AgentStreamModel(probeSessionID: "claude-stop", agentTool: "claude")
        defer { model.detach() }
        try feed(model, ["seq": 1, "type": "turn_failed", "message": text])
        try feed(model, ["seq": 2, "type": "turn_completed"])
        #expect(model.error == text)
        #expect(errorRows(model).map(\.id) == [1])

        var cache = try JSONSerialization.jsonObject(with: model.cachedPanelForProbe()) as! [String: Any]
        cache.removeValue(forKey: "turnStartSequence")
        let restored = AgentStreamModel(probeSessionID: "claude-old-cache", agentTool: "claude")
        defer { restored.detach() }
        try restored.restorePanelForProbe(try JSONSerialization.data(withJSONObject: cache))
        try feed(restored, ["seq": 3, "type": "user_message", "text": "继续"])
        #expect(errorRows(restored).map(\.id) == [1])
        try feed(restored, ["seq": 4, "type": "tool_requested", "call_id": "read", "name": "Read", "summary": "mock.html"])
        #expect(errorRows(restored).isEmpty)
        try feed(restored, ["seq": 5, "type": "turn_completed"])
        #expect(restored.error == nil)

        let again = "You've hit your 5-hour limit · resets 7:10am (America/New_York)"
        try feed(restored, ["seq": 6, "type": "turn_failed", "message": again])
        try feed(restored, ["seq": 7, "type": "turn_completed"])
        #expect(errorRows(restored).map(\.text) == [again])
        #expect(restored.error == again)
    }

    @Test func claudeLimitSnapshotKeepsUserAndRealRepliesOnly() throws {
        let text = "You've hit your 5-hour limit · resets 2:10am (America/New_York)"
        let model = AgentStreamModel(probeSessionID: "claude-snapshot", agentTool: "claude")
        defer { model.detach() }
        try feed(model, [
            "type": "panel_snapshot", "version": 1, "epoch": "e1", "sequence": 8,
            "events": [
                ["seq": 1, "type": "session_started", "agent": "claude"],
                ["seq": 2, "type": "assistant_message", "text": "准备对照图"],
                ["seq": 3, "type": "assistant_message", "text": text],
                ["seq": 4, "type": "turn_failed", "message": text],
                ["seq": 5, "type": "turn_completed"],
                ["seq": 6, "type": "user_message", "text": "继续"],
                ["seq": 7, "type": "assistant_message", "text": "下面是改前和改后的对照图。"],
            ],
            "state": [["seq": 8, "type": "turn_completed"]],
        ])
        #expect(model.rows.map(\.id) == [2, 6, 7])
        #expect(model.error == nil)
        #expect(model.messages.filter { $0.text == text }.count == 2)
    }

    @Test func recoveredLimitKeepsAnAttachmentWithTheSameCaption() {
        let text = "You've hit your 5-hour limit · resets 2:10am (America/New_York)"
        var reply = AgentStreamMessage(id: 1, role: .assistant, text: text)
        reply.files = [.init(id: "file", name: "details.txt", mime: "text/plain")]
        let error = AgentStreamMessage(id: 2, role: .error, text: text)
        let rows = AgentTranscriptModel.group([reply, error], turnRecoverySequence: 3, turnStartSequence: 3)
        #expect(rows == [.assistant(reply)])
    }

    @Test func errorOnlyReplacesAnAdjacentPlainTextEcho() {
        let error = AgentStreamMessage(id: 3, role: .error, text: "Request failed")
        let echo = AgentStreamMessage(id: 1, role: .assistant, text: error.text)
        let attachment = AgentStreamMessage.AttachmentRef(id: "file", name: "log.txt", mime: "text/plain")
        var withFile = echo
        withFile.files = [attachment]
        var withImage = echo
        withImage.images = [.init(id: "image", name: "error.png", mime: "image/png")]
        let partial = AgentStreamMessage(id: 1, role: .assistant, text: "Saved the log.\n\nRequest failed")
        for reply in [partial, withFile, withImage] {
            #expect(AgentTranscriptModel.group([reply, error]) == [.assistant(reply), .error(error)])
        }
        let user = AgentStreamMessage(id: 2, role: .user, text: error.text)
        #expect(AgentTranscriptModel.group([echo, user, error]) == [.assistant(echo), .user(user), .error(error)])
    }

    @Test func quotaExhaustedHidesAfterTheNextTurnStartsButAUserMessageAloneKeepsIt() throws {
        let quotaMsg = "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 51h6m40s."
        let model = AgentStreamModel(probeSessionID: "quota-recovery")
        defer { model.detach() }
        try feed(model, ["seq": 1, "type": "session_started", "agent": "antigravity"])
        try feed(model, ["seq": 2, "type": "user_message", "text": "预览打不开"])
        try feed(model, ["seq": 3, "type": "turn_failed", "code": "quota_exhausted", "message": quotaMsg])
        #expect(errorRows(model).map(\.text) == [quotaMsg])
        #expect(model.error == quotaMsg)

        try feed(model, ["seq": 4, "type": "user_message", "text": "继续"])
        #expect(errorRows(model).map(\.text) == [quotaMsg])

        try feed(model, ["seq": 5, "type": "turn_started"])
        #expect(errorRows(model).isEmpty)
        #expect(model.error == nil)
        #expect(model.messages.contains { $0.id == 3 && $0.role == .error })

        let again = "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 50h."
        try feed(model, ["seq": 6, "type": "turn_failed", "code": "quota_exhausted", "message": again])
        #expect(errorRows(model).map(\.id) == [6])
        #expect(model.error == again)

        let legacy = AgentStreamModel(probeSessionID: "quota-legacy-text")
        defer { legacy.detach() }
        try feed(legacy, ["seq": 1, "type": "user_message", "text": "继续"])
        try feed(legacy, ["seq": 2, "type": "turn_failed", "message": quotaMsg])
        #expect(errorRows(legacy).map(\.text) == [quotaMsg])
        try feed(legacy, ["seq": 3, "type": "turn_started"])
        #expect(errorRows(legacy).isEmpty)
    }
}
