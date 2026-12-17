import CryptoKit
import Darwin
import Foundation

/// The host receives a scoped token and one derived key, never the vault key.
public enum RelayConfiguration {
    public struct Host: Codable, Equatable, Sendable {
        public var server: String
        public var name: String
        public var token: String
        public var key: String
        public var generation: String?
    }

    public struct Access: Codable, Equatable, Sendable {
        public var server: String
        public var token: String
        public var keys: [String: String]
    }

    public static func channelKey(vaultKey: Data, name: String) -> Data {
        channelKey(vaultKey: SymmetricKey(data: vaultKey), name: name)
    }

    public static func channelKey(vaultKey: SymmetricKey, name: String) -> Data {
        let raw = vaultKey.withUnsafeBytes { Data($0) }
        let encoded: String = LayoutKernel.reduce("crypto_channel_key", [
            "vaultKey": raw.base64EncodedString(),
            "name": name,
        ])
        return Data(base64Encoded: encoded)!
    }

    public static func host(root: String = Paths.root()) -> Host? {
        let path = URL(fileURLWithPath: root).appendingPathComponent("relay.json")
        guard let bytes = try? Data(contentsOf: path) else { return nil }
        return try? JSONDecoder().decode(Host.self, from: bytes)
    }

    @discardableResult
    public static func write(host: Host, access: Access, root: String = Paths.root()) throws -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let directory = URL(fileURLWithPath: root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let a = try writeSecure(encoder.encode(access), to: directory.appendingPathComponent("relay-client.json"))
        let b = try writeSecure(encoder.encode(host), to: directory.appendingPathComponent("relay.json"))
        return a || b
    }

    public static func clear(root: String = Paths.root()) {
        for filename in ["relay.json", "relay-client.json"] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: root).appendingPathComponent(filename))
        }
    }

    private static func writeSecure(_ bytes: Data, to destination: URL) throws -> Bool {
        if (try? Data(contentsOf: destination)) == bytes {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            return false
        }
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".relay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temporary.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return true
    }
}
