import TexoCore
import Testing

@Suite("Agent recoverable disconnect and interruption errors")
struct AgentRecoverableErrorTests {
    @Test func classifiesStructuredReasonsAndIgnoresUnknownReasons() {
        #expect(AgentRecoverableError.classify(reason: "runtime_exited", message: "any text") == .runtimeExited)
        #expect(AgentRecoverableError.classify(reason: "turn_interrupted", message: "any text") == .turnInterrupted)
        #expect(AgentRecoverableError.classify(reason: "quota_exhausted", message: "Claude Code 已退出。") == .quotaExhausted)
        #expect(AgentRecoverableError.classify(reason: "model_capacity", message: "Selected model is at capacity.") == nil)
    }

    @Test func classifiesExactLegacyBridgeMessagesWithoutGuessingModelErrors() {
        #expect(AgentRecoverableError.classify(reason: nil, message: "Claude Code 已退出。") == .runtimeExited)
        #expect(AgentRecoverableError.classify(reason: nil, message: "Claude Code 已退出。exit 137") == .runtimeExited)
        #expect(AgentRecoverableError.classify(reason: nil, message: "claude 退出了") == .runtimeExited)
        #expect(AgentRecoverableError.classify(reason: nil, message: "codex app-server 退出了") == .runtimeExited)
        #expect(AgentRecoverableError.classify(reason: nil, message: "OpenCode ACP 已退出") == .runtimeExited)
        #expect(AgentRecoverableError.classify(reason: nil, message: "Kimi ACP 已退出") == .runtimeExited)
        #expect(AgentRecoverableError.classify(reason: nil, message: AgentRecoverableError.legacyRecoveredTurnFailure) == .turnInterrupted)

        #expect(AgentRecoverableError.classify(reason: nil, message: "Selected model is at capacity. Please try a different model.") == nil)
        #expect(AgentRecoverableError.classify(reason: nil, message: "模型选择未生效") == nil)
        #expect(AgentRecoverableError.classify(reason: nil, message: "尚未确认 Claude 收到消息；原请求状态仍未知，没有重复粘贴。") == nil)
        #expect(AgentRecoverableError.classify(reason: nil, message: "Claude 的提交 hook 失败，消息未进入模型。请修复 hook 后再继续。") == nil)
        #expect(AgentRecoverableError.classify(reason: nil, message: "multi-line\nOpenCode ACP 已退出") == nil)
    }

    @Test func runtimeExitedStaysVisibleUntilRecoveryAndClearsAfterward() {
        let kind = AgentRecoverableError.runtimeExited
        #expect(!kind.isSuperseded(errorSequence: 102, sessionRecoverySequence: 100, turnRecoverySequence: 101, latestActivitySequence: 100))
        #expect(!kind.isSuperseded(errorSequence: 102, sessionRecoverySequence: 102, turnRecoverySequence: 102, latestActivitySequence: 102))

        // Auto-recovery starts a new runtime session.
        #expect(kind.isSuperseded(errorSequence: 102, sessionRecoverySequence: 103, turnRecoverySequence: 101, latestActivitySequence: 100))
        // In-place restart starts or completes a new turn.
        #expect(kind.isSuperseded(errorSequence: 102, sessionRecoverySequence: 100, turnRecoverySequence: 103, latestActivitySequence: 100))
        // Legacy cache restore with later conversation activity.
        #expect(kind.isSuperseded(errorSequence: 102, sessionRecoverySequence: 0, turnRecoverySequence: 0, latestActivitySequence: 104))
    }

    @Test func turnInterruptedSurvivesImmediateStartupSessionStartedAndClearsOnNewTurn() {
        let kind = AgentRecoverableError.turnInterrupted
        // texo-agent emits turn_failed(turn_interrupted) at seq N, then session_started at seq N+1.
        #expect(!kind.isSuperseded(errorSequence: 50, sessionRecoverySequence: 51, turnRecoverySequence: 40, latestActivitySequence: 49))
        // A later turn or user/assistant message clears the warning.
        #expect(kind.isSuperseded(errorSequence: 50, sessionRecoverySequence: 51, turnRecoverySequence: 52, latestActivitySequence: 49))
        #expect(kind.isSuperseded(errorSequence: 50, sessionRecoverySequence: 51, turnRecoverySequence: 40, latestActivitySequence: 52))
    }

