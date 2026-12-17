import CryptoKit
import Foundation

/// Current encrypted account state. A missing key is never a deletion. A nil
/// value is an explicit retirement, authenticated by the account peer channel.
public protocol AccountPeerAccess: Sendable {
    func peerValues() async throws -> [String: String?]
    func mergePeerValue(key: String, box: String?) async throws
}

struct AccountPeerEntry: Codable, Equatable, Sendable {
    var key: String
    var digest: String
    var bytes: Int
    var retired: Bool
}
struct AccountPeerRequest: Codable, Sendable {
    var op: String
    var offset: Int = 0
    var entry: AccountPeerEntry?
    var data: String?
    var digest: String?
}
struct AccountPeerReply: Codable, Sendable {
    var digest: String?
    var entries: [AccountPeerEntry]?
    var total: Int?
    var data: String?
    var accepted: Bool?
}

/// The connection owns a fixed, bounded snapshot while paging/reading. No cloud
/// epoch or global cursor crosses this protocol. A compacted snapshot may omit
/// superseded OPs; absence never deletes another node's state.
actor AccountPeerSession {
    static let chunkSize = 128 * 1024
    static let maximumEntry = 64 * 1024 * 1024
    let access: any AccountPeerAccess
    private var values: [String: String?] = [:]
    private var entries: [AccountPeerEntry]?
    private var byKey: [String: AccountPeerEntry] = [:]
    private var root: String?
    private var incoming: (AccountPeerEntry, Data)?
    init(_ access: any AccountPeerAccess) { self.access = access }
    static func header(_ key: String, _ box: String?) throws -> AccountPeerEntry {
        guard Data(base64Encoded: key)?.count == 32 else { throw HistoryPeerError.invalid }
        if let box {
            guard box.utf8.count <= maximumEntry, let raw = Data(base64Encoded: box), raw.count >= 28 else { throw HistoryPeerError.invalid }
            return .init(key: key, digest: replicaHash(Data(box.utf8)), bytes: box.utf8.count, retired: false)
        }
        return .init(key: key, digest: replicaHash(Data(("retired\n" + key).utf8)), bytes: 0, retired: true)
    }
    static func inventory(_ values: [String: String?]) throws -> [AccountPeerEntry] {
        guard values.count <= 50_000 else { throw HistoryPeerError.invalid }
        var size = 0
        return try values.keys.sorted().map { key in
            let item = try header(key, values[key]!)
            size += item.bytes
            guard size <= maximumEntry else { throw HistoryPeerError.invalid }
            return item
        }
    }
    static func digest(_ entries: [AccountPeerEntry]) -> String {
        replicaHash(Data(entries.map { "\($0.key):\($0.digest)\n" }.joined().utf8))
    }
    func respond(_ request: AccountPeerRequest) async throws -> AccountPeerReply {
        guard request.offset >= 0 else { throw HistoryPeerError.invalid }
        switch request.op {
        case "finish":
            values = [:]; entries = nil; byKey = [:]; root = nil; incoming = nil
            return .init(accepted: true)
        case "manifest":
            if request.offset == 0 {
                let latest = try await access.peerValues()
                if entries == nil || latest != values {
                    values = latest
                    let inventory = try Self.inventory(values)
                    entries = inventory; root = Self.digest(inventory)
                    byKey = Dictionary(uniqueKeysWithValues: inventory.map { ($0.key, $0) })
                }
            }
            guard let entries, let root, request.offset <= entries.count else { throw HistoryPeerError.invalid }
            return .init(digest: root, entries: request.digest == root ? [] : Array(entries.dropFirst(request.offset).prefix(64)), total: entries.count)
        case "read":
            guard let entry = request.entry, byKey[entry.key] == entry,
                  let value = values[entry.key], let box = value, request.offset <= box.utf8.count else { throw HistoryPeerError.invalid }
            let bytes = Data(box.utf8)
            return .init(data: bytes.dropFirst(request.offset).prefix(Self.chunkSize).base64EncodedString())
        case "write":
            guard let entry = request.entry, entry.bytes >= 0, entry.bytes <= Self.maximumEntry else { throw HistoryPeerError.invalid }
            if entry.retired {
                guard request.offset == 0, entry == (try Self.header(entry.key, nil)), request.data == nil else { throw HistoryPeerError.invalid }
                try await access.mergePeerValue(key: entry.key, box: nil)
                return .init(accepted: true)
            }
            guard let encoded = request.data, encoded.utf8.count <= (Self.chunkSize + 2) / 3 * 4,
                  let chunk = Data(base64Encoded: encoded), !chunk.isEmpty, chunk.count <= Self.chunkSize else { throw HistoryPeerError.invalid }
            if request.offset == 0 { incoming = (entry, Data()) }
            guard var pending = incoming, pending.0 == entry, request.offset == pending.1.count,
                  pending.1.count + chunk.count <= entry.bytes else { throw HistoryPeerError.invalid }
            pending.1.append(chunk); incoming = pending
            if pending.1.count == entry.bytes {
                incoming = nil
                guard let box = String(data: pending.1, encoding: .utf8), try Self.header(entry.key, box) == entry else { throw HistoryPeerError.invalid }
                try await access.mergePeerValue(key: entry.key, box: box)
                return .init(accepted: true)
            }
            return .init(accepted: false)
        default: throw HistoryPeerError.invalid
        }
    }
}

