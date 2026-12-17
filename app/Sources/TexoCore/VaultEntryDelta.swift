import CryptoKit
import Foundation

/// The existing encrypted container, without decrypting any record. Keeping the
/// complete local snapshot lets a delta reconstruct exactly what the server has,
/// before the normal plaintext merge decides which local edits must be uploaded.
struct VaultEntryContainer: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var id: String
        var box: String
    }
    var version: Int
    var cipher: String
    var kdf: String
    var entries: [Entry]

    init(version: Int, cipher: String, kdf: String, entries: [Entry]) {
        self.version = version; self.cipher = cipher; self.kdf = kdf; self.entries = entries
    }
    init(data: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: data)
        try validate()
    }

    func validate() throws {
        guard version == 1, cipher == "AES-256-GCM", kdf == "HKDF-SHA256",
              entries.count <= 50_000,
              Set(entries.map(\.id)).count == entries.count,
              entries.allSatisfy({ Data(base64Encoded: $0.id)?.count == 32
                  && (Data(base64Encoded: $0.box)?.count ?? 0) >= 28 }) else {
            throw SyncClient.Failure.malformedResponse
        }
    }

    var fingerprints: [String: String] {
        Dictionary(uniqueKeysWithValues: entries.map {
            ($0.id, SHA256.hash(data: Data($0.box.utf8)).map { String(format: "%02x", $0) }.joined())
        })
    }

    static func inventoryDigest(_ fingerprints: [String: String]) -> String {
        var hash = SHA256()
        for id in fingerprints.keys.sorted() {
            hash.update(data: Data("\(id):\(fingerprints[id]!)\n".utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func encoded() throws -> Data {
        var ordered = self
        ordered.entries.sort { $0.id < $1.id }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(ordered)
    }

    func applying(_ delta: Self, removed: [String]) throws -> Self {
        try delta.validate()
        guard version == delta.version, cipher == delta.cipher, kdf == delta.kdf,
              Set(removed).count == removed.count,
              removed.allSatisfy({ Data(base64Encoded: $0)?.count == 32 }),
              Set(removed).isDisjoint(with: delta.entries.map(\.id)) else {
            throw SyncClient.Failure.malformedResponse
        }
        var values = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        for id in removed { values.removeValue(forKey: id) }
        for entry in delta.entries { values[entry.id] = entry }
        var result = delta
        result.entries = values.values.sorted { $0.id < $1.id }
        return result
    }

    func patch(comparedTo baseline: [String: String], version: Int) -> [String: Any] {
        let hashes = fingerprints
        return ["base_version": version,
                "entries": entries.filter { baseline[$0.id] != hashes[$0.id] }.map { ["id": $0.id, "box": $0.box] },
                "removed": baseline.keys.filter { hashes[$0] == nil }.sorted()]
    }
}

struct VaultEntryDeltaResponse: Decodable {
    let version: Int
    let container: VaultEntryContainer
    let removed: [String]
    let wrapped_key: String
    let has_recovery: Bool
    var reset: Bool? = nil
    var inventory_digest: String? = nil
}
