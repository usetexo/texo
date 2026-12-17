import AppKit
import Foundation
import Testing
import TexoCore
@testable import TexoApp

@MainActor
struct SharedQuotaModelTests {
    private actor MockQuotaService: QuotaRefreshing {
        var snapshot = FleetSnapshot()
        var probeCalls: [(agent: String, smart: Bool)] = []
        var nextError: String?

        func setSnapshot(_ next: FleetSnapshot) {
            snapshot = next
        }

        func readSnapshot() async throws -> FleetSnapshot {
            snapshot
        }

        func triggerProbe(agent: String, smart: Bool) async -> String? {
            probeCalls.append((agent: agent, smart: smart))
            try? await Task.sleep(nanoseconds: 25_000_000)
            return nextError
        }

        func calls() -> [(agent: String, smart: Bool)] {
            probeCalls
        }
    }

    @Test
    func idleClaudeKeepsLastReadingAcrossColdStartWithoutAuthorizingRouting() async throws {
        let service = MockQuotaService()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let resource = try JSONDecoder().decode(FleetSnapshot.Resource.self, from: Data(
            #"{"machine":"local","cwd":"/tmp","agent":"claude","checked_at":1800000000,"installed":true,"active":0,"reason":"No current quota report matches this provider and model"}"#.utf8))
        let observed = FleetSnapshot.Observation(
            machine: "local", agent: "claude", account: "test",
            windows: [.init(id: "five_hour", remaining: 62, resets_at: 1_799_999_990),
                      .init(id: "seven_day", remaining: 80, resets_at: 1_800_040_000)],
            checked_at: 1_799_992_800, source: "passive_stream")
        await service.setSnapshot(.init(resources: [resource], observations: [observed]))
        let shared = SharedQuotaModel(service: service, now: { base })
        await shared.loadFromDisk()
        let rows = shared.fleetPresentation(at: 1_800_000_000).quotas
        #expect(rows.map(\.agent) == ["Claude", "Claude"])
        #expect(rows.map(\.used) == [38, 20])
        #expect(rows.allSatisfy { $0.level == .stale })
        #expect(rows.first?.agentNote?.contains(SharedQuotaModel.updatedAgo(7200)) == true)
        #expect(rows.first?.detail == L10n.tr("Window expired"))
        let key = QuotaKey(machine: "local", agent: "claude")
        #expect(shared.state.entries[key]?.routingFresh(at: base) == false)
        #expect(shared.state.shouldAutoProbe(machine: "local", agent: "claude", at: base))
    }

    @Test
    func idleClaudeShowsUnknownUntilARealZeroArrives() async throws {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let service = MockQuotaService()
        let shared = SharedQuotaModel(service: service, now: { base })
        let resource = try JSONDecoder().decode(FleetSnapshot.Resource.self, from: Data(
            #"{"machine":"local","cwd":"/tmp","agent":"claude","checked_at":1800000000,"installed":true,"active":0,"reason":"quota_unknown"}"#.utf8))
        let remote = FleetSnapshot.Observation(
            machine: "remote", agent: "claude", account: "other",
            windows: [.init(id: "five_hour", remaining: 1, resets_at: 1_800_010_000)],
            checked_at: 1_799_999_990, source: "passive_stream")
        await service.setSnapshot(.init(resources: [resource], observations: [remote]))
        await shared.loadFromDisk()
        let unknown = shared.fleetPresentation(at: 1_800_000_000).quotas.filter { $0.machine == "local" }
        #expect(unknown.count == 1)
        #expect(unknown.first?.agent == "Claude")
        #expect(unknown.first?.agentNote == L10n.tr("Quota unknown"))
        #expect(unknown.first?.used == nil)

        let fresh = FleetSnapshot.Observation(
            machine: "local", agent: "claude", account: "test",
            windows: [.init(id: "five_hour", remaining: 100, resets_at: 1_800_010_000)],
            checked_at: 1_800_000_001, source: "native_probe")
        await service.setSnapshot(.init(observations: [fresh]))
        await shared.refreshAll(force: true)
        let refreshed = shared.fleetPresentation(at: 1_800_000_001).quotas.filter { $0.machine == "local" }
        #expect(refreshed.count == 1)
        #expect(refreshed.first?.used == 0)
        #expect(refreshed.first?.level == .normal)
        #expect(refreshed.first?.agentNote == nil)
    }

    @Test
    func sharedQuotaSynchronizesSessionsAndFleetPresentationWhileKeepingLocalContext() async {
        let service = MockQuotaService()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let shared = SharedQuotaModel(service: service, now: { base })

        let sessionA = AgentStreamModel(probeSessionID: "sess-a", agentTool: "codex", quotaModel: shared)
        let sessionB = AgentStreamModel(probeSessionID: "sess-b", agentTool: "codex", quotaModel: shared)
        defer {
            sessionA.detach()
            sessionB.detach()
        }

        let reset = base.timeIntervalSince1970 + 7200
        sessionA.ingestForProbe(
            #"{"type":"rate_limit","seq":1,"plan":"pro","checked_at":\#(base.timeIntervalSince1970),"windows":[{"id":"codex/primary","label":"5 小时额度","utilization":0.42,"resets_at":\#(reset)}]}"#
        )
        sessionA.ingestForProbe(#"{"type":"context_usage","seq":2,"used_tokens":15000,"context_window":200000}"#)
        sessionB.ingestForProbe(#"{"type":"context_usage","seq":1,"used_tokens":88000,"context_window":200000}"#)

        #expect(sessionA.usage.windows.first?.percent == "42%")
        #expect(sessionB.usage.windows.first?.percent == "42%")
        #expect(sessionA.usage.context?.used == 15_000)
        #expect(sessionB.usage.context?.used == 88_000)

        let presentation = shared.fleetPresentation(at: UInt64(base.timeIntervalSince1970))
        #expect(presentation.quotas.count == 1)
        #expect(presentation.quotas[0].used?.rounded() == 42)
        #expect(presentation.quotas[0].level == .near || presentation.quotas[0].level == .normal)

        sessionA.ingestForProbe(
            #"{"type":"turn_failed","seq":3,"code":"quota_exhausted","message":"usage limit reached","retry_after_seconds":900}"#
        )
        #expect(sessionB.usage.windows.first?.percent == "100%")
        #expect(sessionB.usage.message == "usage limit reached")
        let exhaustedPresentation = shared.fleetPresentation(at: UInt64(base.timeIntervalSince1970) + 10)
        #expect(exhaustedPresentation.quotas.first?.level == .low)
    }

    @Test
    func fleetPresentationGroupsByMachineAndSpellsOutResetAndStaleness() async {
        #expect(SharedQuotaModel.periodLabel(QuotaWindow(id: "five_hour", label: "5-hour quota", remainingPercent: 50, resetsAt: nil)) == L10n.tr("5 hours"))
        #expect(SharedQuotaModel.periodLabel(QuotaWindow(id: "seven_day", label: "Weekly · All models", remainingPercent: 50, resetsAt: nil)) == L10n.tr("This week"))
        #expect(SharedQuotaModel.periodLabel(QuotaWindow(id: "grok/weekly", label: "本周额度", remainingPercent: 50, resetsAt: nil)) == L10n.tr("This week"))
        #expect(SharedQuotaModel.periodLabel(QuotaWindow(id: "codex/primary", label: "5 小时额度", remainingPercent: 50, resetsAt: nil, durationMinutes: 300)) == L10n.tr("5 hours"))
        #expect(SharedQuotaModel.periodLabel(QuotaWindow(id: "seven_day_opus", label: "Weekly · Opus", remainingPercent: 50, resetsAt: nil)) == L10n.tr("Weekly · Opus"))
        #expect(SharedQuotaModel.periodLabel(QuotaWindow(id: "antigravity/gemini-5h", label: "Gemini · 5-Hour", remainingPercent: 50, resetsAt: nil, durationMinutes: 300)) != L10n.tr("5 hours"))

        #expect(SharedQuotaModel.resetsIn(2 * 86_400 + 6 * 3600 + 59) == L10n.tr("Resets in %lld d %lld hr", 2, 6))
        #expect(SharedQuotaModel.resetsIn(3600 + 15 * 60) == L10n.tr("Resets in %lld hr %lld min", 1, 15))
        #expect(SharedQuotaModel.resetsIn(20) == L10n.tr("Resets in %lld min", 1))
        #expect(SharedQuotaModel.updatedAgo(3 * 3600 + 5) == L10n.tr("Updated %lld hr ago", 3))

        let service = MockQuotaService()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let now = UInt64(base.timeIntervalSince1970)
        await service.setSnapshot(FleetSnapshot(observations: [
            FleetSnapshot.Observation(
                machine: "local", agent: "codex", model: nil, account: String(repeating: "e", count: 64), plan: "pro",
                windows: [FleetSnapshot.Window(id: "codex/primary", remaining: 30, resets_at: now + 3 * 86_400 + 3600, duration_minutes: 10_080)],
                checked_at: now, source: "active_probe", exhausted_until: nil, message: nil),
            FleetSnapshot.Observation(
                machine: "local", agent: "claude", model: nil, account: String(repeating: "f", count: 64), plan: "max",
                windows: [FleetSnapshot.Window(id: "five_hour", remaining: 40, resets_at: now + 4500, duration_minutes: 300)],
                checked_at: now - 7 * 3600, source: "active_probe", exhausted_until: nil, message: nil),
        ]))
        let shared = SharedQuotaModel(service: service, now: { base })
        await shared.loadFromDisk()
        let presentation = shared.fleetPresentation(at: now)

        #expect(presentation.machines.map(\.id) == ["local"])
        #expect(presentation.quotas.allSatisfy { $0.machine == "local" })
        #expect(presentation.quotas.allSatisfy { !$0.title.contains(L10n.tr("This Mac")) })
        let codex = presentation.quotas.first { $0.agent == "Codex" }
        #expect(codex?.title == L10n.tr("This week"))
        #expect(codex?.level == .near)
        #expect(codex?.agentNote == nil)
        #expect(codex?.detail == L10n.tr("Resets in %lld d %lld hr", 3, 1))
        let claude = presentation.quotas.first { $0.agent == "Claude" }
        #expect(claude?.title == L10n.tr("5 hours"))
        #expect(claude?.level == .stale)
        #expect(claude?.agentNote == [L10n.tr("Stale snapshot"), L10n.tr("Updated %lld hr ago", 7)].joined(separator: " · "))
        #expect(claude?.detail == L10n.tr("Resets in %lld hr %lld min", 1, 15))
    }

    @Test
    func singleFlightIdleSkipAndPostTurnSmartCalibration() async {
        let nowSecs: UInt64 = 1_800_000_000
        var clock = Date(timeIntervalSince1970: Double(nowSecs))
        let service = MockQuotaService()
        await service.setSnapshot(
            FleetSnapshot(
                observations: [
                    FleetSnapshot.Observation(
                        machine: "local",
                        agent: "codex",
                        model: nil,
                        account: String(repeating: "d", count: 64),
                        plan: "pro",
                        windows: [FleetSnapshot.Window(id: "codex/primary", remaining: 80, resets_at: nowSecs + 7200, duration_minutes: 300)],
                        checked_at: nowSecs,
                        source: "active_probe",
                        exhausted_until: nil,
                        message: nil
                    )
                ]
            )
        )

        let shared = SharedQuotaModel(service: service, now: { clock })
        await shared.loadFromDisk()

        // Smart refresh while idle within retention window skips subprocess completely.
        clock = clock.addingTimeInterval(300)
        await shared.refresh(machine: "local", agent: "codex", force: false)
        #expect(await service.calls().isEmpty)

        // Activity after checkedAt enables single-flight smart probe on next turn completion or smart refresh.
        shared.noteTurnCompleted(machine: "local", agent: "codex", tokens: 400)
        for _ in 0..<100 {
            if await !service.calls().isEmpty { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        // Let triggerProbe sleep finish if still in-flight so calls array reflects completed task.
        try? await Task.sleep(nanoseconds: 40_000_000)
        #expect(await service.calls().count == 1)
        #expect(await service.calls().first?.agent == "codex")
        #expect(await service.calls().first?.smart == true)

        // Concurrent forced refreshes collapse into one probe flight.
        clock = clock.addingTimeInterval(120)
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await shared.refresh(machine: "local", agent: "codex", force: true) }
            group.addTask { await shared.refresh(machine: "local", agent: "codex", force: true) }
        }
        #expect(await service.calls().count == 2)
        #expect(await service.calls().last?.smart == false)
    }

    @Test
    func antigravityComposerRingTracksSelectedModelWithoutShowingThirdPartyExhaustion() {
        let model = AgentStreamModel(probeSessionID: "agy-composer-ring", agentTool: "antigravity")
        defer { model.detach() }
        let composer = AgentComposerContainerNSView(model: model)

        model.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"antigravity","capabilities":["prompt","model_select","usage","refresh_usage"]}"#)
        model.ingestForProbe(#"{"type":"model_catalog","seq":2,"models":[{"id":"gemini-pro-orchestrator-neon","name":"Orchestrator (Neon)","efforts":[],"images":true,"is_default":false},{"id":"claude-opus-5-5","name":"Claude Opus 5.5","efforts":["low","medium","high"],"images":true,"is_default":false}]}"#)
        model.ingestForProbe(#"{"type":"model_selected","seq":3,"model":"gemini-pro-orchestrator-neon"}"#)
        model.ingestForProbe(#"{"type":"rate_limit","seq":4,"replace":true,"supported":true,"windows":[{"id":"antigravity/gemini-5h","label":"Gemini · 5-Hour","utilization":0.22},{"id":"antigravity/gemini-weekly","label":"Gemini · Weekly","utilization":0.37},{"id":"antigravity/3p-weekly","label":"Claude/GPT · Weekly","utilization":1.0}]}"#)

        _ = composer.syncAndLayout(width: 720)
        #expect(composer.usageRingStateForTesting?.percent == 37)
        #expect(composer.usageRingStateForTesting?.tier == 0)
        let geminiTip = composer.usageRingButtonForTesting.toolTip ?? ""
        #expect(geminiTip.contains("22%") && geminiTip.contains("37%"))
        #expect(!geminiTip.contains("100%"))

        let popover = NativeUsagePopoverController.makeContent(usage: model.usage, style: .current, now: Date(), onOpenAll: {})
        let texts = popover.descendants(NSTextField.self).map(\.stringValue)
        #expect(texts.contains("22%") && texts.contains("37%") && texts.contains("100%"))

        model.ingestForProbe(#"{"type":"model_selected","seq":5,"model":"claude-opus-5-5","effort":"high"}"#)
        _ = composer.syncAndLayout(width: 720)
        #expect(composer.usageRingStateForTesting?.percent == 100)
        #expect(composer.usageRingStateForTesting?.tier == 2)
        #expect((composer.usageRingButtonForTesting.toolTip ?? "").contains("100%"))
    }
}
