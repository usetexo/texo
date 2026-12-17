import Foundation
import Testing
@testable import TexoCore

@Suite
struct QuotaModelTests {
    @Test
    func emptyClaudeEventRetainsOnlyFleetHistoryUntilUsageReturns() throws {
        var store = QuotaStoreState()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func send(_ seq: UInt64, _ rows: [[String: Any]], supported: Bool = true) {
            _ = store.ingestSessionEvent(
                sessionID: "s", machine: "local", agent: "claude",
                object: ["type": "rate_limit", "windows": rows, "replace": true, "supported": supported,
                         "checked_at": 1_799_999_990 + seq],
                seq: seq, isReplaying: false, now: now)
        }
        send(1, [["id": "five_hour", "utilization": 0.25, "resets_at": 1_800_010_000]])
        send(2, [])
        let history = try #require(store.fleetEntries.first)
        #expect(history.windows.first?.usedPercent == 25)
        #expect(history.checkedAt == now.addingTimeInterval(-9))
        #expect(!history.displayFresh(at: now))
        #expect(!history.routingFresh(at: now))
        #expect(store.agentUsage(machine: "local", agent: "claude", context: nil).windows.isEmpty)
        send(3, [["id": "five_hour", "utilization": 0.5, "resets_at": 1_800_010_000]])
        #expect(store.fleetEntries.first?.windows.first?.usedPercent == 50)
        #expect(store.fleetEntries.first?.displayFresh(at: now) == true)
        send(4, [], supported: false)
        #expect(store.fleetEntries.isEmpty)
    }

    @Test
    func claudeHistoryDoesNotFollowAccountChanges() {
        var store = QuotaStoreState()
        let first = FleetSnapshot.Observation(
            machine: "local", agent: "claude", account: "a",
            windows: [.init(id: "five_hour", remaining: 55, resets_at: 2000)],
            checked_at: 1000, source: "passive_stream")
        let second = FleetSnapshot.Observation(
            machine: "local", agent: "claude", account: "b", windows: [],
            checked_at: 1100, source: "passive_stream")
        store.ingestFleetSnapshot(.init(observations: [first]))
        store.ingestFleetSnapshot(.init(observations: [second]))
        #expect(store.fleetEntries.first?.windows.isEmpty == true)
    }

    @Test
    func sharedEntryAcrossSessionsPreservesIndependentContext() {
        var store = QuotaStoreState()
        let t = Date(timeIntervalSince1970: 1_800_000_000)

        let changed = store.ingestSessionEvent(
            sessionID: "session-a",
            machine: "local",
            agent: "codex",
            object: [
                "type": "rate_limit",
                "plan": "pro",
                "checked_at": t.timeIntervalSince1970,
                "windows": [
                    ["id": "codex/primary", "label": "5 小时", "utilization": 0.35, "resets_at": t.timeIntervalSince1970 + 3600]
                ]
            ],
            seq: 1,
            isReplaying: false,
            now: t
        )
        #expect(changed)

        let ctxA = AgentUsage.Context(used: 12_000, capacity: 200_000)
        let ctxB = AgentUsage.Context(used: 64_000, capacity: 200_000)

        let usageA = store.agentUsage(machine: "local", agent: "codex", context: ctxA)
        let usageB = store.agentUsage(machine: "local", agent: "codex", context: ctxB)

        #expect(usageA.windows.count == 1)
        #expect(usageA.windows[0].percent == "35%")
        #expect(usageA.plan == "pro")
        #expect(usageA.context?.used == 12_000)

        #expect(usageB.windows.count == 1)
        #expect(usageB.windows[0].percent == "35%")
        #expect(usageB.context?.used == 64_000)
    }

