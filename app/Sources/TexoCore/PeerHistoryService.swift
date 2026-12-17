import CryptoKit
import Foundation
import Network

/// Account-owned peer repository and transport lifecycle. Directory metadata
/// merges through the account Model; transcript bodies never enter its vault.
public actor PeerHistoryService: HistoryPeerAccess {
    public nonisolated let replica: AgentHistoryReplica
    public nonisolated let generation: String
    private let account: (any AccountPeerAccess)?
    private let remote: HistoryPeerRemote
    private let crypto: HistoryPeerCrypto
    private let name: String
    private let directory: URL
    private let session: URLSession
    private let request: @Sendable (String, [URLQueryItem]) throws -> URLRequest
    private var gateway: HistoryPeerGateway?
    private var ticker: Task<Void, Never>?
    private var migration: Task<Void, Never>?
    private var syncing: Task<Void, Error>?
    private var peers: [String: String] = [:]
    private var discoveredAt = Date.distantPast
    private var directorySucceededAt = Date.distantPast
    private var onlinePeers = Set<String>()
    private var stopped = false
    private var migrated = false
    private let retentionStamp: @Sendable () -> VaultChangeStamp
    private var pruneSchedule: RetentionPruneSchedule
    // Retain only for small peer sets. Keeping the first four for every client
    // in a large account would concentrate connections on the same providers.
    private var channels: [String: HistoryPeerChannel] = [:]

    public init(key: SymmetricKey, root: URL, server: URL, token: String, email: String, device: String, retainsHistory: @escaping @Sendable (String) -> Bool = { _ in true },
                retentionStamp: @escaping @Sendable () -> VaultChangeStamp = { VaultChangeStamp() }, pruneInterval: TimeInterval = RetentionPruneSchedule.defaultInterval, account: (any AccountPeerAccess)? = nil) throws {
        self.account = account
        self.retentionStamp = retentionStamp
        self.pruneSchedule = RetentionPruneSchedule(interval: pruneInterval)
        let account = try HistoryPeerCrypto.account(server: server, email: email)
        crypto = HistoryPeerCrypto(vaultKey: key, account: account)
        name = crypto.name(device: device)
        generation = Self.generation(key: key, server: server, token: token, email: email)
        let remote = HistoryPeerRemote(); self.remote = remote
        // Preserve the existing account cache scope during this transport change.
        replica = AgentHistoryReplica(key: key, directory: root,
            account: server.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "\n" + email, remote: remote, retainsHistory: retainsHistory)
        directory = root.appendingPathComponent(replica.scope)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15; configuration.timeoutIntervalForResource = 45
        configuration.httpCookieStorage = nil; configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: HistoryPeerNoRedirect(), delegateQueue: nil)
        request = { path, query in
            guard var parts = URLComponents(url: server, resolvingAgainstBaseURL: false),
                  parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
                  parts.scheme == "https" || parts.scheme == "http" && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(parts.host ?? "") else { throw HistoryPeerError.invalid }
            parts.path = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path
            if !parts.path.hasPrefix("/") { parts.path = "/" + parts.path }
            parts.queryItems = query.isEmpty ? nil : query
            if path.hasPrefix("/v1/relay/"), path != "/v1/relay/hosts" { parts.scheme = parts.scheme == "https" ? "wss" : "ws" }
            guard let url = parts.url else { throw HistoryPeerError.invalid }
            var value = URLRequest(url: url); value.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            return value
        }
    }
    public nonisolated static func generation(key: SymmetricKey, server: URL, token: String, email: String) -> String {
        var data = Data((server.absoluteString + "\n" + email + "\n" + token).utf8)
        data.append(key.withUnsafeBytes { Data($0) })
        return Data(SHA256.hash(data: data)).base64EncodedString()
    }
    public func start() async {
        guard ticker == nil, !stopped else { return }
        await remote.bind(self)
        if let saved = try? Data(contentsOf: directory.appendingPathComponent("peer-directory.json")),
           let entries = try? JSONDecoder().decode([String: String].self, from: saved) {
            peers = entries.filter { Self.validName($0.key) && (try? crypto.advertisement($0.value, name: $0.key)) != nil }
        }
        let gateway = HistoryPeerGateway(replica: replica, crypto: crypto, name: name, session: session, request: request, account: account)
        self.gateway = gateway; await gateway.start()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                try? await self.synchronize()
                await self.startMigration()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }
    public func stop() async {
        stopped = true; ticker?.cancel(); ticker = nil; migration?.cancel(); migration = nil
        syncing?.cancel(); syncing = nil
        let prior = channels; channels.removeAll()
        for channel in prior.values { await channel.stop() }
        session.invalidateAndCancel(); await gateway?.stop(); gateway = nil; await replica.stop()
    }
    private static func validName(_ value: String) -> Bool {
        value.count == 32 && value.hasPrefix("history-") && value.dropFirst(8).allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }
    private struct Directory: Decodable { struct Peer: Decodable { var name: String; var hint: String }; var online: [String]; var history_peers: [Peer]? }
    private func discover() async {
        guard Date().timeIntervalSince(discoveredAt) >= 15, !stopped else { return }
        discoveredAt = Date()
        do {
            let value: Directory = try await http("/v1/relay/hosts")
            onlinePeers = Set(value.online.filter { $0 != name && Self.validName($0) })
            directorySucceededAt = Date()
            // Remember authenticated hints for a direct connection during a relay
            // outage. Missing hints from an old server still allow relay-only RPC.
            for entry in value.history_peers ?? [] where entry.name != name && Self.validName(entry.name) {
                if (try? crypto.advertisement(entry.hint, name: entry.name)) != nil { peers[entry.name] = entry.hint }
            }
            for peer in value.online where peer != name && Self.validName(peer) && peers[peer] == nil { peers[peer] = "" }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            try HistoryPeerJournal.writeIfChanged(try encoder.encode(peers), to: directory.appendingPathComponent("peer-directory.json"))
        } catch { }
        let retained = retainedPeers
        for peer in Array(channels.keys) where !retained.contains(peer) {
            let channel = channels.removeValue(forKey: peer)
            await channel?.stop()
        }
    }
    private var candidates: [String] {
        let names = Date().timeIntervalSince(directorySucceededAt) < 60 ? onlinePeers : Set(peers.keys)
        return Array(names.sorted().prefix(32))
    }
    private var retainedPeers: Set<String> {
        HistoryPeerRetention.peers(from: candidates)
    }
    private func connect(_ peer: String) async throws -> HistoryPeerConsumer {
        guard !stopped else { throw HistoryPeerError.closed }
        if let hint = peers[peer], let ad = try? crypto.advertisement(hint, name: peer) {
            for endpoint in ad.endpoints.filter(HistoryPeerTCP.validEndpoint) {
                guard !Task.isCancelled, !stopped else { throw HistoryPeerError.closed }
                let wire = HistoryPeerTCP(NWConnection(host: .init(endpoint.host), port: .init(rawValue: endpoint.port)!, using: .tcp))
                let client = HistoryPeerConsumer(wire: wire, crypto: crypto, name: peer)
                do {
                    try await historyPeerDeadline(1.5, wire: wire) { try await wire.start(); try await client.handshake() }
                    return client
                } catch { await wire.close() }
            }
        }
        let socket = session.webSocketTask(with: try request("/v1/relay/connect", [.init(name: "name", value: peer)]))
        let wire = HistoryPeerWebSocket(socket); let client = HistoryPeerConsumer(wire: wire, crypto: crypto, name: peer)
        socket.resume()
        do { try await historyPeerDeadline(8, wire: wire) { try await client.handshake() }; return client }
        catch { await wire.close(); throw error }
    }

    private func channel(_ peer: String) -> (HistoryPeerChannel, Bool) {
        let retaining = retainedPeers.contains(peer)
        guard retaining else { return (HistoryPeerChannel(), false) }
        if let channel = channels[peer] { return (channel, true) }
        let channel = HistoryPeerChannel(); channels[peer] = channel
        return (channel, true)
    }
    public func synchronize() async throws {
        guard !stopped else { throw HistoryPeerError.closed }
        if let syncing { return try await syncing.value }
        let task = Task { try await self.performSync() }; syncing = task
        defer { syncing = nil }
        try await task.value
    }
    private func performSync() async throws {
        let stamp = retentionStamp()
        if pruneSchedule.due(stamp: stamp) {
            _ = try await replica.pruneInactiveHistories()
            pruneSchedule.record(stamp: stamp)
        }
        _ = try await replica.publishPeerChanges(); await discover()
        for peer in candidates {
            guard !stopped, !Task.isCancelled else { throw HistoryPeerError.closed }
            do {
                let (channel, retaining) = channel(peer)
                let replica = replica
                let account = account
                try await channel.use(revision: peers[peer] ?? "", retaining: retaining, connect: { [weak self] in
                    guard let self else { throw HistoryPeerError.closed }
                    return try await self.connect(peer)
                }) { client in
                    if let account { try await client.exchangeAccount(account) }
                    var cursor = try await replica.peerCursor(name: peer)
                    var through: Int64?
                    repeat {
                        try Task.checkCancellation()
                        let response = try await client.request(op: "changes", cursor: cursor, through: through)
                        guard let page = response.page, page.cursor >= 0, page.through >= page.cursor,
                              page.items.count <= 64, cursor?.epoch != page.epoch || page.cursor >= cursor!.sequence,
                              !page.has_more || page.cursor > (cursor?.epoch == page.epoch ? cursor!.sequence : 0),
                              through == nil || page.epoch != cursor?.epoch || through == page.through else { throw HistoryPeerError.invalid }
                        var prior: Int64 = cursor?.epoch == page.epoch ? cursor!.sequence : 0
                        for item in page.items {
                            guard item.sequence > prior, item.sequence <= page.cursor else { throw HistoryPeerError.invalid }
                            try await replica.importPeerItem(item); prior = item.sequence
                        }
                        let receipt = HistoryPeerCursor(epoch: page.epoch, sequence: page.cursor)
                        try await replica.savePeerCursor(name: peer, cursor: receipt)
                        cursor = receipt; through = page.through
                        if !page.has_more { break }
                    } while true
                }
            } catch { /* An offline peer is not a deletion or a failed local save. */ }
        }
    }
    public func object(_ id: String) async throws -> Data? {
        guard !stopped, HistoryPeerJournal.valid(id) else { throw HistoryPeerError.invalid }
        await discover()
        for peer in candidates {
            guard !stopped, !Task.isCancelled else { throw HistoryPeerError.closed }
            do {
                let (channel, retaining) = channel(peer)
                let replica = replica
                let found = try await channel.use(revision: peers[peer] ?? "", retaining: retaining, connect: { [weak self] in
                    guard let self else { throw HistoryPeerError.closed }
                    return try await self.connect(peer)
                }) { client in
                    let response = try await client.request(op: "object", object: id)
                    if let encoded = response.object, let blob = Data(base64Encoded: encoded) {
                        try await replica.importPeerObject(id, blob: blob); return Optional(blob)
                    }
                    guard response.missing == true else { throw HistoryPeerError.invalid }
                    return Optional<Data>.none
                }
                if let found { return found }
            } catch { }
        }
        return nil
    }
    private func http<T: Decodable>(_ path: String, query: [URLQueryItem] = [], body: Data? = nil) async throws -> T {
        guard !stopped, !Task.isCancelled else { throw HistoryPeerError.closed }
        var value = try request(path, query)
        if let body { value.httpMethod = "POST"; value.httpBody = body; value.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: value)
        guard !stopped, !Task.isCancelled, let status = (response as? HTTPURLResponse)?.statusCode, status == 200,
              data.count <= 2 * 1024 * 1024 else { throw HistoryPeerError.unavailable }
        return try JSONDecoder().decode(T.self, from: data)
    }
    private func startMigration() {
        guard !stopped, !migrated, migration == nil else { return }
        migration = Task { [weak self] in
            do { try await self?.migrateCloud() } catch { }
            await self?.migrationFinished()
        }
    }
    private func migrationFinished() { migration = nil }

    private struct Manifest: Codable { var done: Bool; var root: String; var heads: Int; var items: Int; var objects: Int; var bytes: Int64 }
    private struct Row: Codable { var kind: String; var id: String; var head: String?; var version: Int?; var blob: String?; var bytes: Int? }
    private struct Rows: Decodable { var rows: [Row]; var cursor: String; var has_more: Bool }
    private struct Blob: Decodable { var blob: String? }
    private struct Done: Decodable { var done: Bool }
    private struct Receipt: Encodable { var manifest: Manifest; var rows: [Row] }
    func migrateCloud() async throws {
        let manifest: Manifest = try await http("/v3/history/migration")
        if manifest.done { migrated = true; return }
        guard HistoryPeerJournal.valid(manifest.root), manifest.heads >= 0, manifest.items >= 0,
              manifest.objects >= 0, manifest.bytes >= 0 else { throw HistoryPeerError.invalid }
        var rows: [Row] = []; var hash = SHA256(); var total: Int64 = 0
        for kind in ["head", "item", "object"] {
            var after = ""; var count = 0
            repeat {
                let page: Rows = try await http("/v3/history/migration/rows", query: [.init(name: "kind", value: kind), .init(name: "after", value: after)])
                guard page.rows.count <= 64 else { throw HistoryPeerError.invalid }
                var previous = after
                for row in page.rows {
                    guard row.kind == kind, HistoryPeerJournal.valid(row.id) else { throw HistoryPeerError.invalid }
                    let cursor: String; let line: String
                    switch kind {
                    case "head":
                        guard let blob = row.blob, let version = row.version, version >= 0 else { throw HistoryPeerError.invalid }
                        cursor = row.id
                        line = "H\t\(row.id)\t\(version)\t\(Self.hex(SHA256.hash(data: Data(blob.utf8))))\n"
                    case "item":
                        guard let head = row.head, HistoryPeerJournal.valid(head), row.blob != nil else { throw HistoryPeerError.invalid }
                        cursor = head + ":" + row.id; line = "I\t\(head)\t\(row.id)\n"
                    default:
                        guard let bytes = row.bytes, (28...256 * 1024 + 28).contains(bytes) else { throw HistoryPeerError.invalid }
                        cursor = row.id; line = "O\t\(row.id)\t\(bytes)\n"; total += Int64(bytes)
                        let blob: Data
                        if let local = try? await replica.peerObject(row.id), local.count == bytes { blob = local }
                        else {
                            let object: Blob = try await http("/v3/history/migration/objects/" + row.id)
                            guard let encoded = object.blob, let bytes = Data(base64Encoded: encoded) else { throw HistoryPeerError.invalid }
                            blob = bytes
                        }
                        guard blob.count == bytes else { throw HistoryPeerError.invalid }
                        try await replica.importPeerObject(row.id, blob: blob, archive: true)
                    }
                    guard cursor > previous else { throw HistoryPeerError.invalid }
                    previous = cursor; hash.update(data: Data(line.utf8)); rows.append(row); count += 1
                }
                guard page.cursor == previous, !page.has_more || page.cursor > after else { throw HistoryPeerError.invalid }
                after = page.cursor
                if !page.has_more { break }
            } while true
            guard count == (kind == "head" ? manifest.heads : kind == "item" ? manifest.items : manifest.objects) else { throw HistoryPeerError.invalid }
        }
        guard Self.hex(hash.finalize()) == manifest.root, total == manifest.bytes else { throw HistoryPeerError.invalid }
        // Bodies are durably archived before any indexes can prune their old refs.
        for row in rows where row.kind != "object" {
            guard let encoded = row.blob, let blob = Data(base64Encoded: encoded) else { throw HistoryPeerError.invalid }
            try await replica.validateCloudIndex(head: row.head ?? row.id, blob: blob, descriptor: row.kind == "item")
            if row.kind == "head" { try await replica.importCloudHead(head: row.id, version: row.version!, blob: blob) }
            else { try await replica.importPeerItem(.init(sequence: 0, head: row.head!, id: row.id, blob: encoded)) }
        }
        try await replica.writeCloudMigrationReceipt(root: manifest.root, data: JSONEncoder().encode(Receipt(manifest: manifest, rows: rows)))
        let body = try JSONSerialization.data(withJSONObject: ["root": manifest.root, "device": name])
        let done: Done = try await http("/v3/history/migration/complete", body: body)
        guard done.done else { throw HistoryPeerError.invalid }
        let stamp = retentionStamp()
        pruneSchedule.reset()
        _ = try await replica.pruneInactiveHistories()
        pruneSchedule.record(stamp: stamp)
        migrated = true; _ = try await replica.publishPeerChanges()
    }
    private static func hex<T: Sequence>(_ bytes: T) -> String where T.Element == UInt8 { bytes.map { String(format: "%02x", $0) }.joined() }
}

private final class HistoryPeerNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
