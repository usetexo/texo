import Foundation

///
///
public struct SyncClient: Sendable {
    public let baseURL: URL
    private let session: URLSession

    public init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    public struct Account: Sendable, Equatable {
        public let token: String
        public let wrappedKey: Data
    }

    public struct RemoteVault: Sendable, Equatable {
        public let version: Int
        public let blob: Data?
        public let wrappedKey: Data
        public let hasRecovery: Bool
        ///
        public let unchanged: Bool
        public var entryDelta: Bool = false
        public var entryDeltaHistory: Bool = false
    }

    public enum Failure: Error, Equatable {
        case badCredentials
        case emailTaken
        case unauthorized
        case conflict(version: Int, blob: Data?)
        case server(status: Int, message: String)
        case transport(String)
        case malformedResponse
    }


    public struct AutomationDecision: Codable, Equatable, Sendable {
        public let accepted: Bool
        public let revision: Int
    }

    public func subscriptionAutomation(token: String, changing previous: AutomationDecision? = nil) async throws -> AutomationDecision {
        let body = previous.map { ["accepted": !$0.accepted, "revision": $0.revision] as [String: Any] }
        let json = try await request(body == nil ? "GET" : "PUT", "/v1/agent/subscription-automation",
                                     body: body, token: token, headers: ["Cache-Control": "no-cache"])
        return try JSONDecoder().decode(AutomationDecision.self, from: JSONSerialization.data(withJSONObject: json))
    }

    public func enrollRelay(token: String, name: String) async throws -> String {
        let json = try await post("/v1/relay/enroll", body: ["name": name], token: token)
        guard let scoped = json["token"] as? String, !scoped.isEmpty else {
            throw Failure.malformedResponse
        }
        return scoped
    }

    public func enrollNetwork(token: String, name: String) async throws -> (device: String, hostname: String, token: String) {
        let response = try await post("/v1/network/enroll", body: ["name": name, "instance": NetworkConfiguration.instance(name: name)], token: token)
        guard let device = response["device"] as? String, let hostname = response["hostname"] as? String,
              let scoped = response["token"] as? String, !scoped.isEmpty else { throw Failure.malformedResponse }
        return (device, hostname, scoped)
    }

    public func register(
        email: String,
        authHash: Data,
        wrappedKey: Data,
        recoveryAuthHash: Data,
        recoveryWrappedKey: Data
    ) async throws -> Account {
        let json = try await post("/v1/register", body: [
            "email": email,
            "auth_hash": authHash.base64EncodedString(),
            "wrapped_key": wrappedKey.base64EncodedString(),
            "recovery_auth_hash": recoveryAuthHash.base64EncodedString(),
            "recovery_wrapped_key": recoveryWrappedKey.base64EncodedString(),
        ])
        return try account(from: json)
    }

    ///
    public func recover(email: String, recoveryAuthHash: Data) async throws -> Account {
        let json = try await post("/v1/recover", body: [
            "email": email,
            "recovery_auth_hash": recoveryAuthHash.base64EncodedString(),
        ])
        return try account(from: json)
    }

    public func setRecovery(
        token: String, recoveryAuthHash: Data, recoveryWrappedKey: Data
    ) async throws {
        _ = try await request("PUT", "/v1/vault/recovery", body: [
            "recovery_auth_hash": recoveryAuthHash.base64EncodedString(),
            "recovery_wrapped_key": recoveryWrappedKey.base64EncodedString(),
        ], token: token)
    }

    public func login(email: String, authHash: Data) async throws -> Account {
        let json = try await post("/v1/login", body: [
            "email": email,
            "auth_hash": authHash.base64EncodedString(),
        ])
        return try account(from: json)
    }

    public func logout(token: String) async throws {
        _ = try await post("/v1/logout", body: [:], token: token)
    }