    @Test
    func replayAndSequenceGuardsPreventStaleOverwrite() {
        var store = QuotaStoreState()
        let liveTime = Date(timeIntervalSince1970: 1_800_001_000)

        let initial = store.ingestSessionEvent(
            sessionID: "s1",
            machine: "local",
            agent: "claude",
            object: [
                "type": "rate_limit",
                "checked_at": liveTime.timeIntervalSince1970,
                "windows": [["id": "five_hour", "utilization": 0.2, "resets_at": liveTime.timeIntervalSince1970 + 3600]]
            ],
            seq: 5,
            isReplaying: false,
            now: liveTime
        )
        #expect(initial)

        // Same session lower seq rejected.
        let lowerSeq = store.ingestSessionEvent(
            sessionID: "s1",
            machine: "local",
            agent: "claude",
            object: [
                "type": "rate_limit",
                "checked_at": liveTime.timeIntervalSince1970 + 10,
                "windows": [["id": "five_hour", "utilization": 0.9, "resets_at": liveTime.timeIntervalSince1970 + 3600]]
            ],
            seq: 4,
            isReplaying: false,
            now: liveTime
        )
        #expect(!lowerSeq)

        // Historical replay from another session with older/no timestamp must not overwrite live state.
        let staleReplay = store.ingestSessionEvent(
            sessionID: "s2",
            machine: "local",
            agent: "claude",
            object: [
                "type": "rate_limit",
                "windows": [["id": "five_hour", "utilization": 0.95, "resets_at": liveTime.timeIntervalSince1970 + 3600]]
            ],
            seq: 1,
            isReplaying: true,
            now: liveTime
        )
        #expect(!staleReplay)

        let usage = store.agentUsage(machine: "local", agent: "claude", context: nil)
        #expect(usage.windows.first?.percent == "20%")
    }

    @Test
    func passiveExhaustionUpdatesEntryAndMarksDisplayFresh() {
        var store = QuotaStoreState()
        let t = Date(timeIntervalSince1970: 1_800_000_000)

        let recorded = store.ingestSessionEvent(
            sessionID: "s1",
            machine: "local",
            agent: "antigravity",
            object: [
                "type": "turn_failed",
                "code": "quota_exhausted",
                "message": "quota limit reached",
                "retry_after_seconds": 600
            ],
            seq: 2,
            isReplaying: false,
            now: t
        )
        #expect(recorded)

        let entry = store.entries[QuotaKey(machine: "local", agent: "antigravity")]
        #expect(entry?.source == .passiveExhausted)
        #expect(entry?.displayFresh(at: t.addingTimeInterval(60)) == true)
        #expect(store.agentUsage(machine: "local", agent: "antigravity", context: nil).windows.first?.percent == "100%")
    }

    @Test
    func displayFreshVersusRoutingFreshRespectsIdleAndActivity() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var entry = QuotaEntry(
            key: QuotaKey(machine: "local", agent: "codex"),
            windows: [QuotaWindow(id: "codex/primary", label: "5h", remainingPercent: 80, resetsAt: t0.addingTimeInterval(8 * 3600))],
            checkedAt: t0,
            source: .activeProbe
        )

        #expect(entry.routingFresh(at: t0.addingTimeInterval(30)))
        #expect(!entry.routingFresh(at: t0.addingTimeInterval(61)))

        // Without activity: display remains fresh up to 6 hours before reset.
        #expect(entry.displayFresh(at: t0.addingTimeInterval(20 * 60)))
        #expect(entry.displayFresh(at: t0.addingTimeInterval(3 * 3600)))
        #expect(!entry.displayFresh(at: t0.addingTimeInterval(7 * 3600)))

