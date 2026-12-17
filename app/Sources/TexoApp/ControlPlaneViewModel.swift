import Foundation
import Combine
import TexoCore

@MainActor
final class ControlPlaneViewModel {
    enum Tab: Int { case tasks, approvals }
    let changes = PassthroughSubject<Void, Never>()
    private(set) var tasks: [ControlPlaneTask] = []
    private(set) var listRevision = 0
    private(set) var visibleTasks: [ControlPlaneTask] = []
    private(set) var approvals: [ControlPlaneApproval] = []
    private(set) var lastCreatedTaskID: String?
    private(set) var summary = ControlPlaneTaskSummary()
    private(set) var ha: ControlPlaneHaRole?
    private(set) var dispatchStatus: ControlPlaneDispatchStatus?
    private(set) var error: String?
    private var queryError: String?
    private var validationError: String?
    private var commandErrors: [String: String] = [:]
    private(set) var loading = false
    private(set) var active = false
    private(set) var inFlight: Set<String> = []
    var tab: Tab = .tasks { didSet { listRevision += 1; selection = nil; changes.send() } }
    var status: ControlPlaneTaskStatus? { didSet { projectTasks(); reconcileSelection(); changes.send() } }
    var allWorkspaces = false { didSet { selection = nil; refresh() } }
    var selection: String? { didSet { if oldValue != selection { changes.send() } } }
    let currentWorkspace: String
    let offline: Bool
    private let client: ControlPlaneClient
    private var observation: AnyCancellable?
    private var refreshTask: Task<Void, Never>?
    private var commands: [String: Task<Void, Never>] = [:]
    private var requestIds: [String: String] = [:]
    private var confirmedKeys: Set<String> = []
    private var generation = 0
    private var refreshAgain = false

    init(client: ControlPlaneClient, workspace: String, offline: Bool = false) {
        self.client = client; currentWorkspace = workspace; self.offline = offline
    }
    var selectedTask: ControlPlaneTask? { visibleTasks.first { $0.entityId == selection } }
    var selectedApproval: ControlPlaneApproval? { approvals.first { $0.entityId == selection } }
    var notice: String? { error ?? (offline ? L10n.tr("Offline · Read-only snapshot. Connect to confirm approvals.") : nil) }
    var observerCount: Int { observation == nil ? 0 : 1 }

