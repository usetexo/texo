import Foundation

public enum QuotaSource: String, Codable, Sendable, Equatable {
    case activeProbe = "active_probe"
    case passiveStream = "passive_stream"
    case passiveExhausted = "passive_exhausted"
    case manualReport = "manual_report"
    case routerResource = "router_resource"
}

public struct QuotaWindow: Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let remainingPercent: Double
    public let resetsAt: Date?
    public let durationMinutes: UInt64?

    public init(
        id: String,
        label: String,
        remainingPercent: Double,
        resetsAt: Date?,
        durationMinutes: UInt64? = nil
    ) {
        self.id = id
        self.label = label
        self.remainingPercent = remainingPercent
        self.resetsAt = resetsAt
        self.durationMinutes = durationMinutes
    }

    public var usedPercent: Double {
        guard remainingPercent.isFinite else { return 0 }
        return min(100, max(0, 100 - remainingPercent))
    }

    public var usedFraction: Double {
        usedPercent / 100
    }

    public var utilization: Double {
        usedFraction
    }
}

public struct QuotaLedgerSummary: Sendable, Equatable {
    public var windowStartedAt: Date
    public var turns: UInt64
    public var tokens: UInt64
    public var lastActivityAt: Date

    public init(windowStartedAt: Date, turns: UInt64, tokens: UInt64, lastActivityAt: Date) {
        self.windowStartedAt = windowStartedAt
        self.turns = turns
        self.tokens = tokens
        self.lastActivityAt = lastActivityAt
    }
}

public struct QuotaProbeHealth: Sendable, Equatable {
    public var lastAttemptAt: Date?
    public var lastSuccessAt: Date?
    public var consecutiveFailures: UInt32
    public var backoffUntil: Date?
    public var circuitOpenReason: String?

    public init(
        lastAttemptAt: Date? = nil,
        lastSuccessAt: Date? = nil,
        consecutiveFailures: UInt32 = 0,
        backoffUntil: Date? = nil,
        circuitOpenReason: String? = nil
    ) {
        self.lastAttemptAt = lastAttemptAt
        self.lastSuccessAt = lastSuccessAt
        self.consecutiveFailures = consecutiveFailures
        self.backoffUntil = backoffUntil
        self.circuitOpenReason = circuitOpenReason
    }
}

public struct QuotaKey: Hashable, Sendable {
    public let machine: String
    public let agent: String

