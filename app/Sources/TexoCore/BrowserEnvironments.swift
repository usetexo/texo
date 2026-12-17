import Combine
import Foundation

/// Machine-local references to existing browser identities. Never stores cookies,
/// passwords or page contents, and never creates/replaces a browser profile.
@MainActor
public final class BrowserEnvironmentStore: ObservableObject {
    public struct Environment: Codable, Equatable, Identifiable, Sendable {
        public let id: String
        public var name: String
        public let sessionID: String
        public var created: UInt64?
        public let sourceAuthority: String?
        public let browserAuthority: BrowserAuthority?
        public let profile: String?
        public let engine: String
        public var paused: Bool
    }
    public struct Catalog: Codable, Equatable, Sendable {
        public var version = 1
        public var environments: [Environment] = []
        public var bindings: [String: String] = [:]
        public var bindingCreated: [String: UInt64]?
        public init() {}
    }
    public struct Lease: Codable, Equatable, Sendable {
        public let environment: String
        public let actor: String
        public let actorCreated: UInt64?
        public let token: String
        public let expiresMS: Double
    }
    public struct Failure: LocalizedError {
        public let code: String
        public let message: String
        public var errorDescription: String? { message }
        public init(_ code: String, _ message: String) { self.code = code; self.message = message }
    }
    @Published public private(set) var catalog = Catalog() { didSet { notifyDirectObservers() } }
    @Published public private(set) var leases: [String: Lease] = [:] { didSet { notifyDirectObservers() } }
    @Published public private(set) var inFlight: Set<String> = [] { didSet { notifyDirectObservers() } }
    @Published public private(set) var pendingPauses: Set<String> = [] { didSet { notifyDirectObservers() } }
    @Published public private(set) var persistenceError: String? { didSet { notifyDirectObservers() } }
    public private(set) var loadError: String?
    private struct DirectEntry {
        weak var owner: AnyObject?
        let handler: @MainActor () -> Void
    }
    private var directEntries: [DirectEntry] = []
    private let url: URL

    public func observeDirectly(_ owner: AnyObject, _ handler: @escaping @MainActor () -> Void) {
        directEntries.removeAll { $0.owner == nil || $0.owner === owner }
        directEntries.append(DirectEntry(owner: owner, handler: handler))
    }

    public func removeDirectObserver(_ owner: AnyObject) {
        directEntries.removeAll { $0.owner == nil || $0.owner === owner }
    }

    private func notifyDirectObservers() {
        directEntries.removeAll { $0.owner == nil }
        let snapshot = directEntries
        for entry in snapshot where entry.owner != nil {
            entry.handler()
        }
    }

