import Combine
import TexoCore
import Foundation
import UserNotifications

/// Business authority is the CLI ledger. This model holds its last confirmed snapshot.
@MainActor
final class ScheduledTasksModel {
    let changes = PassthroughSubject<Void, Never>()
    private(set) var tasks: [ScheduledTask] = []
    private(set) var templates: [LoopTemplate] = []
    private(set) var timer: ScheduleTimerStatus?
    let client: ScheduleClient
    init(client: ScheduleClient? = nil) {
        self.client = client ?? ScheduleClient(binary: Bundle.main.executableURL!
            .deletingLastPathComponent().appendingPathComponent("texo"))
    }
    func reloadTasks() async throws {
        let next = try await client.list()
        for task in next where task.session_mode == "reuse_loop" {
            if let state = task.loop_state, [.needs_attention, .error, .quota_paused].contains(state),
               tasks.first(where: { $0.id == task.id })?.loop_state != state {
                let content = UNMutableNotificationContent()
                content.title = task.title + " · " + state.label
                content.body = task.loop_summary ?? L10n.tr("See the Loop session")
                let center = UNUserNotificationCenter.current()
                if (try? await center.requestAuthorization(options: [.alert, .sound])) == true {
                    try? await center.add(UNNotificationRequest(identifier: "loop-" + task.id, content: content, trigger: nil))
                }
            }
        }
        if tasks != next { tasks = next; changes.send() }
    }
    func reloadTemplates() async throws {
        let next = try JSONDecoder().decode([LoopTemplate].self, from: await client.call(["templates", "--json"]))
        if templates != next { templates = next; changes.send() }
    }
    func reloadTimer() async throws {
        let next = try await client.timerStatus()
        if timer != next { timer = next; changes.send() }
    }
    private func commit(_ task: ScheduledTask) {
        if let index = tasks.firstIndex(where: { $0.id == task.id }) { tasks[index] = task }
        else { tasks.append(task) }
        changes.send()
    }
    func save(_ draft: ScheduleDraft) async throws {
        let data = try await client.call(draft.arguments)
        guard let confirmed = try? JSONDecoder().decode(ScheduledTask.self, from: data) else {
            throw ScheduleClient.Failure(L10n.tr("Save status is unknown. Your draft is preserved. Close the form and refresh the list before retrying."))
        }
        commit(confirmed)
    }
    func enable(_ id: String, _ enabled: Bool) async throws {
        let data = try await client.call([enabled ? "enable" : "disable", id, "--json"])
        commit(try JSONDecoder().decode(ScheduledTask.self, from: data))
    }
    func remove(_ id: String) async throws {
        _ = try await client.call(["rm", id, "--json"])
        tasks.removeAll { $0.id == id }; changes.send()
    }
    func run(_ id: String) async throws {
        struct Report: Decodable { var status: String; var session: String? }
        let report = try JSONDecoder().decode(Report.self, from: await client.call(["run", id, "--json"]))
        try await reloadTasks()
        guard report.status == "started", report.session != nil else {
            throw ScheduleClient.Failure(L10n.tr("The task did not start. Check the details before retrying.\n") + (tasks.first { $0.id == id }?.last?.error ?? report.status))
        }
    }
    func setTimer(_ enabled: Bool) async throws {
        _ = try await client.call(["agent", enabled ? "install" : "uninstall"])
        try await reloadTimer()
        guard timer?.active == enabled else {
            throw ScheduleClient.Failure(L10n.tr("Timer status is unknown. Refresh to check again."))
        }
    }
}

struct ScheduleWorkspaceChoice: Identifiable, Equatable {
    let id: String
    let name: String
}

struct ScheduledTaskRow: Identifiable, Equatable {
    let id: String
    let title: String
    let prompt: String
    let schedule: String
    let state: String
    let loopState: LoopState?
    let loopSummary: String
    let next: String
    let last: String
    let lastSession: String?
    let lastError: String?
    let enabled: Bool
    let completed: Bool
    let editable: Bool
    let draft: ScheduleDraft
}

/// Only presentation values and interaction state are published to the settings subtree.
@MainActor
final class ScheduledTasksViewModel: ObservableObject {
    @Published private(set) var templates: [LoopTemplate] = []
    @Published private(set) var rows: [ScheduledTaskRow] = []
    @Published private(set) var loopRows: [ScheduledTaskRow] = []
    @Published private(set) var timerTitle = L10n.tr("Not checked yet")
    @Published private(set) var timerActive = false
    @Published private(set) var busy = false
    @Published private(set) var loaded = false
    @Published private(set) var errors: [String: String] = [:]
    @Published var draft: ScheduleDraft?
    private var hidden: Set<String> = []
    private let model: ScheduledTasksModel
    private var subscription: AnyCancellable?