    public init(machine: String, agent: String) {
        let normalizedMachine = machine.trimmingCharacters(in: .whitespacesAndNewlines)
        self.machine = normalizedMachine.isEmpty ? "local" : normalizedMachine
        self.agent = agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

public struct QuotaEntry: Sendable, Equatable {
    public static let routingMaxAgeSeconds: TimeInterval = 60
    public static let displayMaxAgeSeconds: TimeInterval = 30 * 60
    public static let idleRetentionSeconds: TimeInterval = 6 * 3600

    public var key: QuotaKey
    public var account: String?
    public var plan: String?
    public var model: String?
    public var windows: [QuotaWindow]
    public var checkedAt: Date
    public var source: QuotaSource
    public var exhaustedUntil: Date?
    public var message: String?
    public var loading: Bool
    public var supported: Bool?
    public var installed: Bool
    public var activeSessions: Int
    public var reason: String?
    public var ledger: QuotaLedgerSummary?
    public var probeHealth: QuotaProbeHealth?

    public init(
        key: QuotaKey,
        account: String? = nil,
        plan: String? = nil,
        model: String? = nil,
        windows: [QuotaWindow] = [],
        checkedAt: Date,
        source: QuotaSource,
        exhaustedUntil: Date? = nil,
        message: String? = nil,
        loading: Bool = false,
        supported: Bool? = nil,
        installed: Bool = true,
        activeSessions: Int = 0,
        reason: String? = nil,
        ledger: QuotaLedgerSummary? = nil,
        probeHealth: QuotaProbeHealth? = nil
    ) {
        self.key = key
        self.account = account
        self.plan = plan
        self.model = model
        self.windows = windows
        self.checkedAt = checkedAt
        self.source = source
        self.exhaustedUntil = exhaustedUntil
        self.message = message
        self.loading = loading
        self.supported = supported
        self.installed = installed
        self.activeSessions = activeSessions
        self.reason = reason
        self.ledger = ledger
        self.probeHealth = probeHealth
    }

    /// Strict 60s freshness contract used by agent routing decisions.
    public func routingFresh(at now: Date) -> Bool {
        let age = now.timeIntervalSince(checkedAt)
        guard age >= -5, age <= Self.routingMaxAgeSeconds else { return false }
        guard installed, reason == nil, !windows.isEmpty else { return false }
        return windows.allSatisfy { window in
            guard let resetsAt = window.resetsAt, resetsAt > now else { return false }
            return window.remainingPercent.isFinite && (0...100).contains(window.remainingPercent)
        }
    }

    /// UI display freshness: 30m active, up to 6h when idle before reset, or immediately fresh when actively exhausted.
    public func displayFresh(at now: Date) -> Bool {
        if let exhaustedUntil, exhaustedUntil > now {
            return true
        }
        guard installed, reason == nil, !windows.isEmpty else { return false }
        if windows.contains(where: { window in
            guard let resetsAt = window.resetsAt else { return false }
            return resetsAt <= now
        }) {
            return false
        }
        let age = now.timeIntervalSince(checkedAt)
        guard age >= -5 else { return false }
        if age <= Self.displayMaxAgeSeconds { return true }
        let lastActivity = ledger?.lastActivityAt ?? .distantPast
        if lastActivity <= checkedAt && age <= Self.idleRetentionSeconds {
            return true
        }
        return false
    }
}

public struct QuotaStoreState: Sendable, Equatable {
    public static let claudeActivityCooldownSeconds: TimeInterval = 15 * 60
    private static let ledgerWindowSeconds: TimeInterval = 5 * 3600

    public private(set) var entries: [QuotaKey: QuotaEntry] = [:]
    public private(set) var snapshot = FleetSnapshot()
    // Only populated while the live Claude entry has no windows. Never used
    // for session usage, routing, refresh timing or reset scheduling.
    private var claudeFleetHistory: [QuotaKey: QuotaEntry] = [:]
    private var sessionSequences: [String: [String: UInt64]] = [:]

    public init() {}

    public static func supportsNativeProbe(_ agent: String) -> Bool {
        switch agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "codex", "claude", "antigravity", "grok":
            true
        default:
            false
        }
    }

    public mutating func ingestFleetSnapshot(_ snapshot: FleetSnapshot, now: Date = Date()) {
        self.snapshot = snapshot

        var ledgerByKey: [QuotaKey: QuotaLedgerSummary] = [:]
        for row in snapshot.ledgers {
            let key = QuotaKey(machine: row.machine, agent: row.agent)
            guard !key.agent.isEmpty else { continue }
            let next = QuotaLedgerSummary(
                windowStartedAt: Date(timeIntervalSince1970: Double(row.window_started_at)),
                turns: row.turns,
                tokens: row.tokens,
                lastActivityAt: Date(timeIntervalSince1970: Double(row.last_activity_at))
            )
            if let existing = ledgerByKey[key], existing.lastActivityAt > next.lastActivityAt {
                continue
            }
            ledgerByKey[key] = next
        }

        var healthByKey: [QuotaKey: QuotaProbeHealth] = [:]
        for row in snapshot.probeStates {
            let key = QuotaKey(machine: row.machine, agent: row.agent)
            guard !key.agent.isEmpty else { continue }
            healthByKey[key] = QuotaProbeHealth(
                lastAttemptAt: row.last_attempt_at > 0 ? Date(timeIntervalSince1970: Double(row.last_attempt_at)) : nil,
                lastSuccessAt: row.last_success_at > 0 ? Date(timeIntervalSince1970: Double(row.last_success_at)) : nil,
                consecutiveFailures: row.consecutive_failures,
                backoffUntil: row.backoff_until > 0 ? Date(timeIntervalSince1970: Double(row.backoff_until)) : nil,
                circuitOpenReason: row.circuit_open_reason
            )
        }

        var activeCounts: [QuotaKey: Int] = [:]
        var resourceByKey: [QuotaKey: FleetSnapshot.Resource] = [:]
        for resource in snapshot.resources {
            let key = QuotaKey(machine: resource.machine, agent: resource.agent)
            guard !key.agent.isEmpty else { continue }
            activeCounts[key] = max(activeCounts[key] ?? 0, resource.active)
            if let current = resourceByKey[key] {
                let currentHasWindows = current.quota?.windows.isEmpty == false
                let nextHasWindows = resource.quota?.windows.isEmpty == false
                if resource.checked_at > current.checked_at
                    || (resource.checked_at == current.checked_at && nextHasWindows && !currentHasWindows) {
                    resourceByKey[key] = resource
                }
            } else {
                resourceByKey[key] = resource
            }
        }

        var observationByKey: [QuotaKey: FleetSnapshot.Observation] = [:]
        for obs in snapshot.observations {
            let key = QuotaKey(machine: obs.machine, agent: obs.agent)
            guard !key.agent.isEmpty else { continue }
            if let current = observationByKey[key] {
                if obs.checked_at > current.checked_at
                    || (obs.checked_at == current.checked_at && !obs.windows.isEmpty && current.windows.isEmpty) {
                    observationByKey[key] = obs
                }
            } else {
                observationByKey[key] = obs
            }
        }

        let snapshotKeys = Set(observationByKey.keys)
            .union(resourceByKey.keys)
            .union(ledgerByKey.keys)
            .union(healthByKey.keys)

        for key in snapshotKeys {
            let previous = entries[key]
            let obs = observationByKey[key]
            let resource = resourceByKey[key]
            let active = activeCounts[key] ?? resource?.active ?? entries[key]?.activeSessions ?? 0
            let mergedLedger = mergeLedger(entries[key]?.ledger, ledgerByKey[key])
            let health = healthByKey[key] ?? entries[key]?.probeHealth

            var candidate: QuotaEntry?
            if let obs, resource == nil || obs.checked_at >= (resource?.checked_at ?? 0) {
                candidate = QuotaEntry(
                    key: key,
                    account: obs.account,
                    plan: obs.plan,
                    model: obs.model ?? resource?.model,
                    windows: obs.windows.map(Self.quotaWindow(from:)).sorted {
                        AgentUsage.order($0.id) < AgentUsage.order($1.id)
                    },
                    checkedAt: Date(timeIntervalSince1970: Double(obs.checked_at)),
                    source: QuotaSource(rawValue: obs.source) ?? .activeProbe,
                    exhaustedUntil: obs.exhausted_until.flatMap { $0 > 0 ? Date(timeIntervalSince1970: Double($0)) : nil },
                    message: obs.message ?? resource?.reason.map(FleetDisplayLabels.reason),
                    loading: entries[key]?.loading ?? false,
                    supported: Self.supportsNativeProbe(key.agent) ? true : entries[key]?.supported,
                    installed: resource?.installed ?? true,
                    activeSessions: active,
                    reason: resource?.reason,
                    ledger: mergedLedger,
                    probeHealth: health
                )
            } else if let resource {
                candidate = QuotaEntry(
                    key: key,
                    account: entries[key]?.account,
                    plan: entries[key]?.plan,
                    model: resource.model,
                    windows: (resource.quota?.windows ?? []).map(Self.quotaWindow(from:)).sorted {
                        AgentUsage.order($0.id) < AgentUsage.order($1.id)
                    },
                    checkedAt: Date(timeIntervalSince1970: Double(resource.checked_at)),
                    source: .routerResource,
                    exhaustedUntil: entries[key]?.exhaustedUntil,
                    message: resource.reason.map(FleetDisplayLabels.reason),
                    loading: entries[key]?.loading ?? false,
                    supported: Self.supportsNativeProbe(key.agent) ? true : entries[key]?.supported,
                    installed: resource.installed,
                    activeSessions: active,
                    reason: resource.reason,
                    ledger: mergedLedger,
                    probeHealth: health
                )
            }

            if var existing = previous {
                if let candidate {
                    if existing.checkedAt > candidate.checkedAt && !existing.windows.isEmpty {
                        // Preserve fresher live stream state while updating host metadata.
                        existing.installed = candidate.installed
                        existing.activeSessions = active
                        existing.ledger = mergedLedger
                        existing.probeHealth = health
                        if existing.account == nil { existing.account = candidate.account }
                        if existing.plan == nil { existing.plan = candidate.plan }
                        if existing.model == nil { existing.model = candidate.model }
                        entries[key] = existing
                    } else if candidate.windows.isEmpty && !existing.windows.isEmpty && candidate.source == .routerResource && candidate.reason != nil {
                        // Keep known windows on transient router failures; surface reason/health cleanly.
                        existing.reason = candidate.reason
                        existing.installed = candidate.installed
                        existing.activeSessions = active
                        existing.ledger = mergedLedger
                        existing.probeHealth = health
                        if let msg = candidate.message, !msg.isEmpty { existing.message = msg }
                        entries[key] = existing
                    } else {
                        var updated = candidate
                        if updated.loading && (!updated.windows.isEmpty || updated.reason != nil) {
                            updated.loading = false
                        }
                        entries[key] = updated
                    }
                } else {
                    existing.activeSessions = active
                    existing.ledger = mergedLedger
                    existing.probeHealth = health
                    entries[key] = existing
                }
            } else if let candidate {
                entries[key] = candidate
            } else if health != nil || mergedLedger != nil {
                entries[key] = QuotaEntry(
                    key: key,
                    windows: [],
                    checkedAt: now,
                    source: .activeProbe,
                    loading: false,
                    supported: Self.supportsNativeProbe(key.agent) ? true : nil,
                    installed: true,
                    activeSessions: active,
                    reason: health?.circuitOpenReason,
                    ledger: mergedLedger,
                    probeHealth: health
                )
            }
            updateClaudeHistory(for: key, previous: previous, observation: obs)
        }
    }

    @discardableResult
    public mutating func ingestSessionEvent(
        sessionID: String,
        machine: String,
        agent: String,
        model: String? = nil,
        object: [String: Any],
        seq: UInt64,
        isReplaying: Bool,
        now: Date = Date()
    ) -> Bool {
        guard let type = object["type"] as? String else { return false }
        let key = QuotaKey(machine: machine, agent: agent)
        guard !key.agent.isEmpty else { return false }

        switch type {
        case "rate_limit":
            guard claimSequence(sessionID: sessionID, kind: "rate_limit", seq: seq) else { return false }
            return applyRateLimitEvent(key: key, object: object, isReplaying: isReplaying, now: now)
        case "turn_failed", "protocol_error":
            guard (object["code"] as? String) == "quota_exhausted"
                || (object["reason"] as? String) == "quota_exhausted" else { return false }
            guard claimSequence(sessionID: sessionID, kind: "quota_exhausted", seq: seq) else { return false }
            if isReplaying, entries[key] != nil { return false }
            return applyExhaustedEvent(key: key, object: object, model: model, now: now)
        default:
            return false
        }
    }

    public mutating func noteLocalActivity(machine: String, agent: String, tokens: UInt64 = 0, now: Date = Date()) {
        let key = QuotaKey(machine: machine, agent: agent)
        guard !key.agent.isEmpty else { return }
        var entry = entries[key] ?? QuotaEntry(
            key: key,
            windows: [],
            checkedAt: .distantPast,
            source: .passiveStream,
            supported: Self.supportsNativeProbe(key.agent) ? true : nil
        )
        if var ledger = entry.ledger, now.timeIntervalSince(ledger.windowStartedAt) < Self.ledgerWindowSeconds {
            ledger.turns &+= 1
            ledger.tokens &+= tokens
            ledger.lastActivityAt = max(ledger.lastActivityAt, now)
            entry.ledger = ledger
        } else {
            entry.ledger = QuotaLedgerSummary(windowStartedAt: now, turns: 1, tokens: tokens, lastActivityAt: now)
        }
        entries[key] = entry
    }

    public mutating func setLoading(machine: String, agent: String, loading: Bool) {
        let key = QuotaKey(machine: machine, agent: agent)
        guard !key.agent.isEmpty else { return }
        var entry = entries[key] ?? QuotaEntry(
            key: key,
            windows: [],
            checkedAt: .distantPast,
            source: .activeProbe,
            loading: loading,
            supported: Self.supportsNativeProbe(key.agent) ? true : nil
        )
        entry.loading = loading
        entries[key] = entry
    }

    /// On cold start a failed check can be newer than the persisted reading.
    /// During a session an empty replacement can also arrive before disk reload.
    private mutating func updateClaudeHistory(
        for key: QuotaKey, previous: QuotaEntry?, observation: FleetSnapshot.Observation? = nil
    ) {
        guard key.agent == "claude" else { return }
        guard let live = entries[key], live.installed, live.supported != false, live.windows.isEmpty else {
            claudeFleetHistory[key] = nil
            return
        }
        var last = claudeFleetHistory[key]
        if let previous, !previous.windows.isEmpty {
            last = previous
        }
        if let account = live.account, account != last?.account {
            last = nil
        }
        if let observation, !observation.windows.isEmpty,
           live.account == nil || live.account == observation.account {
            let checked = Date(timeIntervalSince1970: Double(observation.checked_at))
            if checked > (last?.checkedAt ?? .distantPast) {
                last = QuotaEntry(
                    key: key, account: observation.account, plan: observation.plan, model: observation.model,
                    windows: observation.windows.map(Self.quotaWindow(from:)).sorted {
                        AgentUsage.order($0.id) < AgentUsage.order($1.id)
                    },
                    checkedAt: checked, source: QuotaSource(rawValue: observation.source) ?? .activeProbe)
            }
        }
        last?.exhaustedUntil = nil
        last?.reason = "quota_stale"
        claudeFleetHistory[key] = last
    }

    public var fleetEntries: [QuotaEntry] {
        entries.values.compactMap { entry in
            if !entry.windows.isEmpty { return entry }
            guard entry.key.agent == "claude", entry.installed, entry.supported != false else { return nil }
            return claudeFleetHistory[entry.key] ?? entry
        }
    }

    public func agentUsage(
        machine: String,
        agent: String,
        context: AgentUsage.Context?,
        runtimeSupportsRefresh: Bool = false
    ) -> AgentUsage {
        let key = QuotaKey(machine: machine, agent: agent)
        let entry = entries[key]
        let windows = (entry?.windows ?? []).map { window in
            AgentUsage.Window(
                id: window.id,
                label: window.label,
                utilization: window.usedFraction,
                resetsAt: window.resetsAt
            )
        }
        let supported = entry?.supported ?? (runtimeSupportsRefresh || Self.supportsNativeProbe(key.agent) ? true : nil)
        let checkedAt = entry.flatMap { $0.checkedAt == .distantPast ? nil : $0.checkedAt }
        return AgentUsage(
            windows: windows,
            plan: entry?.plan,
            context: context,
            supported: supported,
            loading: entry?.loading,
            message: entry?.message,
            checkedAt: checkedAt
        )
    }

    public func nextResetWakeup(after now: Date, bufferSeconds: TimeInterval = 90) -> Date? {
        var candidates: [Date] = []
        for entry in entries.values {
            guard entry.key.machine == "local", Self.supportsNativeProbe(entry.key.agent) else { continue }
            guard entry.probeHealth?.circuitOpenReason == nil else { continue }
            let resets = entry.windows.compactMap(\.resetsAt) + (entry.exhaustedUntil.map { [$0] } ?? [])
            for reset in resets {
                let fireAt = reset.addingTimeInterval(bufferSeconds)
                if fireAt > now {
                    candidates.append(max(now.addingTimeInterval(5), fireAt))
                }
            }
        }
        return candidates.min()
    }

    public func shouldAutoProbe(machine: String, agent: String, at now: Date, force: Bool = false) -> Bool {
        let key = QuotaKey(machine: machine, agent: agent)
        guard Self.supportsNativeProbe(key.agent) else { return false }
        if force { return true }
        guard let entry = entries[key] else { return true }
        if entry.probeHealth?.circuitOpenReason != nil { return false }
        if let backoffUntil = entry.probeHealth?.backoffUntil, backoffUntil > now { return false }
        if entry.windows.isEmpty { return true }
        if entry.windows.contains(where: { ($0.resetsAt ?? .distantFuture) <= now }) {
            return true
        }
        let hadActivity = (entry.ledger?.lastActivityAt ?? .distantPast) > entry.checkedAt
        if !hadActivity {
            let age = now.timeIntervalSince(entry.checkedAt)
            let exhaustionActive = entry.exhaustedUntil.map { $0 > now } ?? true
            if age <= QuotaEntry.idleRetentionSeconds && exhaustionActive {
                return false
            }
            return true
        }
        if key.agent == "claude" && now.timeIntervalSince(entry.checkedAt) < Self.claudeActivityCooldownSeconds {
            return false
        }
        return true
    }

    private mutating func claimSequence(sessionID: String, kind: String, seq: UInt64) -> Bool {
        guard seq > 0 else { return true }
        let previous = sessionSequences[sessionID]?[kind] ?? 0
        guard seq > previous else { return false }
        sessionSequences[sessionID, default: [:]][kind] = seq
        return true
    }

    private mutating func applyRateLimitEvent(
        key: QuotaKey,
        object: [String: Any],
        isReplaying: Bool,
        now: Date
    ) -> Bool {
        let existing = entries[key]
        let explicitCheckedAt = AgentUsage.number(object["checked_at"]).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
        let incomingCheckedAt = explicitCheckedAt ?? now

        if let existing {
            if isReplaying && (!existing.windows.isEmpty || existing.exhaustedUntil != nil) {
                guard let explicitCheckedAt, explicitCheckedAt > existing.checkedAt else { return false }
            }
            if !isReplaying, let explicitCheckedAt, explicitCheckedAt < existing.checkedAt {
                return false
            }
        }

        let replace = (object["replace"] as? Bool) == true
        let incomingSupported = object["supported"] as? Bool
        let incomingLoading = object["loading"] as? Bool
        let incomingMessage = object["message"] as? String
        let rawPlan = (object["plan"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        var rows = object["windows"] as? [[String: Any]] ?? []
        if object["windows"] == nil {
            for (id, label) in [("five_hour", "5-Hour Limit"), ("seven_day", "Weekly · All Models")] {
                if var w = object[id] as? [String: Any] {
                    w["id"] = id
                    w["label"] = label
                    rows.append(w)
                }
            }
        }

        var parsedWindows: [QuotaWindow] = []
        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty,
                  let value = AgentUsage.number(row["utilization"]), value >= 0 else { continue }
            let clamped = min(1, max(0, value))
            let remaining = (1 - clamped) * 100
            let previous = existing?.windows.first { $0.id == id }
            let reset = AgentUsage.resetDate(row["resets_at"]) ?? previous?.resetsAt
            let duration = AgentUsage.number(row["duration_minutes"]).flatMap { $0 > 0 ? UInt64($0) : nil } ?? previous?.durationMinutes
            let label = (row["label"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? previous?.label
                ?? AgentUsage.fallbackLabel(id)
            parsedWindows.append(QuotaWindow(
                id: id,
                label: label,
                remainingPercent: remaining,
                resetsAt: reset,
                durationMinutes: duration
            ))
        }

        var nextWindows: [QuotaWindow]
        if replace {
            if incomingSupported == false {
                nextWindows = []
            } else if parsedWindows.isEmpty, let existing, !existing.windows.isEmpty,
                      incomingLoading == true || (incomingMessage == nil && existing.source == .activeProbe) {
                nextWindows = existing.windows
            } else {
                nextWindows = parsedWindows
            }
        } else {
            nextWindows = existing?.windows ?? []
            for window in parsedWindows {
                if let index = nextWindows.firstIndex(where: { $0.id == window.id }) {
                    nextWindows[index] = window
                } else {
                    nextWindows.append(window)
                }
            }
        }
        nextWindows.sort { AgentUsage.order($0.id) < AgentUsage.order($1.id) }

        let exhaustedUntil: Date?
        if !nextWindows.isEmpty && nextWindows.allSatisfy({ $0.remainingPercent > 0 }) {
            exhaustedUntil = nil
        } else {
            let maxReset = nextWindows
                .filter { $0.remainingPercent <= 0 }
                .compactMap(\.resetsAt)
                .filter { $0 > now }
                .max()
            exhaustedUntil = maxReset ?? existing?.exhaustedUntil.flatMap { $0 > now ? $0 : nil }
        }

        let effectiveCheckedAt: Date
        if parsedWindows.isEmpty, let existing, existing.checkedAt != .distantPast,
           incomingLoading == true && !nextWindows.isEmpty {
            effectiveCheckedAt = existing.checkedAt
        } else {
            effectiveCheckedAt = incomingCheckedAt
        }

        let resolvedPlan = replace
            ? (rawPlan ?? (parsedWindows.isEmpty && existing != nil && !nextWindows.isEmpty ? existing?.plan : nil))
            : (rawPlan ?? existing?.plan)
        let resolvedSupported = incomingSupported ?? existing?.supported ?? (Self.supportsNativeProbe(key.agent) ? true : nil)
        let resolvedLoading = incomingLoading ?? (parsedWindows.isEmpty ? (existing?.loading ?? false) : false)
        let resolvedMessage = replace ? incomingMessage : (incomingMessage ?? existing?.message)

        var next = existing ?? QuotaEntry(
            key: key,
            checkedAt: effectiveCheckedAt,
            source: .passiveStream
        )
        next.windows = nextWindows
        next.plan = resolvedPlan
        next.checkedAt = effectiveCheckedAt
        next.source = parsedWindows.isEmpty ? next.source : .passiveStream
        next.exhaustedUntil = exhaustedUntil
        next.message = resolvedMessage
        next.loading = resolvedLoading
        next.supported = resolvedSupported
        next.installed = true
        next.reason = nil
        entries[key] = next
        updateClaudeHistory(for: key, previous: existing)
        return true
    }

    private mutating func applyExhaustedEvent(
        key: QuotaKey,
        object: [String: Any],
        model: String? = nil,
        now: Date
    ) -> Bool {
        var next = entries[key] ?? QuotaEntry(
            key: key,
            checkedAt: now,
            source: .passiveExhausted,
            supported: Self.supportsNativeProbe(key.agent) ? true : nil
        )
        let rawMessage = (object["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let retryAfter = AgentUsage.number(object["retry_after_seconds"]).flatMap { $0 > 0 ? $0 : nil }
        let reset = AgentUsage.resetDate(object["resets_at"]) ?? retryAfter.map { now.addingTimeInterval($0) }
        if next.windows.isEmpty {
            next.windows = [QuotaWindow(
                id: "\(key.agent)/exhausted",
                label: "额度已耗尽",
                remainingPercent: 0,
                resetsAt: reset
            )]
        } else {
            let matchingIndices = next.windows.indices.filter {
                AgentUsage.windowApplies(id: next.windows[$0].id, label: next.windows[$0].label, toModel: model)
            }
            let targetIndex = matchingIndices.first { next.windows[$0].remainingPercent <= 0 }
                ?? matchingIndices.first
                ?? 0
            let current = next.windows[targetIndex]
            next.windows[targetIndex] = QuotaWindow(
                id: current.id,
                label: current.label,
                remainingPercent: 0,
                resetsAt: reset ?? current.resetsAt,
                durationMinutes: current.durationMinutes
            )
        }
        next.checkedAt = now
        next.source = .passiveExhausted
        next.exhaustedUntil = reset ?? now.addingTimeInterval(300)
        next.message = rawMessage ?? next.message ?? "配额已用尽"
        next.loading = false
        next.installed = true
        next.reason = nil
        entries[key] = next
        return true
    }

    private func mergeLedger(_ lhs: QuotaLedgerSummary?, _ rhs: QuotaLedgerSummary?) -> QuotaLedgerSummary? {
        switch (lhs, rhs) {
        case (nil, nil): nil
        case (let l?, nil): l
        case (nil, let r?): r
        case (let l?, let r?):
            l.lastActivityAt > r.lastActivityAt ? l : r
        }
    }

    private static func quotaWindow(from w: FleetSnapshot.Window) -> QuotaWindow {
        QuotaWindow(
            id: w.id,
            label: w.label,
            remainingPercent: w.remaining,
            resetsAt: w.resets_at > 0 ? Date(timeIntervalSince1970: Double(w.resets_at)) : nil,
            durationMinutes: w.duration_minutes
        )
    }
}
