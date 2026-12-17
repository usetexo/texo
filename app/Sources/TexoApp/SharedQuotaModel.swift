import AppKit
import Combine
import Foundation
import TexoCore

private final class PowerObserverTokens: @unchecked Sendable {
    private var tokens: [NSObjectProtocol] = []

    func store(_ tokens: [NSObjectProtocol]) {
        self.tokens = tokens
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        for token in tokens {
            center.removeObserver(token)
        }
    }
}

@MainActor
final class SharedQuotaModel {
    struct Node: Identifiable, Equatable {
        let id: String
        let online: Bool
    }

    enum Change: Equatable {
        case all
        case entry(QuotaKey)
    }

    private static let manualCooldownSeconds: TimeInterval = 60
    private static let nativeProbeAgents = ["codex", "claude", "antigravity", "grok"]

    private(set) var state = QuotaStoreState()
    private(set) var nodes: [Node] = []
    private(set) var error: String?
    private(set) var refreshing = false
    let changes = PassthroughSubject<Change, Never>()

    private weak var workspace: WorkspaceModel?
    private let service: any QuotaRefreshing
    private let now: () -> Date
    private var labels: [String: String] = [:]
    private var labelWatch: AnyCancellable?
    private var inFlight: [String: Task<Void, Never>] = [:]
    private var lastManualProbeAt: [String: Date] = [:]
    private var wakeupTimer: Timer?
    private var fleetObserverCount = 0
    private var sleeping = false
    private let powerTokens = PowerObserverTokens()

    init(
        workspace: WorkspaceModel,
        service: any QuotaRefreshing = LiveQuotaRefreshService(),
        now: @escaping () -> Date = { Date() }
    ) {
        self.workspace = workspace
        self.service = service
        self.now = now
        self.labels = workspace.remoteLabels
        self.labelWatch = workspace.$remoteLabels.sink { [weak self] next in
            self?.labels = next
            self?.changes.send(.all)
        }
        updateNodes()
        installPowerObservers()
        if ProcessInfo.processInfo.environment["TEXO_PROBE"] == nil {
            Task { [weak self] in
                await self?.loadFromDisk()
            }
        }
    }

    init(
        service: any QuotaRefreshing,
        now: @escaping () -> Date = { Date() }
    ) {
        self.workspace = nil
        self.service = service
        self.now = now
        self.nodes = [Node(id: "local", online: true)]
        installPowerObservers()
    }

    func machineLabel(_ id: String) -> String {
        id == "local" ? "This Mac" : labels[id.lowercased()] ?? id
    }

    func sessionCount(on id: String) -> Int {
        guard let workspace else { return 0 }
        return workspace.sessions.reduce(0) { total, session in
            total + ((session.origin?.name ?? "local") == id && !session.archived ? 1 : 0)
        }
    }

    func updateNodes() {
        guard let workspace else {
            nodes = [Node(id: "local", online: true)]
            return
        }
        let remoteNodes = workspace.remotes.filter { !$0.isSelf }.map { Node(id: $0.name, online: $0.state.isUp) }
        nodes = [Node(id: "local", online: workspace.fleetLocalOnline())] + remoteNodes
    }

    func loadFromDisk() async {
        do {
            let next = try await service.readSnapshot()
            guard !Task.isCancelled else { return }
            state.ingestFleetSnapshot(next, now: now())
            error = nil
            rescheduleResetWakeup()
            changes.send(.all)
        } catch {
            guard !Task.isCancelled else { return }
            let detail = (error as? FleetSnapshot.Failure)?.errorDescription ?? error.localizedDescription
            self.error = L10n.tr("Resource records unavailable. Showing the last result. %@", detail)
            changes.send(.all)
        }
    }

    func beginObservingFleet() {
        fleetObserverCount += 1
        guard fleetObserverCount == 1 else { return }
        Task { [weak self] in
            guard let self else { return }
            self.updateNodes()
            await self.loadFromDisk()
            if let workspace = self.workspace {
                _ = await workspace.refreshRemotes()
                guard !Task.isCancelled else { return }
                self.updateNodes()
            }
            if self.anyLocalProbeDue(at: self.now()) {
                await self.refreshAll(force: false)
            } else {
                self.changes.send(.all)
            }
        }
    }