    init(model: ScheduledTasksModel) {
        self.model = model
        subscription = model.changes.sink { [weak self] in self?.capture() }
        capture()
    }
    private func capture() {
        if templates != model.templates { templates = model.templates }
        let next = model.tasks.filter { !hidden.contains($0.id) }.map { task in
            let date = { (ms: UInt64) in Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .abbreviated, time: .shortened) }
            let rule: String
            switch task.spec.kind {
            case "daily": rule = L10n.tr("Daily at %02d:%02d", task.spec.hour ?? 0, task.spec.minute ?? 0)
            case "every":
                let seconds = task.spec.seconds ?? 0
                if seconds % 86400 == 0 { rule = L10n.tr("Every %lld days", seconds / 86400) }
                else if seconds % 3600 == 0 { rule = L10n.tr("Every %lld hours", seconds / 3600) }
                else if seconds % 60 == 0 { rule = L10n.tr("Every %lld min", seconds / 60) }
                else { rule = L10n.tr("Every %lld sec", seconds) }
            case "once": rule = L10n.tr("Once · ") + date(task.spec.at_ms ?? 0)
            default: rule = L10n.tr("This version does not support this schedule")
            }
            let completed = task.spec.kind == "once" && task.next_run_at_ms == 0
            let state = completed ? "Finished" : (task.enabled ? L10n.tr("Enabled") : L10n.tr("Disabled"))
            let nextRun = task.enabled && task.next_run_at_ms > 0 ? date(task.next_run_at_ms) : "—"
            var last = L10n.tr("Never run")
            if let run = task.last {
                last = (run.status == "started" ? (task.session_mode == "reuse_loop" ? L10n.tr("Woke session · ") : L10n.tr("Created session · ")) : (run.status == "error" ? L10n.tr("Failed to start · ") : L10n.tr("Skipped · "))) + date(run.at_ms)
                if run.late_ms >= 60_000 { last += L10n.tr(" · %lld min late", run.late_ms / 60_000) }
            }
            return ScheduledTaskRow(id: task.id, title: task.title, prompt: task.prompt, schedule: rule,
                state: state, loopState: task.session_mode == "reuse_loop" ? task.loop_state : nil, loopSummary: task.loop_summary ?? "", next: nextRun, last: last, lastSession: task.loop_session_id ?? task.last?.session, lastError: task.last?.error.map { FeedbackText.diagnostics($0) },
                enabled: task.enabled, completed: completed, editable: ScheduleDraft.Frequency(rawValue: task.spec.kind) != nil,
                draft: ScheduleDraft(task: task))
        }
        if rows != next { rows = next }
        let loops = next.filter { $0.loopState != nil }
        if loopRows != loops { loopRows = loops }
        let active = model.timer?.active == true
        let title = active ? "On" : (model.timer == nil ? L10n.tr("Not checked yet") : (model.timer?.installed == true ? L10n.tr("Installed, disabled") : L10n.tr("Off")))
        if timerTitle != title { timerTitle = title }
        if timerActive != active { timerActive = active }
    }
    func error(for prefix: String) -> String? {
        let messages = errors.keys.sorted().filter { $0.hasPrefix(prefix) }.compactMap { errors[$0] }
        return messages.isEmpty ? nil : messages.joined(separator: "\n\n")
    }
    private func record(_ error: any Error, source: String) {
        guard !FeedbackText.isCancellation(error) else { return }
        errors[source] = FeedbackText.diagnostics(error.localizedDescription)
    }
    func refresh() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do { try await model.reloadTasks(); loaded = true; errors.removeValue(forKey: "load") }
        catch { record(error, source: "load") }
        do { try await model.reloadTemplates(); errors.removeValue(forKey: "templates") }
        catch { record(error, source: "templates") }
        do { try await model.reloadTimer(); errors.removeValue(forKey: "timer:status") }
        catch { record(error, source: "timer:status") }
    }
    func save() async {
        guard !busy, let value = draft, value.validation() == nil else { return }
        busy = true; defer { busy = false }
        let source = "save:\(value.id)"
        do { try await model.save(value); errors.removeValue(forKey: source); draft = nil }
        catch { record(error, source: source) }
    }
    func setEnabled(_ row: ScheduledTaskRow, _ enabled: Bool) async {
        await operate("task:\(row.id):enable") { try await self.model.enable(row.id, enabled) }
    }
    func run(_ id: String) async {
        await operate("task:\(id):run") { try await self.model.run(id) }
    }
    func remove(_ id: String) async {
        guard !busy else { return }
        hidden.insert(id); capture()
        await operate("task:\(id):remove") { try await self.model.remove(id) }
        hidden.remove(id); capture()
    }
    func setTimer(_ enabled: Bool) async {
        await operate("timer:change") { try await self.model.setTimer(enabled) }
    }
    func openSession(_ id: String, using open: (String) -> Bool) {
        let source = "task:\(id):open"
        guard let session = rows.first(where: { $0.id == id })?.lastSession else { return }
        if open(session) { errors.removeValue(forKey: source) }
        else { errors[source] = L10n.tr("Last session unavailable. Check the local connection, then look in the sidebar or archive.") }
    }
    private func operate(_ source: String, action: () async throws -> Void) async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do { try await action(); errors.removeValue(forKey: source) }
        catch { record(error, source: source) }
    }
}
