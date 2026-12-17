import Foundation

/// Structured lifecycle classification for transient disconnect / runtime-exit /
/// interrupted-turn error rows in an agent transcript.
///
/// The canonical `.error` message stays in the underlying transcript array for
/// replay, caching, and historical subtask settlement (`aborted(_:)`), while the
/// presentation projection hides it once a newer recovery boundary proves the
/// runtime or conversation has resumed.
public enum AgentRecoverableError: String, Codable, Equatable, Sendable {
    /// The underlying runtime process exited or disconnected.
    /// Superseded by a newer `session_started`, `turn_started`, `turn_completed`,
    /// or subsequent conversation activity (`user`, `assistant`, `tool`, `reasoning`).
    case runtimeExited = "runtime_exited"
    /// A previous turn was interrupted and reported at startup before the user continued.
    /// NOT superseded by startup's own `session_started` immediately after it;
    /// superseded once a newer turn (`turn_started` / `turn_completed`) or
    /// subsequent conversation activity occurs after it.
    case turnInterrupted = "turn_interrupted"
    /// An agent adapter failed authentication / sign-in before or during session setup.
    /// NOT superseded by `session_started`, provisional `configuration_applied`, or
    /// user messages sent while still signed out; superseded once confirmed
    /// `configuration_applied`, a newer turn, or subsequent agent activity occurs after it.
    case authRequired = "auth_required"
    /// A transient provider/network error (e.g. temporary network disconnect or high server traffic).
    /// NOT superseded by reconnect `session_started`, `configuration_applied`, or an unanswered
    /// `user_message`; superseded once a newer turn (`turn_started` / `turn_completed` /
    /// `background_started`) or subsequent agent activity (`assistant`, `tool`, `reasoning`) occurs.
    case transientError = "transient_error"
    /// The provider refused the turn because the plan's quota or credit balance is exhausted.
    /// NOT superseded by reconnect `session_started`, `configuration_applied`, or an unanswered
    /// `user_message`; superseded once a newer turn starts/completes or the agent produces
    /// activity again, which proves the account or the newly chosen model can run. A later
    /// failure appends its own fresh banner instead of resurrecting this one.
    case quotaExhausted = "quota_exhausted"

    public static let legacyClaudeTmuxExitPrefix = "Claude Code 已退出。"
    public static let legacyClaudeExitMessage = "claude 退出了"
    public static let legacyCodexExitMessage = "codex app-server 退出了"
    public static let legacyAcpExitSuffix = " ACP 已退出"
    public static let legacyRecoveredTurnFailure =
        "Recovered an interrupted turn; unrecorded actions will not be replayed."
    public static let legacyClaudeLoginHintSuffix =
        " (run `claude auth login` in a terminal, then reopen this session)"

    public static let legacyAuthRequiredMessages: Set<String> = [
        "Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session.",
        "Antigravity：Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session.",
        "Antigravity 尚未登录；请在执行机器运行 `agy acp --login`，完成后重新连接此会话。",
        "Antigravity：Antigravity 尚未登录；请在执行机器运行 `agy acp --login`，完成后重新连接此会话。",
        "Grok Build is not signed in; run `grok login` on the execution machine or configure XAI_API_KEY, then reconnect.",
        "Grok Build：Grok Build is not signed in; run `grok login` on the execution machine or configure XAI_API_KEY, then reconnect.",
        "Grok Build 尚未登录；请在执行机器运行 `grok login`，或配置 XAI_API_KEY，然后重新连接。",
        "Grok Build：Grok Build 尚未登录；请在执行机器运行 `grok login`，或配置 XAI_API_KEY，然后重新连接。",
        "MiniMax Code authentication required; run `mcode login` on the execution machine, then reconnect this session.",
        "MiniMax Code：MiniMax Code authentication required; run `mcode login` on the execution machine, then reconnect this session.",
        "Kimi Code is not signed in; run `kimi login` in a terminal on the execution machine, then reconnect this session.",
        "Kimi Code：Kimi Code is not signed in; run `kimi login` in a terminal on the execution machine, then reconnect this session.",
        "Kimi Code 尚未登录；请在执行机器的终端运行 `kimi login`，完成后重新连接此会话。",
        "Kimi Code：Kimi Code 尚未登录；请在执行机器的终端运行 `kimi login`，完成后重新连接此会话。",
        "Authentication expired. Please log back in.",
    ]

    public static let legacyTransientErrorMessages: Set<String> = [
        "There was a network issue connecting to the server, please try again.",
        "Our servers are experiencing high traffic right now, please try again in a minute.",
    ]