    @Test func classifiesAuthRequiredReasonsAndExactLegacyStringsWithoutGuessing() {
        #expect(AgentRecoverableError.classify(reason: "auth_required", message: "custom text") == .authRequired)
        for msg in [
            "Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session.",
            "Antigravity：Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session.",
            "Antigravity 尚未登录；请在执行机器运行 `agy acp --login`，完成后重新连接此会话。",
            "Grok Build is not signed in; run `grok login` on the execution machine or configure XAI_API_KEY, then reconnect.",
            "MiniMax Code authentication required; run `mcode login` on the execution machine, then reconnect this session.",
            "Kimi Code is not signed in; run `kimi login` in a terminal on the execution machine, then reconnect this session.",
            "Please sign in first (run `claude auth login` in a terminal, then reopen this session)",
        ] {
            #expect(AgentRecoverableError.classify(reason: nil, message: msg) == .authRequired)
        }
        #expect(AgentRecoverableError.classify(reason: nil, message: "Selected model is not configured.") == nil)
        #expect(AgentRecoverableError.classify(reason: nil, message: "line1\n (run `claude auth login` in a terminal, then reopen this session)") == nil)
    }

    @Test func authRequiredIgnoresSessionStartAndUserMessageUntilConfirmedConfigOrAgentActivity() {
        let kind = AgentRecoverableError.authRequired
        // session_started and user messages alone do NOT hide authRequired.
        #expect(!kind.isSuperseded(
            errorSequence: 10,
            sessionRecoverySequence: 20,
            turnRecoverySequence: 5,
            latestActivitySequence: 25,
            configurationRecoverySequence: 8,
            latestAgentActivitySequence: 9
        ))
        // Confirmed configuration_applied hides authRequired.
        #expect(kind.isSuperseded(
            errorSequence: 10,
            sessionRecoverySequence: 10,
            turnRecoverySequence: 5,
            latestActivitySequence: 25,
            configurationRecoverySequence: 11,
            latestAgentActivitySequence: 9
        ))
        // Newer turn or agent activity hides authRequired.
        #expect(kind.isSuperseded(
            errorSequence: 10,
            sessionRecoverySequence: 10,
            turnRecoverySequence: 12,
            latestActivitySequence: 25,
            configurationRecoverySequence: 8,
            latestAgentActivitySequence: 9
        ))
        #expect(kind.isSuperseded(
            errorSequence: 10,
            sessionRecoverySequence: 10,
            turnRecoverySequence: 5,
            latestActivitySequence: 25,
            configurationRecoverySequence: 8,
            latestAgentActivitySequence: 13
        ))
    }

    @Test func classifiesTransientProviderErrorsAndRequiresNewTurnOrAgentActivityToHide() {
        #expect(AgentRecoverableError.classify(reason: "transient_error", message: "custom text") == .transientError)
        #expect(AgentRecoverableError.classify(
            reason: nil,
            message: "There was a network issue connecting to the server, please try again."
        ) == .transientError)
        #expect(AgentRecoverableError.classify(
            reason: nil,
            message: "Our servers are experiencing high traffic right now, please try again in a minute."
        ) == .transientError)
        #expect(AgentRecoverableError.classify(
            reason: nil,
            message: "Authentication expired. Please log back in."
        ) == .authRequired)
        for nonTransient in [
            "Agent execution terminated due to error.",
            "Verification Required",
        ] {
            #expect(AgentRecoverableError.classify(reason: nil, message: nonTransient) == nil)
        }

        let kind = AgentRecoverableError.transientError
        // Reconnect session_started, configuration_applied, and unanswered user_message do NOT hide transientError.
        #expect(!kind.isSuperseded(
            errorSequence: 10,
            sessionRecoverySequence: 20,
            turnRecoverySequence: 5,
            latestActivitySequence: 25,
            configurationRecoverySequence: 30,
            latestAgentActivitySequence: 9
        ))
        // A newer turn or subsequent agent activity hides transientError.
        #expect(kind.isSuperseded(
            errorSequence: 10,
            sessionRecoverySequence: 10,
            turnRecoverySequence: 11,
            latestActivitySequence: 25,
            configurationRecoverySequence: 8,
            latestAgentActivitySequence: 9
        ))
        #expect(kind.isSuperseded(
            errorSequence: 10,
            sessionRecoverySequence: 10,
            turnRecoverySequence: 5,
            latestActivitySequence: 25,
            configurationRecoverySequence: 8,
            latestAgentActivitySequence: 12
        ))
    }

    @Test func classifiesLegacyQuotaNoticesWithoutGuessingOtherProviderErrors() {
        for message in [
            "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 51h6m40s.",
            "Third-party quota reached. Please switch to Gemini models or upgrade your subscription to increase your limits. Resets in 3h21m19s.",
            "Individual quota reached. Please upgrade your subscription to increase your limits.",
            "You have exhausted your quota on this model.",
            "You've hit your 5-hour limit · resets 2:10am (America/New_York)",
            "\n⚠ You've hit your weekly limit · resets Dec 17 at 9am (Asia/Shanghai)\n",
            "\n⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 2h.\n",
        ] {
            #expect(AgentRecoverableError.classify(reason: nil, message: message) == .quotaExhausted)
        }
        #expect(AgentRecoverableError.classify(reason: nil, message: "Your AI credits balance is too low to continue.") == nil)
        #expect(AgentRecoverableError.classify(reason: nil, message: "额度还有 20%，可以继续。") == nil)
        let limit = "You've hit your 5-hour limit · resets 2:10am (America/New_York)"
        #expect(AgentRecoverableError.classify(reason: "model_capacity", message: limit) == nil)
        #expect(AgentRecoverableError.classify(reason: nil, message: limit + "\nUnrelated failure") == nil)
        #expect(AgentRecoverableError.classify(reason: nil, message: "Example: " + limit) == nil)
    }

    @Test func quotaExhaustedNeedsANewerTurnOrAgentActivityButNotAUserMessage() {
        let kind = AgentRecoverableError.quotaExhausted
        #expect(!kind.isSuperseded(
            errorSequence: 20,
            sessionRecoverySequence: 25,
            turnRecoverySequence: 19,
            latestActivitySequence: 5,
            configurationRecoverySequence: 30,
            latestAgentActivitySequence: 19
        ))
        #expect(kind.isSuperseded(
            errorSequence: 20,
            sessionRecoverySequence: 20,
            turnRecoverySequence: 21,
            latestActivitySequence: 5,
            latestAgentActivitySequence: 19
        ))
        #expect(kind.isSuperseded(
            errorSequence: 20,
            sessionRecoverySequence: 20,
            turnRecoverySequence: 19,
            latestActivitySequence: 5,
            latestAgentActivitySequence: 21
        ))
    }

    @Test func resolveReasonPrefersLifecycleReasonAndOnlyBridgesKnownCodes() {
        #expect(AgentRecoverableError.resolveReason(code: "quota_exhausted", reason: nil) == "quota_exhausted")
        #expect(AgentRecoverableError.resolveReason(code: "quota_exhausted", reason: "transient_error") == "transient_error")
        #expect(AgentRecoverableError.resolveReason(code: "provider_error", reason: nil) == nil)
        #expect(AgentRecoverableError.resolveReason(code: "", reason: nil) == nil)
        #expect(AgentRecoverableError.resolveReason(code: nil, reason: nil) == nil)
    }
}
