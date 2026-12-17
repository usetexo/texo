import CryptoKit
import Darwin
import Foundation

/// The account adapter supplies only a device-scoped network credential. The
/// system service owns WireGuard state; the vault key never enters that service.
public enum NetworkConfiguration {
    /// A root-owned, fresh service heartbeat distinguishes the automatic
    /// supervisor from an old daemon or a leftover Unix socket.
    public static func systemServiceReady(path: String = "/var/run/texo-network/service.json", now: Date = Date()) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.ownerAccountID] as? NSNumber)?.intValue == 0,
              let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue, mode & 0o022 == 0,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return false }
        return currentServiceStatus(data: data, now: now)
    }
    static func currentServiceStatus(data: Data, now: Date) -> Bool {
        struct Service: Decodable { var `protocol`: Int; var updated_at: UInt64 }
        guard let service = try? JSONDecoder().decode(Service.self, from: data) else { return false }
        return service.protocol == 1 && Double(service.updated_at) <= now.timeIntervalSince1970
            && now.timeIntervalSince1970 - Double(service.updated_at) < 30
    }
    public struct Config: Codable, Equatable, Sendable {
        public var server: String
        public var token: String
        public var name: String
        public var device: String
        public var hostname: String
        public var generation: String
    }
    public struct Status: Decodable, Equatable, Sendable {
        public var phase: String
        public var message: String
        public var addresses: [String]
        public var device: String
        public var generation: String
        public var updated_at: UInt64
        public static let signedOut = Self(phase: "SignedOut", message: "登录后自动加入账号虚拟网络", addresses: [], device: "", generation: "", updated_at: 0)
    }
    public static func load(root: String = Paths.root()) -> Config? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent("network.json")),
              let config = try? JSONDecoder().decode(Config.self, from: data), valid(config) else { return nil }
        return config
    }
    public static func valid(_ c: Config) -> Bool {
        guard let url = URLComponents(string: c.server), let host = url.host,
              url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              !c.name.isEmpty, c.name.utf8.count <= 63,
              c.name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 95, 46].contains($0) }) else { return false }
        return c.device.count == 32 && c.device.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && c.hostname == "texo-\(c.device)" && !c.token.isEmpty && !c.generation.isEmpty
    }
    public static func status(root: String = Paths.root(), now: Date = Date()) -> Status {
        guard let config = load(root: root) else { return .signedOut }
        let path = URL(fileURLWithPath: root).appendingPathComponent("network/status.json")
        if let bytes = try? Data(contentsOf: path), let status = try? JSONDecoder().decode(Status.self, from: bytes),
           status.device == config.device, status.generation == config.generation,
           Double(status.updated_at) <= now.timeIntervalSince1970, now.timeIntervalSince1970 - Double(status.updated_at) < 45 { return status }
        return .init(phase: "Connecting", message: "正在加入账号虚拟网络", addresses: [], device: config.device, generation: config.generation, updated_at: 0)
    }
    public static func instance(name: String) -> String {
        SHA256.hash(data: Data(name.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
    @discardableResult public static func write(_ config: Config, root: String = Paths.root()) throws -> Bool {
        guard valid(config) else { throw CocoaError(.fileReadCorruptFile) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(config), path = URL(fileURLWithPath: root).appendingPathComponent("network.json")
        if (try? Data(contentsOf: path)) == data { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path); return false }
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let previous = load(root: root), previous.server != config.server || previous.device != config.device {
            try queueRevocation(previous, root: root)
        }
        let temporary = path.deletingLastPathComponent().appendingPathComponent(".network-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]), rename(temporary.path, path.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        return true
    }
    public static func clear(root: String = Paths.root()) {
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: root).appendingPathComponent("network.json"))
    }
    /// Stop the old profile even when changing to a server with no saved login.
    /// The broker observes the removed configuration; revocation retries next run.
    public static func retire(root: String = Paths.root()) throws {
        if let previous = load(root: root) {
            try queueRevocation(previous, root: root)
            let marker = try JSONSerialization.data(withJSONObject: ["device": previous.device, "generation": previous.generation])
            try writePrivate(marker, to: URL(fileURLWithPath: root).appendingPathComponent("network/logout.json"))
        }
        clear(root: root)
    }
    private static func queueRevocation(_ config: Config, root: String) throws {
        try writePrivate(JSONEncoder().encode(config), to: URL(fileURLWithPath: root).appendingPathComponent("network/revoke-\(config.device).json"))
    }
    private static func writePrivate(_ data: Data, to path: URL) throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = path.deletingLastPathComponent().appendingPathComponent(".pending-\(UUID())")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]), rename(tmp.path, path.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}