    /// Provider quota notices that older runtimes stored as plain error text before the
    /// structured `code` reached the client. The reset suffix varies, so only the stable
    /// provider sentence is matched; this is a fixed legacy string, not a guess over
    /// arbitrary provider or model error text.
    public static let legacyQuotaMessagePrefixes: [String] = [
        "Individual quota reached.",
        "Third-party quota reached.",
    ]
    public static let legacyQuotaExhaustedMessage = "You have exhausted your quota on this model."

    /// Resolves either the structured `reason` emitted by newer runtimes or the
    /// exact hardcoded exit/interruption/auth strings emitted by older ctx bridges.
    /// Never guesses categories from arbitrary provider or model error text.
    public static func classify(reason: String?, message: String) -> Self? {
        if let reason, !reason.isEmpty {
            return Self(rawValue: reason)
        }
        if message.hasPrefix(legacyClaudeTmuxExitPrefix)
            || message == legacyClaudeExitMessage
            || message == legacyCodexExitMessage
            || isLegacyAcpExit(message) {
            return .runtimeExited
        }
        if message == legacyRecoveredTurnFailure {
            return .turnInterrupted
        }
        if legacyAuthRequiredMessages.contains(message) || isLegacyClaudeLoginHint(message) {
            return .authRequired
        }
        if legacyTransientErrorMessages.contains(message) {
            return .transientError
        }
        if isLegacyQuotaMessage(message) {
            return .quotaExhausted
        }
        return nil
    }

    /// Older runtimes reported quota exhaustion only as the provider notice body; some
    /// cached rows still carry the wire framing (`\n⚠ …\n`).
    private static func quotaNoticeBody(_ message: String) -> String {
        var text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("⚠ ") { text.removeFirst(2) }
        return text
    }

    private static func isLegacyQuotaMessage(_ message: String) -> Bool {
        let text = quotaNoticeBody(message)
        if text == legacyQuotaExhaustedMessage || matchesClaudeLimit(text) { return true }
        return legacyQuotaMessagePrefixes.contains { text.hasPrefix($0) }
    }

    /// Claude StopFailure sends plain text and then closes the *failed* turn.
    public static func isClaudeLimit(_ message: String) -> Bool {
        matchesClaudeLimit(quotaNoticeBody(message))
    }

    private static func matchesClaudeLimit(_ text: String) -> Bool {
        guard text.hasPrefix("You've hit your 5-hour limit · resets ")
            || text.hasPrefix("You've hit your weekly limit · resets ") else { return false }
        return !text.contains(where: \.isNewline)
    }

    /// Bridges runtimes that put the classification in the structured `code` instead of the
    /// lifecycle `reason`. Only values that already name a recovery class are accepted, so an
    /// arbitrary provider code is never guessed into a recovery state; a present `reason` wins.
    public static func resolveReason(code: String?, reason: String?) -> String? {
        if let reason, !reason.isEmpty { return reason }
        guard let code, Self(rawValue: code) != nil else { return nil }
        return code
    }

    private static func isLegacyAcpExit(_ message: String) -> Bool {
        guard message.hasSuffix(legacyAcpExitSuffix),
              message.count > legacyAcpExitSuffix.count,
              !message.contains("\n"), !message.contains("\r") else { return false }
        let label = message.dropLast(legacyAcpExitSuffix.count)
        return label.count <= 32 && !label.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func isLegacyClaudeLoginHint(_ message: String) -> Bool {
        guard message.hasSuffix(legacyClaudeLoginHintSuffix),
              message.count > legacyClaudeLoginHintSuffix.count,
              !message.contains("\n"), !message.contains("\r") else { return false }
        return !message.dropLast(legacyClaudeLoginHintSuffix.count).trimmingCharacters(in: .whitespaces).isEmpty
    }

    public func isSuperseded(
        errorSequence: UInt64,
        sessionRecoverySequence: UInt64,
        turnRecoverySequence: UInt64,
        latestActivitySequence: UInt64,
        configurationRecoverySequence: UInt64 = 0,
        latestAgentActivitySequence: UInt64 = 0
    ) -> Bool {
        let resumeSequence = max(turnRecoverySequence, latestActivitySequence)
        switch self {
        case .runtimeExited:
            return max(sessionRecoverySequence, resumeSequence) > errorSequence
        case .turnInterrupted:
            return resumeSequence > errorSequence
        case .authRequired:
            return max(configurationRecoverySequence, max(turnRecoverySequence, latestAgentActivitySequence)) > errorSequence
        case .transientError, .quotaExhausted:
            return max(turnRecoverySequence, latestAgentActivitySequence) > errorSequence
        }
    }
}