        // With activity after checkedAt: capped at 30 minutes.
        entry.ledger = QuotaLedgerSummary(windowStartedAt: t0, turns: 1, tokens: 100, lastActivityAt: t0.addingTimeInterval(60))
        #expect(entry.displayFresh(at: t0.addingTimeInterval(25 * 60)))
        #expect(!entry.displayFresh(at: t0.addingTimeInterval(35 * 60)))
    }

    @Test
    func wakeupAndSmartProbePolicyEnforceIdleCircuitBreakerAndClaudeCooldown() {
        var store = QuotaStoreState()
        let t0: UInt64 = 1_800_000_000
        let now = Date(timeIntervalSince1970: Double(t0))

        let snapshot = FleetSnapshot(
            observations: [
                FleetSnapshot.Observation(
                    machine: "local",
                    agent: "codex",
                    model: nil,
                    account: String(repeating: "a", count: 64),
                    plan: "pro",
                    windows: [FleetSnapshot.Window(id: "codex/primary", remaining: 75, resets_at: t0 + 1800, duration_minutes: 300)],
                    checked_at: t0,
                    source: "active_probe",
                    exhausted_until: nil,
                    message: nil
                ),
                FleetSnapshot.Observation(
                    machine: "local",
                    agent: "claude",
                    model: nil,
                    account: String(repeating: "b", count: 64),
                    plan: "max",
                    windows: [FleetSnapshot.Window(id: "five_hour", remaining: 90, resets_at: t0 + 7200, duration_minutes: 300)],
                    checked_at: t0,
                    source: "active_probe",
                    exhausted_until: nil,
                    message: nil
                ),
                FleetSnapshot.Observation(
                    machine: "local",
                    agent: "grok",
                    model: nil,
                    account: String(repeating: "c", count: 64),
                    plan: nil,
                    windows: [FleetSnapshot.Window(id: "grok/weekly", remaining: 50, resets_at: t0 + 300, duration_minutes: 10080)],
                    checked_at: t0,
                    source: "active_probe",
                    exhausted_until: nil,
                    message: "403 Forbidden"
                )
            ],
            probeStates: [
                FleetSnapshot.ProbeState(
                    machine: "local",
                    agent: "grok",
                    last_attempt_at: t0,
                    last_success_at: 0,
                    consecutive_failures: 1,
                    backoff_until: 0,
                    circuit_open_reason: "403 Forbidden"
                )
            ]
        )

        store.ingestFleetSnapshot(snapshot, now: now)

        // Circuit-open grok must be skipped by wakeup and smart probe.
        #expect(!store.shouldAutoProbe(machine: "local", agent: "grok", at: now.addingTimeInterval(600)))
        let wakeup = store.nextResetWakeup(after: now)
        #expect(wakeup == Date(timeIntervalSince1970: Double(t0 + 1890)))

        // Idle codex is skipped within 6h unless activity occurs or window resets.
        #expect(!store.shouldAutoProbe(machine: "local", agent: "codex", at: now.addingTimeInterval(1200)))
        store.noteLocalActivity(machine: "local", agent: "codex", tokens: 500, now: now.addingTimeInterval(1200))
        #expect(store.shouldAutoProbe(machine: "local", agent: "codex", at: now.addingTimeInterval(1205)))

        // Claude enforces 15m cooldown even after activity.
        store.noteLocalActivity(machine: "local", agent: "claude", tokens: 300, now: now.addingTimeInterval(60))
        #expect(!store.shouldAutoProbe(machine: "local", agent: "claude", at: now.addingTimeInterval(300)))
        #expect(store.shouldAutoProbe(machine: "local", agent: "claude", at: now.addingTimeInterval(1000)))
    }

    @Test
    func passiveExhaustionTargetsMatchingModelWindowWithoutClobberingOtherModels() {
        var store = QuotaStoreState()
        let t = Date(timeIntervalSince1970: 1_800_000_000)

        let rate = store.ingestSessionEvent(
            sessionID: "s-agy",
            machine: "local",
            agent: "antigravity",
            object: [
                "type": "rate_limit",
                "replace": true,
                "supported": true,
                "checked_at": t.timeIntervalSince1970,
                "windows": [
                    ["id": "antigravity/gemini-5h", "label": "Gemini · 5-Hour", "utilization": 0.22, "resets_at": t.timeIntervalSince1970 + 1800],
                    ["id": "antigravity/gemini-weekly", "label": "Gemini · Weekly", "utilization": 0.37, "resets_at": t.timeIntervalSince1970 + 86400],
                    ["id": "antigravity/3p-weekly", "label": "Claude/GPT · Weekly", "utilization": 0.60, "resets_at": t.timeIntervalSince1970 + 172800],
                ]
            ],
            seq: 1,
            isReplaying: false,
            now: t
        )
        #expect(rate)

        let exhausted = store.ingestSessionEvent(
            sessionID: "s-agy",
            machine: "local",
            agent: "antigravity",
            model: "claude-opus-5-5",
            object: [
                "type": "turn_failed",
                "code": "quota_exhausted",
                "message": "Opus quota limit reached",
                "retry_after_seconds": 600
            ],
            seq: 2,
            isReplaying: false,
            now: t.addingTimeInterval(10)
        )
        #expect(exhausted)

        let usage = store.agentUsage(machine: "local", agent: "antigravity", context: nil)
        #expect(usage.windows.first { $0.id == "antigravity/gemini-5h" }?.percent == "22%")
        #expect(usage.windows.first { $0.id == "antigravity/gemini-weekly" }?.percent == "37%")
        #expect(usage.windows.first { $0.id == "antigravity/3p-weekly" }?.percent == "100%")
        #expect(abs((usage.ringFraction(forModel: "gemini-pro-orchestrator-neon") ?? 0) - 0.37) < 1e-6)
        #expect(abs((usage.ringFraction(forModel: "claude-opus-5-5") ?? 0) - 1.0) < 1e-6)
    }
}