    func historyChanges(token: String, id: String, after: Int64, legacy: Bool) async throws -> AgentHistoryChanges {
        try decodeReplica(await request("GET", "/v2/history/\(id)/changes?after=\(after)&legacy=\(legacy)", body: nil, token: token))
    }
    func putHistoryDescriptor(token: String, head: String, id: String, blob: Data, objects: [String], supersedes: [String]) async throws {
        let value = try await request("PUT", "/v2/history/\(head)/items/\(id)", body: ["blob": blob.base64EncodedString(), "objects": objects, "supersedes": supersedes], token: token)
        guard value["acked"] as? String == id else { throw Failure.malformedResponse }
    }
    public func historyHead(token: String, id: String) async throws -> (Int, Data?) {
        let value = try await request("GET", "/v1/history/heads/\(id)", body: nil, token: token)
        guard let version = value["version"] as? Int else { throw Failure.malformedResponse }
        return (version, (value["blob"] as? String).flatMap { Data(base64Encoded: $0) })
    }
    public func putHistoryHead(token: String, id: String, version: Int, blob: Data, objects: [String]) async throws -> Int {
        let value = try await request("PUT", "/v1/history/heads/\(id)", body: ["base_version": version, "blob": blob.base64EncodedString(), "objects": objects], token: token)
        guard let version = value["version"] as? Int else { throw Failure.malformedResponse }
        return version
    }
    public func historyObject(token: String, id: String) async throws -> Data? {
        let value = try await request("GET", "/v1/history/objects/\(id)", body: nil, token: token)
        return (value["blob"] as? String).flatMap { Data(base64Encoded: $0) }
    }
    public func putHistoryObject(token: String, id: String, blob: Data) async throws {
        _ = try await request("PUT", "/v1/history/objects/\(id)", body: ["blob": blob.base64EncodedString()], token: token)
    }
    /// Return true when a prior attempt already stored this immutable object.
    public func prepareHistoryObject(token: String, id: String, bytes: Int) async throws -> Bool {
        let value: [String: Any]
        do {
            value = try await request("GET", "/v1/history/objects/\(id)/status?bytes=\(bytes)", body: nil, token: token)
        } catch Failure.server(let status, _) where status == 404 || status == 405 {
            return false // Older services retain the existing bounded PUT protocol.
        }
        guard let exists = value["exists"] as? Bool, let canUpload = value["can_upload"] as? Bool else {
            throw Failure.malformedResponse
        }
        guard exists || canUpload else { throw Failure.server(status: 507, message: "历史副本存储空间已满") }
        return exists
    }