    func start(events: PassthroughSubject<Void, Never>) {
        guard !active else { return }; active = true
        observation = events.debounce(for: .milliseconds(150), scheduler: DispatchQueue.main).sink { [weak self] in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }
    func stop() {
        active = false; generation += 1
        observation?.cancel(); observation = nil
        refreshTask?.cancel(); refreshTask = nil; refreshAgain = false; loading = false
        for task in commands.values { task.cancel() }; commands.removeAll(); inFlight.removeAll(); confirmedKeys.removeAll()
    }
    private func projectTasks() {
        visibleTasks = tasks.filter { status == nil || $0.status == status }; listRevision += 1
    }
    private func reconcileSelection() {
        if tab == .tasks, !visibleTasks.contains(where: { $0.entityId == selection }) { selection = nil }
        if tab == .approvals, !approvals.contains(where: { $0.entityId == selection }) { selection = nil }
    }
    func refresh() {
        guard active else { return }
        if loading { refreshAgain = true; return }
        generation += 1; let epoch = generation
        loading = true; changes.send()
        let client = client, workspace = allWorkspaces ? nil : currentWorkspace, offline = offline
        refreshTask = Task { @MainActor [weak self] in
            do {
                let tasks = try await client.listTasks(workspace: workspace)
                let approvals = try await client.listApprovals(workspace: workspace)
                let summary: ControlPlaneTaskSummary
                if offline {
                    summary = .init(queued: tasks.filter { $0.status == .queued }.count,
                        running: tasks.filter { $0.status == .running }.count,
                        needsAttention: tasks.filter { $0.status == .needsAttention }.count,
                        inReview: tasks.filter { $0.status == .inReview }.count,
                        done: tasks.filter { $0.status == .done }.count,
                        cancelled: tasks.filter { $0.status == .cancelled }.count)
                } else { summary = try await client.taskSummary(workspace: workspace) }
                let ha: ControlPlaneHaRole?
                let dispatch: ControlPlaneDispatchStatus?
                var haError: String?
                if offline { ha = nil; dispatch = nil }
                else {
                    do { ha = try await client.haStatus() }
                    catch { ha = nil; haError = L10n.tr("HA status unconfirmed: ") + error.localizedDescription }
                    do { dispatch = try await client.dispatchStatus() }
                    catch ControlPlaneError.unavailable { dispatch = nil }
                    catch { dispatch = nil; haError = haError ?? (L10n.tr("Auto-dispatch status unconfirmed: ") + error.localizedDescription) }
                }
                guard !Task.isCancelled, let self, self.active, self.generation == epoch else { return }
                if self.tasks != tasks { self.tasks = tasks; self.projectTasks() }
                if self.approvals != approvals { self.approvals = approvals; self.listRevision += 1 }
                self.summary = summary; self.ha = ha; self.dispatchStatus = dispatch
                self.queryError = haError; self.updateError(); self.reconcileSelection(); self.finishedRefresh()
            } catch {
                guard !Task.isCancelled, let self, self.active, self.generation == epoch else { return }
                self.queryError = String(error.localizedDescription.prefix(512)); self.updateError(); self.finishedRefresh(confirmed: false)
            }
        }
    }
    private func finishedRefresh(confirmed: Bool = true) {
        loading = false; refreshTask = nil
        if confirmed && !refreshAgain { inFlight.subtract(confirmedKeys); confirmedKeys.removeAll() }; changes.send()
        if refreshAgain { refreshAgain = false; refresh() }
    }
    private func updateError() {
        let messages = [validationError, queryError].compactMap { $0 } + commandErrors.keys.sorted().compactMap { commandErrors[$0] }
        error = messages.isEmpty ? nil : messages.joined(separator: "\n")
    }
    func report(_ message: String) { validationError = message; updateError(); changes.send() }

    private func intentKey(_ parts: [String]) -> String {
        // Encoding strings cannot fail and preserves boundaries even for arbitrary user text.
        (try? JSONEncoder().encode(parts).base64EncodedString()) ?? UUID().uuidString
    }

    /// Same intent retains its ID after an unknown/error result; no automatic replay.
    private func run(key: String, intent: String, operation: @escaping @Sendable (ControlPlaneClient, String) async throws -> ControlPlaneTask?) {
        guard active, !inFlight.contains(key) else { return }
        guard !offline else { report(L10n.tr("Offline snapshot is read-only. Connect to confirm approvals.")); return }
        let requestId = requestIds[intent] ?? UUID().uuidString
        requestIds[intent] = requestId; inFlight.insert(key); validationError = nil; updateError(); changes.send()
        let client = client
        commands[key] = Task { @MainActor [weak self] in
            do {
                let selected = try await operation(client, requestId)
                guard !Task.isCancelled, let self, self.active else { return }
                self.requestIds.removeValue(forKey: intent); self.commandErrors.removeValue(forKey: key); self.updateError()
                self.commands.removeValue(forKey: key)
                if key == "create" { self.inFlight.remove(key) } else { self.confirmedKeys.insert(key) }
                if let created = selected {
                    self.lastCreatedTaskID = created.entityId
                    self.tab = .tasks; self.status = nil
                    if !self.tasks.contains(where: { $0.entityId == created.entityId }) { self.tasks.insert(created, at: 0); self.projectTasks() }
                    self.selection = created.entityId
                }
                self.changes.send(); self.refresh()
            } catch {
                guard !Task.isCancelled, let self, self.active else { return }
                self.inFlight.remove(key); self.commands.removeValue(forKey: key)
                self.commandErrors[key] = (key.hasPrefix("approval:") ? L10n.tr("Connect to confirm the decision. Its status is unknown.") : L10n.tr("Operation unconfirmed.")) + String(error.localizedDescription.prefix(512))
                self.updateError(); self.changes.send()
            }
        }
    }
    func create(title: String, prompt: String, workspace: String, priority: Int, role: String?, agent: String?, tags: [String], folder: String? = nil, isolation: String? = nil) {
        guard !inFlight.contains("create") else { return }
        lastCreatedTaskID = nil
        if workspace != currentWorkspace { allWorkspaces = true }
        let intent = intentKey(["create", title, prompt, workspace, String(priority), role ?? "", agent ?? "", folder ?? "", isolation ?? ""] + tags)
        run(key: "create", intent: intent) { client, id in
            try await client.createTask(requestId: id, title: title, prompt: prompt, workspace: workspace, priority: priority, role: role, agent: agent, tags: tags, folder: folder, isolation: isolation)
        }
    }
    func setAutoDispatchEnabled(_ enabled: Bool) {
        guard active, !inFlight.contains("dispatch-toggle") else { return }
        guard !offline else { report(L10n.tr("Offline snapshot is read-only. Connect to save settings.")); return }
        inFlight.insert("dispatch-toggle"); validationError = nil; commandErrors.removeValue(forKey: "dispatch-toggle"); updateError(); changes.send()
        let client = client
        commands["dispatch-toggle"] = Task { @MainActor [weak self] in
            do {
                try await client.setAutoDispatchEnabled(enabled)
                guard !Task.isCancelled, let self, self.active else { return }
                self.commands.removeValue(forKey: "dispatch-toggle")
                self.confirmedKeys.insert("dispatch-toggle")
                self.commandErrors.removeValue(forKey: "dispatch-toggle")
                self.updateError()
                self.changes.send()
                self.refresh()
            } catch {
                guard !Task.isCancelled, let self, self.active else { return }
                self.inFlight.remove("dispatch-toggle")
                self.commands.removeValue(forKey: "dispatch-toggle")
                self.commandErrors["dispatch-toggle"] = L10n.tr("Could not save auto-dispatch setting: ") + String(error.localizedDescription.prefix(512))
                self.updateError(); self.changes.send()
            }
        }
    }
    func approve(_ task: ControlPlaneTask, note: String) {
        run(key: "task:" + task.entityId, intent: intentKey(["approve", task.entityId, note])) { client, id in
            _ = try await client.approveTask(requestId: id, id: task.entityId, note: note); return nil
        }
    }
    func reject(_ task: ControlPlaneTask, note: String) {
        guard !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { report(L10n.tr("Enter a reason for requesting changes.")); return }
        run(key: "task:" + task.entityId, intent: intentKey(["reject", task.entityId, note])) { client, id in
            _ = try await client.rejectTask(requestId: id, id: task.entityId, note: note); return nil
        }
    }
    func cancel(_ task: ControlPlaneTask) {
        run(key: "task:" + task.entityId, intent: "cancel:" + task.entityId) { client, id in
            _ = try await client.cancelTask(requestId: id, id: task.entityId); return nil
        }
    }
    func resolve(_ approval: ControlPlaneApproval, option: ControlPlaneApprovalOption, note: String, head: String) {
        guard approval.status == "open" else { return }
        if option.effect == "reopen_cycle", note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || head.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            report("Reopening requires a review commit and note."); return
        }
        run(key: "approval:" + approval.entityId, intent: intentKey(["resolve", approval.entityId, option.id, note, head])) { client, id in
            _ = try await client.resolveApproval(requestId: id, id: approval.entityId, optionId: option.id, note: note, head: head); return nil
        }
    }
    func stepDown() {
        guard case .leader = ha else { return }
        run(key: "ha", intent: "ha.step_down:global") { client, id in _ = try await client.haStepDown(requestId: id); return nil }
    }
}
