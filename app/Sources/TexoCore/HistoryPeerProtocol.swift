import CryptoKit
import Foundation

public enum HistoryPeerError: Error, Sendable { case invalid, unavailable, closed }

public struct HistoryPeerEndpoint: Codable, Equatable, Sendable {
    public var host: String
    public var port: UInt16
    public init(host: String, port: UInt16) { self.host = host; self.port = port }
}
public struct HistoryPeerAdvertisement: Codable, Sendable {
    public var version = 1
    public var epoch: String
    public var endpoints: [HistoryPeerEndpoint]
}
public struct HistoryPeerCursor: Codable, Equatable, Sendable {
    public var epoch: String
    public var sequence: Int64
}
public struct HistoryPeerItem: Codable, Sendable {
    public var sequence: Int64
    public var head: String
    public var id: String
    public var blob: String
}
public struct HistoryPeerPage: Codable, Sendable {
    public var epoch: String
    public var cursor: Int64
    public var through: Int64
    public var has_more: Bool
    public var items: [HistoryPeerItem]
}
struct HistoryPeerHello: Codable, Sendable {
    var version = 1
    var features: [String]?
    var challenge: String
    var epoch: String
}
struct HistoryPeerRequest: Codable, Sendable {
    var version = 1
    var challenge: String
    var sequence: Int64
    var op: String
    var after: Int64?
    var through: Int64?
    var epoch: String?
    var object: String?
    var account: AccountPeerRequest?
}
struct HistoryPeerResponse: Codable, Sendable {
    var version = 1
    var challenge: String
    var sequence: Int64
    var page: HistoryPeerPage?
    var object: String?
    var missing: Bool?
    var error: String?
    var account: AccountPeerReply?
}

/// Domain-separated authenticated messages. A fresh per-connection challenge
/// and increasing sequence prevent a relay from replaying another connection.
struct HistoryPeerCrypto: Sendable {
    static let maximumMessage = 768 * 1024
    let key: SymmetricKey
    init(vaultKey: SymmetricKey, account: String) {
        let raw = vaultKey.withUnsafeBytes { Data($0) }
        let derived: String = LayoutKernel.reduce("history_peer_key", [
            "vaultKey": raw.base64EncodedString(),
            "account": account,
        ])
        key = SymmetricKey(data: Data(base64Encoded: derived)!)
    }
    static func account(server: URL, email: String) throws -> String {
        do {
            return try LayoutKernel.call("history_peer_account", [
                "server": server.absoluteString,
                "email": email,
            ])
        } catch {
            throw HistoryPeerError.invalid
        }
    }
    func name(device: String) -> String {
        let raw = key.withUnsafeBytes { Data($0) }
        return LayoutKernel.reduce("history_peer_name", [
            "key": raw.base64EncodedString(),
            "device": device,
        ])
    }
    private func aad(_ name: String, _ domain: String) -> Data { Data("texo-history-peer/v1\n\(name)\n\(domain)".utf8) }
    func seal<T: Encodable>(_ value: T, name: String, domain: String) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let plain = try encoder.encode(value)
        guard plain.count + 28 <= Self.maximumMessage else { throw HistoryPeerError.invalid }
        return try AES.GCM.seal(plain, using: key, authenticating: aad(name, domain)).combined!
    }
    func open<T: Decodable>(_ type: T.Type, data: Data, name: String, domain: String) throws -> T {
        guard (28...Self.maximumMessage).contains(data.count) else { throw HistoryPeerError.invalid }
        return try JSONDecoder().decode(type, from: AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: aad(name, domain)))
    }
    func hint(_ value: HistoryPeerAdvertisement, name: String) throws -> String {
        try seal(value, name: name, domain: "advertisement").base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    func advertisement(_ hint: String, name: String) throws -> HistoryPeerAdvertisement {
        guard hint.utf8.count <= 4096 else { throw HistoryPeerError.invalid }
        var encoded = hint.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let bytes = Data(base64Encoded: encoded) else { throw HistoryPeerError.invalid }
        let value = try open(HistoryPeerAdvertisement.self, data: bytes, name: name, domain: "advertisement")
        guard value.version == 1, value.epoch.count == 32, value.epoch.allSatisfy(\.isHexDigit),
              value.endpoints.count <= 8, value.endpoints.allSatisfy(HistoryPeerTCP.validEndpoint) else { throw HistoryPeerError.invalid }
        return value
    }
}