extension HistoryPeerConsumer {
    /// Symmetric anti-entropy over one authenticated connection: a client behind
    /// NAT can both receive and supply data without accepting an inbound socket.
    func exchangeAccount(_ access: any AccountPeerAccess) async throws {
        guard supportsAccount else { return }
        let local = try await access.peerValues()
        let headers = try AccountPeerSession.inventory(local)
        let first = try await accountRequest(.init(op: "manifest", digest: AccountPeerSession.digest(headers)))
        if first.digest == AccountPeerSession.digest(headers) {
            _ = try await accountRequest(.init(op: "finish"))
            return
        }
        guard let total = first.total, (0...50_000).contains(total), let root = first.digest else { throw HistoryPeerError.invalid }
        var remote = first.entries ?? []
        guard remote.count <= 64 else { throw HistoryPeerError.invalid }
        while remote.count < total {
            let page = try await accountRequest(.init(op: "manifest", offset: remote.count))
            guard page.digest == root, page.total == total, let more = page.entries, !more.isEmpty, more.count <= 64 else { throw HistoryPeerError.invalid }
            remote += more
        }
        guard remote.count == total, remote.count <= 50_000,
              remote.map(\.key) == remote.map(\.key).sorted(), Set(remote.map(\.key)).count == remote.count,
              remote.allSatisfy({ $0.bytes >= 0 && $0.bytes <= AccountPeerSession.maximumEntry }),
              remote.reduce(Int64(0), { $0 + Int64($1.bytes) }) <= AccountPeerSession.maximumEntry,
              AccountPeerSession.digest(remote) == root else { throw HistoryPeerError.invalid }
        let own = Dictionary(uniqueKeysWithValues: headers.map { ($0.key, $0) })
        let other = Dictionary(uniqueKeysWithValues: remote.map { ($0.key, $0) })
        for entry in remote where own[entry.key]?.digest != entry.digest {
            if entry.retired {
                guard entry == (try AccountPeerSession.header(entry.key, nil)) else { throw HistoryPeerError.invalid }
                try await access.mergePeerValue(key: entry.key, box: nil)
            } else {
                var bytes = Data()
                while bytes.count < entry.bytes {
                    let reply = try await accountRequest(.init(op: "read", offset: bytes.count, entry: entry))
                    guard let encoded = reply.data, let chunk = Data(base64Encoded: encoded), !chunk.isEmpty,
                          chunk.count <= AccountPeerSession.chunkSize, bytes.count + chunk.count <= entry.bytes else { throw HistoryPeerError.invalid }
                    bytes.append(chunk)
                }
                guard let box = String(data: bytes, encoding: .utf8), try AccountPeerSession.header(entry.key, box) == entry else { throw HistoryPeerError.invalid }
                try await access.mergePeerValue(key: entry.key, box: box)
            }
        }
        for entry in headers where other[entry.key]?.digest != entry.digest && other[entry.key]?.retired != true {
            if entry.retired {
                guard try await accountRequest(.init(op: "write", entry: entry)).accepted == true else { throw HistoryPeerError.invalid }
            } else {
                let data = Data(local[entry.key]!!.utf8)
                var offset = 0
                while offset < data.count {
                    let chunk = data.dropFirst(offset).prefix(AccountPeerSession.chunkSize)
                    let reply = try await accountRequest(.init(op: "write", offset: offset, entry: entry, data: chunk.base64EncodedString()))
                    offset += chunk.count
                    guard reply.accepted == (offset == data.count) else { throw HistoryPeerError.invalid }
                }
            }
        }
        _ = try await accountRequest(.init(op: "finish"))
    }
}

final class VaultAccountPeerAccess: AccountPeerAccess, @unchecked Sendable {
    private let vault: WebCredentialVault
    private let journal: VaultReplicaJournal
    private let accountKey: SymmetricKey?
    init(vault: WebCredentialVault, journal: VaultReplicaJournal) {
        self.vault = vault; self.journal = journal; accountKey = vault.currentKey
    }
    func peerValues() async throws -> [String: String?] { try vault.peerValues(expected: journal, accountKey: accountKey) }
    func mergePeerValue(key: String, box: String?) async throws {
        try vault.mergePeerValue(key: key, box: box, expected: journal, accountKey: accountKey)
    }
}