    func endObservingFleet() {
        fleetObserverCount = max(0, fleetObserverCount - 1)
    }

    @discardableResult
    func ingestSessionEvent(
        sessionID: String,
        machine: String,
        agent: String,
        model: String? = nil,
        object: [String: Any],
        seq: UInt64,
        isReplaying: Bool
    ) -> Bool {
        let changed = state.ingestSessionEvent(
            sessionID: sessionID,
            machine: machine,
            agent: agent,
            model: model,
            object: object,
            seq: seq,
            isReplaying: isReplaying,
            now: now()
        )
        guard changed else { return false }
        let key = QuotaKey(machine: machine, agent: agent)
        rescheduleResetWakeup()
        changes.send(.entry(key))
        return true
    }

    func noteTurnCompleted(machine: String, agent: String, tokens: UInt64 = 0) {
        let current = now()
        state.noteLocalActivity(machine: machine, agent: agent, tokens: tokens, now: current)
        guard !sleeping, machine == "local" else { return }
        let normalizedAgent = agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard state.shouldAutoProbe(machine: machine, agent: normalizedAgent, at: current, force: false) else { return }
        Task { [weak self] in
            await self?.refresh(machine: machine, agent: normalizedAgent, force: false)
        }
    }

    func setLoading(machine: String, agent: String, loading: Bool) {
        let key = QuotaKey(machine: machine, agent: agent)
        state.setLoading(machine: key.machine, agent: key.agent, loading: loading)
        changes.send(.entry(key))
    }