    public init(url: URL) {
        self.url = url
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let value = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url))
            guard value.version == 1,
                  Set(value.environments.map(\.id)).count == value.environments.count,
                  Set(value.environments.map(\.sessionID)).count == value.environments.count,
                  value.environments.count <= 128, value.bindings.count <= 2048,
                  value.environments.allSatisfy({$0.created == nil || $0.created! > 0}),
                  value.environments.allSatisfy({$0.sourceAuthority.map{$0.utf8.count<=2048 && !$0.contains("\0")} ?? true}),
                  value.environments.allSatisfy({$0.browserAuthority.map{!$0.account.isEmpty && !$0.resource.isEmpty && $0.account.utf8.count<=512 && $0.resource.utf8.count<=512} ?? true}),
                  (value.bindingCreated?.count ?? 0) <= 2048,
                  value.bindingCreated?.allSatisfy({value.bindings[$0.key] != nil && $0.value > 0}) != false,
                  value.bindings.values.allSatisfy({ id in value.environments.contains { $0.id == id } }) else {
                throw Failure("invalid_catalog", "浏览器环境记录版本或引用无效")
            }
            catalog = value
        } catch { loadError = "浏览器环境未能读取，原文件已保留：\(error.localizedDescription)" }
    }
    public func isPaused(_ id: String) -> Bool {
        pendingPauses.contains(id) || catalog.environments.first { $0.id == id }?.paused == true
    }
    public func environment(_ id: String) throws -> Environment {
        guard let environment = catalog.environments.first(where: { $0.id == id }) else {
            throw Failure("environment_not_found", "浏览器环境不存在，请重新查询")
        }
        return environment
    }
    public func environment(forSession id: String) -> Environment? {
        catalog.environments.first { $0.sessionID == id }
    }
    public func bound(to actor: String, created: UInt64? = nil) -> Environment? {
        if let created,let original=catalog.bindingCreated?[actor],created != original{return nil}
        return catalog.bindings[actor].flatMap { id in catalog.environments.first { $0.id == id } }
    }
    private func commit(_ value: Catalog) throws {
        do { try persist(value); persistenceError = nil }
        catch {
            persistenceError = "环境变更未能保存。当前网页和原记录已保留；请检查本机存储后重试。"
            throw error
        }
    }
    private func persist(_ value: Catalog) throws {
        if let loadError { throw Failure("catalog_unavailable", loadError) }
        guard value.environments.count <= 128, value.bindings.count <= 2048 else {
            throw Failure("catalog_limit", "浏览器环境或任务绑定已达到上限，请移除不再使用的记录")
        }
        let data = try JSONEncoder().encode(value)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // An atomic private temporary file keeps even the initial write private.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".browser-environments-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw Failure("save_failed", "浏览器环境未能保存，当前记录未改变")
        }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else { try FileManager.default.moveItem(at: temporary, to: url) }
        catalog = value
    }
    @discardableResult
    public func register(name: String, session: String, profile: String?, engine: String, created: UInt64? = nil, sourceAuthority:String? = nil, browserAuthority:BrowserAuthority? = nil) throws -> Environment {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 120, !session.isEmpty else {
            throw Failure("invalid_environment", "请填写 1–120 字的环境名称，并选择已有网页")
        }
        var next = catalog
        if let index = next.environments.firstIndex(where: { $0.sessionID == session }) {
            guard next.environments[index].profile == profile, next.environments[index].engine == engine,
                  next.environments[index].sourceAuthority == sourceAuthority,
                  next.environments[index].browserAuthority == browserAuthority,
                  next.environments[index].created == nil || created == next.environments[index].created else {
                throw Failure("identity_changed", "原网页浏览身份或内核已改变，请先移除旧环境后重新登记")
            }
            next.environments[index].name = name
            if let created {next.environments[index].created=created}
            try commit(next)
            return next.environments[index]
        }
        let environment = Environment(id: UUID().uuidString, name: name, sessionID: session, created: created, sourceAuthority:sourceAuthority, browserAuthority:browserAuthority,
                                      profile: profile, engine: engine, paused: false)
        next.environments.append(environment)
        try commit(next)
        return environment
    }
    public func remove(_ id: String, now: Double) throws {
        _ = try environment(id)
        guard !inFlight.contains(id), leases[id].map({ $0.expiresMS > now }) != true else {
            throw Failure("busy", "环境仍在使用中，请先暂停并等待当前操作结束")
        }
        var next = catalog
        next.environments.removeAll { $0.id == id }
        next.bindings = next.bindings.filter { $0.value != id }
        next.bindingCreated=next.bindingCreated?.filter{next.bindings[$0.key] != nil}
        try commit(next)
        leases.removeValue(forKey: id)
        pendingPauses.remove(id)
    }
    public func bind(actor: String, environment id: String?, actorCreated: UInt64? = nil) throws {
        guard !actor.isEmpty else { throw Failure("actor_required", "需要精确任务 session ID") }
        if let id { _ = try environment(id) }
        if catalog.bindings[actor] == id && catalog.bindingCreated?[actor] == actorCreated { return }
        if let previous = catalog.bindings[actor], inFlight.contains(previous) || (leases[previous].map { $0.actor == actor && $0.expiresMS > Date().timeIntervalSince1970 * 1000 } ?? false) {
            throw Failure("busy", "请先释放原环境，再改变任务绑定")
        }
        var next = catalog
        next.bindings[actor] = id
        if next.bindingCreated==nil{next.bindingCreated=[:]}
        next.bindingCreated?[actor]=id == nil ? nil:actorCreated
        try commit(next)
    }
    public func setPaused(_ paused: Bool, environment id: String) throws {
        _ = try environment(id)
        var next = catalog
        let index = next.environments.firstIndex { $0.id == id }!
        next.environments[index].paused = paused
        // Revocation happens before disk IO, including when persistence fails.
        if paused { pendingPauses.insert(id); leases.removeValue(forKey: id) }
        try commit(next)
        pendingPauses.remove(id)
    }
    public func acquire(_ id: String, actor: String, seconds: Int, now: Double, actorCreated: UInt64? = nil) throws -> Lease {
        _ = try environment(id)
        guard !isPaused(id) else { throw Failure("paused", "已由你接管，请在网页菜单中允许 Agent 操作") }
        guard catalog.bindings[actor] == id,actorCreated == nil || catalog.bindingCreated?[actor] == actorCreated else { throw Failure("not_bound", "任务创建身份尚未绑定此浏览器环境，请重新选择已有环境") }
        guard (1...120).contains(seconds) else { throw Failure("invalid_lease", "占用时长需要在 1–120 秒之间") }
        if let lease = leases[id], lease.expiresMS > now {
            guard lease.actor == actor else { throw Failure("busy", "环境正在由任务 \(lease.actor) 使用") }
            guard lease.actorCreated == actorCreated else {throw Failure("identity_changed","原任务创建身份已改变，旧租约不能复用")}
            return lease
        }
        guard !inFlight.contains(id) else { throw Failure("busy", "前一操作尚未返回，请等待结果确认") }
        let lease = Lease(environment: id, actor: actor, actorCreated: actorCreated, token: UUID().uuidString,
                          expiresMS: now + Double(seconds) * 1000)
        leases[id] = lease
        return lease
    }
    public func validate(_ id: String, actor: String, token: String, now: Double, actorCreated: UInt64? = nil) throws {
        _ = try environment(id)
        guard !isPaused(id), catalog.bindings[actor] == id,actorCreated == nil || catalog.bindingCreated?[actor] == actorCreated,
              let lease = leases[id], lease.actor == actor, lease.token == token, lease.expiresMS > now,
              actorCreated == nil || lease.actorCreated == actorCreated else {
            throw Failure("lease_expired_or_revoked", "环境占用已过期、暂停或被撤销，请重新查询并观察页面")
        }
    }
    public func begin(_ id: String, actor: String, token: String, now: Double, actorCreated: UInt64? = nil) throws {
        try validate(id, actor: actor, token: token, now: now, actorCreated: actorCreated)
        guard !inFlight.contains(id) else { throw Failure("busy", "当前环境仍有操作执行中") }
        inFlight.insert(id)
    }
    public func revokeAll() { leases.removeAll() }
    public func finish(_ id: String) { inFlight.remove(id) }
    public func release(_ id: String, actor: String, token: String, now: Double) throws {
        try validate(id, actor: actor, token: token, now: now)
        guard !inFlight.contains(id) else { throw Failure("busy", "操作尚未返回，暂不能释放环境") }
        leases.removeValue(forKey: id)
    }
}
