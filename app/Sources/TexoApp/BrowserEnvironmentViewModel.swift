import AppKit
import Combine
import TexoCore

struct BrowserEnvironmentSnapshot: Equatable {
    var source: BrowserEnvironmentStore.Environment?
    var bound: BrowserEnvironmentStore.Environment?
    var environments: [BrowserEnvironmentStore.Environment]
    var sourceName: String
    var isWeb: Bool
    var canRegister: Bool
    var paused: Bool
    var leaseActor: String?
    var leaseExpires: Double?
    var loadError: String?
    var persistenceError: String?
}

/// Only owns presentation and interaction state. The App-owned environment store
/// remains the sole authority; the View never queries sessions or the catalog.
@MainActor
final class BrowserEnvironmentViewModel: ObservableObject {
    private let model: WorkspaceModel
    private let sessionID: String
    private let projection: PresentationProjection<BrowserEnvironmentSnapshot>
    private var forwarding: AnyCancellable?
    @Published private(set) var message: String?
    var snapshot: BrowserEnvironmentSnapshot { projection.value }
    func refresh() { projection.refresh() }

    init(sessionID: String, model: WorkspaceModel) {
        self.model = model; self.sessionID = sessionID
        projection = PresentationProjection {
            let store = model.browserEnvironments
            let session = model.session(withID: sessionID)
            let source = store.environment(forSession: sessionID)
            let bound = store.bound(to: sessionID,created:session?.createdAt)
            let isWeb: Bool = { if case .web = session?.kind { return true }; return false }()
            let environment = source ?? bound
            let lease = environment.flatMap { store.leases[$0.id] }
            return BrowserEnvironmentSnapshot(source: source, bound: bound,
                environments: isWeb ? [] : store.catalog.environments,
                sourceName: session?.displayName ?? "", isWeb: isWeb,
                canRegister: isWeb && session?.usesRemoteBrowser == false,
                paused: environment.map { store.isPaused($0.id) } ?? false,
                leaseActor: lease?.actor, leaseExpires: lease?.expiresMS,
                loadError: store.loadError, persistenceError: store.persistenceError)
        }
        projection.observe(model.compositionChanges.eraseToAnyPublisher())
        projection.observe(model.browserEnvironments.objectWillChange.eraseToAnyPublisher())
        forwarding = projection.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
    func register(name: String) {
        command(["action": "environment_register", "session": sessionID, "name": name])
    }
    func bind(_ id: String) { command(["action": "environment_bind", "environment": id, "actor": sessionID]) }
    func unbind() { command(["action": "environment_unbind", "actor": sessionID]) }
    func remove() {
        guard let source = snapshot.source else { return }
        command(["action": "environment_remove", "environment": source.id])
    }
    func resume() {
        guard let source = snapshot.source else { return }
        edit { try model.browserEnvironments.setPaused(false, environment: source.id) }
    }
    @discardableResult func takeOver(window: WindowState?, openSource: Bool) -> Bool {
        guard let environment = snapshot.source ?? snapshot.bound else { return false }
        return edit {
            try model.browserEnvironments.setPaused(true, environment: environment.id)
            if openSource {
                guard let source = model.session(withID: environment.sessionID), !source.archived else {
                    throw BrowserEnvironmentStore.Failure("source_unavailable", "The original page is archived or offline; restore it first")
                }
                model.open(source, in: window ?? model.activeWindow)
            }
        }
    }
    /// The Web surface copies this same text through its authorized Main. A
    /// presentation read never touches the system pasteboard or acquires a lease.
    var instructions: String? {
        guard let environment = snapshot.bound else { return nil }
        let ctx = model.session(withID: sessionID)?.origin == nil ? "texo" : "texo --remote \(MachineIdentity.relayName())"
        return "任务 \(sessionID) 已绑定浏览器宿主 \(MachineIdentity.relayName()) 上的环境 \(environment.id)。每次调用先固定一个 UUID，使用 \(ctx) browser --request-id <UUID> environment acquire --environment \(environment.id) --actor \(sessionID) 申请操作，取得 lease.token；observe/act/wait/navigate 使用 --environment、--actor、--lease，动作继续携带 tab 和 snapshot。结束后 environment release。先观察原页面确认登录与目标账号；暂停或结果未知时停止；只用 \(ctx) browser environment query --request <原UUID> --environment \(environment.id) --actor \(sessionID) 查询原请求，不重复 acquire 或 act。authority_current=false 仅为历史回执，需重新入场取得新授权。不要使用另一个浏览器身份代替。远端名称须以调用机器的 texo remote ls 核对。"
    }
    func copyInstructions() {
        guard let text = instructions else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    private func command(_ request: [String: Any]) {
        let result = model.handleBrowserEnvironmentCommand(request)
        message = (result["error"] as? [String: Any])?["message"] as? String
        projection.refresh()
    }
    @discardableResult private func edit(_ operation: () throws -> Void) -> Bool {
        defer { projection.refresh() }
        do { try operation(); message = nil; return true }
        catch { message = error.localizedDescription; return false }
    }
}