    func refresh(machine: String = "local", agent: String, force: Bool = false) async {
        let key = QuotaKey(machine: machine, agent: agent)
        guard !key.agent.isEmpty else { return }
        let flightKey = "\(key.machine):\(key.agent)"
        if let existing = inFlight[flightKey] {
            await existing.value
            return
        }
        if let allTask = inFlight["all"] {
            await allTask.value
            if !force { return }
        }

        let current = now()
        if force {
            let emptyWindows = state.entries[key]?.windows.isEmpty ?? true
            if let previous = lastManualProbeAt[flightKey],
               current.timeIntervalSince(previous) < Self.manualCooldownSeconds,
               !emptyWindows {
                return
            }
            lastManualProbeAt[flightKey] = current
        } else if key.machine == "local",
                  !state.shouldAutoProbe(machine: key.machine, agent: key.agent, at: current, force: false) {
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.inFlight[flightKey] = nil
                self.state.setLoading(machine: key.machine, agent: key.agent, loading: false)
                self.rescheduleResetWakeup()
                self.changes.send(.entry(key))
            }
            self.state.setLoading(machine: key.machine, agent: key.agent, loading: true)
            self.changes.send(.entry(key))

            var probeError: String?
            if key.machine == "local", QuotaStoreState.supportsNativeProbe(key.agent) {
                probeError = await self.service.triggerProbe(agent: key.agent, smart: !force)
            } else if let workspace = self.workspace {
                _ = await workspace.refreshRemotes()
                self.updateNodes()
            }
            await self.loadFromDisk()
            if let probeError {
                self.error = probeError
            }
        }
        inFlight[flightKey] = task
        await task.value
    }

    func refreshAll(force: Bool = false) async {
        if let existing = inFlight["all"] {
            await existing.value
            return
        }

        let current = now()
        let shouldProbe: Bool
        if force {
            let anyEmpty = Self.nativeProbeAgents.contains {
                state.entries[QuotaKey(machine: "local", agent: $0)]?.windows.isEmpty ?? true
            }
            if let previous = lastManualProbeAt["all"],
               current.timeIntervalSince(previous) < Self.manualCooldownSeconds,
               !anyEmpty {
                shouldProbe = false
            } else {
                lastManualProbeAt["all"] = current
                shouldProbe = true
            }
        } else {
            shouldProbe = anyLocalProbeDue(at: current)
        }

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.inFlight["all"] = nil
                self.refreshing = false
                self.rescheduleResetWakeup()
                self.changes.send(.all)
            }
            self.refreshing = true
            self.updateNodes()
            self.changes.send(.all)

            var probeError: String?
            if shouldProbe {
                probeError = await self.service.triggerProbe(agent: "all", smart: !force)
            }
            await self.loadFromDisk()
            if let workspace = self.workspace {
                _ = await workspace.refreshRemotes()
                self.updateNodes()
            }
            if let probeError {
                self.error = probeError
            }
        }
        inFlight["all"] = task
        await task.value
    }

    func agentUsage(
        machine: String,
        agent: String,
        context: AgentUsage.Context?,
        runtimeSupportsRefresh: Bool = false
    ) -> AgentUsage {
        state.agentUsage(
            machine: machine,
            agent: agent,
            context: context,
            runtimeSupportsRefresh: runtimeSupportsRefresh
        )
    }

    func fleetPresentation(at time: UInt64) -> FleetPresentation {
        let checkDate = Date(timeIntervalSince1970: Double(time))
        var machines = nodes.map { node -> FleetPresentation.Machine in
            let latest = state.snapshot.resources
                .filter { $0.machine == node.id }
                .max { $0.checked_at < $1.checked_at }
            let load = latest.map {
                L10n.tr("CPU load per core: %@ · Available memory: %@", $0.load_per_cpu.map { String(format: "%.2f", $0) } ?? L10n.tr("Unknown"), $0.memory_available_percent.map { String(format: "%.0f%%", $0) } ?? L10n.tr("Unknown"))
            }
            return .init(
                id: node.id,
                name: machineLabel(node.id),
                online: node.online,
                sessions: sessionCount(on: node.id),
                load: load
            )
        }

        let visibleEntries = state.fleetEntries
            .sorted { lhs, rhs in
                let lm = lhs.key.machine == "local" ? "" : lhs.key.machine
                let rm = rhs.key.machine == "local" ? "" : rhs.key.machine
                if lm != rm { return lm < rm }
                return lhs.key.agent < rhs.key.agent
            }
        for machine in Set(visibleEntries.map(\.key.machine)).sorted() where !machines.contains(where: { $0.id == machine }) {
            machines.append(.init(id: machine, name: machineLabel(machine), online: false,
                                  sessions: sessionCount(on: machine), load: nil))
        }

        let quotas = visibleEntries.flatMap { entry -> [FleetPresentation.Quota] in
            let online = nodes.first { $0.id == entry.key.machine }?.online ?? (entry.key.machine == "local")
            let fresh = entry.displayFresh(at: checkDate) && online
            let agentName = Self.agentDisplayLabel(entry.key.agent)
            if entry.windows.isEmpty {
                return [.init(id: "\(entry.key.machine)\u{0}\(entry.key.agent)", title: "", used: nil,
                              level: .stale, help: "", machine: entry.key.machine, agent: agentName,
                              agentNote: online ? L10n.tr("Quota unknown") : L10n.tr("Machine offline"))]
            }
            var staleNote: [String] = []
            if !fresh {
                if !online {
                    staleNote.append(L10n.tr("Machine offline"))
                } else if let reason = entry.reason {
                    staleNote.append(FleetDisplayLabels.reason(reason))
                } else {
                    staleNote.append(L10n.tr("Stale snapshot"))
                }
                if entry.checkedAt != .distantPast {
                    let checked = UInt64(max(0, entry.checkedAt.timeIntervalSince1970))
                    staleNote.append(Self.updatedAgo(time > checked ? time - checked : 0))
                }
            }
            return entry.windows.map { window in
                let period = Self.periodLabel(window)
                let reset: String? = window.resetsAt.map { resetsAt in
                    let resetSeconds = UInt64(max(0, resetsAt.timeIntervalSince1970))
                    return resetSeconds > time ? Self.resetsIn(resetSeconds - time) : L10n.tr("Window expired")
                }
                let help: [String] = [
                    entry.plan,
                    entry.model,
                    entry.activeSessions > 0 ? L10n.tr("Active: %lld", entry.activeSessions) : nil,
                    entry.probeHealth?.circuitOpenReason.map { L10n.tr("Checks paused: %@", $0) },
                ].compactMap { $0 }.filter { !$0.isEmpty }

                return .init(
                    id: "\(entry.key.machine)\u{0}\(entry.key.agent)-\(window.id)",
                    title: period,
                    used: window.usedPercent,
                    level: FleetQuotaLevel.of(remaining: window.remainingPercent, fresh: fresh),
                    help: help.joined(separator: " · "),
                    machine: entry.key.machine,
                    agent: agentName,
                    agentNote: staleNote.isEmpty ? nil : staleNote.joined(separator: " · "),
                    detail: reset
                )
            }
        }

        let routes = state.snapshot.routes.map { route in
            FleetPresentation.Route(
                id: route.request_id,
                title: "\(machineLabel(route.machine)) · \(route.model ?? AgentTool(parsing: route.agent ?? "codex").label)",
                status: route.statusLabel,
                failed: route.status == "failed",
                time: Date(timeIntervalSince1970: Double(route.selected_at)),
                help: L10n.tr("Request %@", route.request_id)
            )
        }

        return FleetPresentation(
            machines: machines,
            quotas: quotas,
            routes: routes,
            error: error,
            refreshing: refreshing
        )
    }

    private func anyLocalProbeDue(at time: Date) -> Bool {
        Self.nativeProbeAgents.contains {
            state.shouldAutoProbe(machine: "local", agent: $0, at: time, force: false)
        }
    }

    private func rescheduleResetWakeup() {
        wakeupTimer?.invalidate()
        wakeupTimer = nil
        guard !sleeping, ProcessInfo.processInfo.environment["TEXO_PROBE"] == nil else { return }
        guard let fireAt = state.nextResetWakeup(after: now()) else { return }
        let timer = Timer(fire: fireAt, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshAll(force: false)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        wakeupTimer = timer
    }

    private func installPowerObservers() {
        guard ProcessInfo.processInfo.environment["TEXO_PROBE"] == nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        let willSleep = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleWillSleep()
            }
        }
        let didWake = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleDidWake()
            }
        }
        powerTokens.store([willSleep, didWake])
    }

    private func handleWillSleep() {
        sleeping = true
        wakeupTimer?.invalidate()
        wakeupTimer = nil
    }

    private func handleDidWake() async {
        sleeping = false
        await loadFromDisk()
        if anyLocalProbeDue(at: now()) {
            await refreshAll(force: false)
        }
    }

    static func periodLabel(_ window: QuotaWindow) -> String {
        let id = window.id.lowercased()
        let leaf = id.split(separator: "/").last.map(String.init) ?? ""
        let raw = window.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let pooled = id.hasPrefix("antigravity/") || id.hasPrefix("agy/")
        let duration = pooled ? nil : window.durationMinutes
        if ["5h", "five_hour"].contains(leaf) || raw == "5h" || duration == 300 { return L10n.tr("5 hours") }
        if ["seven_day", "weekly", "week"].contains(leaf) || ["Week", "Weekly", "周", "本周额度"].contains(raw)
            || duration == 10_080 {
            return L10n.tr("This week")
        }
        return AgentUsage.Window(id: window.id, label: window.label, utilization: window.usedFraction,
                                 resetsAt: window.resetsAt).localizedLabel
    }

    static func resetsIn(_ seconds: UInt64) -> String {
        let days = seconds / 86_400, hours = (seconds % 86_400) / 3600, minutes = (seconds % 3600) / 60
        if days > 0 { return L10n.tr("Resets in %lld d %lld hr", days, hours) }
        if hours > 0 { return L10n.tr("Resets in %lld hr %lld min", hours, minutes) }
        return L10n.tr("Resets in %lld min", max(1, minutes))
    }

    static func updatedAgo(_ seconds: UInt64) -> String {
        if seconds < 60 { return L10n.tr("Updated just now") }
        if seconds < 3600 { return L10n.tr("Updated %lld min ago", seconds / 60) }
        if seconds < 86_400 { return L10n.tr("Updated %lld hr ago", seconds / 3600) }
        return L10n.tr("Updated %lld d ago", seconds / 86_400)
    }

    private static func agentDisplayLabel(_ agent: String) -> String {
        switch agent.lowercased() {
        case "grok": "Grok"
        case "kimi": "Kimi"
        default: AgentTool(parsing: agent).label
        }
    }
}