    func replicaPage(token: String, after: Int64, upper: Int64? = nil, epoch: Int64 = 1) async throws -> ReplicaPage {
        let path = "/v2/replica/changes?after=\(after)" + (upper.map { "&upper=\($0)" } ?? "")
        return try decodeReplica(await request("GET", path, body: nil, token: token, headers: ["x-texo-replica-epoch": String(epoch)]))
    }
    func replicaKeys(token: String, keys: [String], epoch: Int64 = 1) async throws -> ReplicaPage {
        try decodeReplica(await request("POST", "/v2/replica/keys", body: ["keys": keys], token: token, headers: ["x-texo-replica-epoch": String(epoch)]))
    }
    func replicaReconcile(token: String, fingerprints: [String: String], epoch: Int64 = 1) async throws -> ReplicaDifference {
        try decodeReplica(await request("POST", "/v2/replica/reconcile", body: ["fingerprints": fingerprints], token: token, headers: ["x-texo-replica-epoch": String(epoch)]))
    }
    func replicaPush(token: String, mutations: [ReplicaMutation], epoch: Int64 = 1) async throws -> [String] {
        let objects = try JSONSerialization.jsonObject(with: JSONEncoder().encode(mutations))
        let json = try await request("POST", "/v2/replica/push", body: ["mutations": objects], token: token, headers: ["x-texo-replica-epoch": String(epoch)])
        guard let ids = json["acked"] as? [String], Set(ids) == Set(mutations.map(\.id)) else { throw Failure.malformedResponse }
        return ids
    }
    func replicaStatus(token: String) async throws -> ReplicaStatus {
        try decodeReplica(await request("GET", "/v2/replica/state", body: nil, token: token))
    }
    func replicaCheckpoint(token: String, epoch: Int64, cursor: Int64, heads: [String:[String]], keep: Set<String>) async throws {
        _ = try await request("POST", "/v3/replica/checkpoint", body: ["epoch":epoch,"cursor":cursor,
            "frontier_digest":replicaFrontierDigest(heads),"keep":keep.sorted(),
            "request_id":replicaHash(Data(UUID().uuidString.utf8))], token:token,
            headers:["x-texo-replica-epoch":String(epoch)])
    }
    func replicaMetadata(token: String) async throws -> (wrappedKey: Data, hasRecovery: Bool) {
        let json = try await request("GET", "/v2/replica/state", body: nil, token: token)
        guard let wrapped = (json["wrapped_key"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let recovery = json["has_recovery"] as? Bool else { throw Failure.malformedResponse }
        return (wrapped, recovery)
    }
    private func decodeReplica<T: Decodable>(_ value: [String: Any]) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: value)) }
        catch { throw Failure.malformedResponse }
    }

    static let knownVersionHeader = "X-Vault-Known-Version"

    ///
    ///
    public func vault(token: String, knownVersion: Int? = nil, preferEntryDelta: Bool = false) async throws -> RemoteVault {
        var extra: [String: String] = [:]
        if preferEntryDelta { extra["X-Vault-Entry-Delta"] = "1" }
        if let knownVersion {
            extra[Self.knownVersionHeader] = String(knownVersion)
        }
        let json = try await request("GET", "/v1/vault", body: nil, token: token, headers: extra)
        guard let version = json["version"] as? Int,
              let wrapped = (json["wrapped_key"] as? String).flatMap({ Data(base64Encoded: $0) })
        else { throw Failure.malformedResponse }
        let blob = (json["blob"] as? String).flatMap { Data(base64Encoded: $0) }
        return RemoteVault(
            version: version, blob: blob, wrappedKey: wrapped,
            hasRecovery: json["has_recovery"] as? Bool ?? false,
            unchanged: json["unchanged"] as? Bool ?? false,
            entryDelta: json["entry_delta"] as? Bool ?? false,
            entryDeltaHistory: json["entry_delta_history"] as? Bool ?? false
        )
    }

    func vaultEntryDelta(token: String, local: VaultEntryContainer) async throws -> VaultEntryDeltaResponse {
        let json = try await request("POST", "/v1/vault/delta", body: ["entries": local.fingerprints], token: token)
        return try entryDeltaResponse(json)
    }

    func vaultEntryChanges(token: String, since version: Int) async throws -> VaultEntryDeltaResponse {
        let json = try await request("GET", "/v1/vault/changes?since=\(version)", body: nil, token: token)
        return try entryDeltaResponse(json)
    }

    private func entryDeltaResponse(_ json: [String: Any]) throws -> VaultEntryDeltaResponse {
        guard let data = try? JSONSerialization.data(withJSONObject: json),
              let delta = try? JSONDecoder().decode(VaultEntryDeltaResponse.self, from: data),
              Data(base64Encoded: delta.wrapped_key) != nil else { throw Failure.malformedResponse }
        try delta.container.validate()
        return delta
    }

    func putVaultEntryDelta(token: String, baseVersion: Int, baseline: [String: String], local: VaultEntryContainer) async throws -> Int {
        let json = try await request("PATCH", "/v1/vault/delta",
            body: local.patch(comparedTo: baseline, version: baseVersion), token: token)
        guard let version = json["version"] as? Int else { throw Failure.malformedResponse }
        return version
    }

    ///
    @discardableResult
    public func putVault(token: String, baseVersion: Int, blob: Data) async throws -> Int {
        let json = try await request("PUT", "/v1/vault", body: [
            "base_version": baseVersion,
            "blob": blob.base64EncodedString(),
        ], token: token)
        guard let version = json["version"] as? Int else { throw Failure.malformedResponse }
        return version
    }

    ///
    public func changeKey(token: String, newAuthHash: Data, newWrappedKey: Data) async throws {
        _ = try await request("PUT", "/v1/vault/key", body: [
            "new_auth_hash": newAuthHash.base64EncodedString(),
            "new_wrapped_key": newWrappedKey.base64EncodedString(),
        ], token: token)
    }

    public func health() async throws -> String {
        let json = try await request("GET", "/healthz", body: nil, token: nil)
        guard let build = json["build"] as? String else { throw Failure.malformedResponse }
        return build
    }


    private func account(from json: [String: Any]) throws -> Account {
        guard let token = json["token"] as? String,
              let wrapped = (json["wrapped_key"] as? String).flatMap({ Data(base64Encoded: $0) })
        else { throw Failure.malformedResponse }
        return Account(token: token, wrappedKey: wrapped)
    }

    private func post(
        _ path: String, body: [String: Any], token: String? = nil
    ) async throws -> [String: Any] {
        try await request("POST", path, body: body, token: token)
    }

    ///
    ///
    func endpoint(_ path: String) -> URL {
        let base = baseURL.absoluteString.hasSuffix("/")
            ? String(baseURL.absoluteString.dropLast())
            : baseURL.absoluteString
        let tail = path.hasPrefix("/") ? path : "/\(path)"
        return URL(string: base + tail) ?? baseURL
    }

    private func request(
        _ method: String, _ path: String, body: [String: Any]?, token: String?,
        headers: [String: String] = [:]
    ) async throws -> [String: Any] {
        var req = URLRequest(url: endpoint(path))
        req.httpMethod = method
        req.timeoutInterval = 20
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        for (name, value) in headers {
            req.setValue(value, forHTTPHeaderField: name)
        }
        if let token {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw Failure.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw Failure.malformedResponse }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]

        switch http.statusCode {
        case 200 ..< 300:
            return json
        case 401:
            throw token == nil ? Failure.badCredentials : Failure.unauthorized
        case 409:
            guard let version = json["version"] as? Int else { throw Failure.emailTaken }
            return try conflict(version: version, json: json)
        default:
            throw Failure.server(
                status: http.statusCode,
                message: json["error"] as? String ?? "服务端回了 \(http.statusCode)"
            )
        }
    }

    private func conflict(version: Int, json: [String: Any]) throws -> [String: Any] {
        throw Failure.conflict(
            version: version,
            blob: (json["blob"] as? String).flatMap { Data(base64Encoded: $0) }
        )
    }
}
