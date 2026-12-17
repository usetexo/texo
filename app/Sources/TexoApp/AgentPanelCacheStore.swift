import TexoCore
import CryptoKit
import Foundation

/// Cache I/O and retention policy are independent of presentation and connection lifetimes.
protocol AgentPanelCaching: Sendable {
    func load<Value: Decodable & Sendable>(identity: String, as: Value.Type) async -> Value?
    func save<Value: Encodable & Sendable>(_ value: Value, identity: String)
}

struct AgentPanelCacheStore: AgentPanelCaching {
    let directory: URL
    init(directory: URL = URL(fileURLWithPath: Paths.root()).appendingPathComponent("panel-cache")) {
        self.directory = directory
    }
    private static let queue = DispatchQueue(label: "ctx.panel-cache", qos: .utility)

    func url(identity: String) -> URL {
        let key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(key).json")
    }
    func load<Value: Decodable & Sendable>(identity: String, as: Value.Type) async -> Value? {
        let file = url(identity: identity)
        return await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: file) else { return nil }
            return try? JSONDecoder().decode(Value.self, from: data)
        }.value
    }
    func save<Value: Encodable & Sendable>(_ value: Value, identity: String) {
        let file = url(identity: identity)
        Self.queue.async {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(value)
                guard data.count <= 4 * 1024 * 1024 else { return }
                try data.write(to: file, options: .atomic)
                let files = try FileManager.default.contentsOfDirectory(at: directory,
                    includingPropertiesForKeys: [.contentModificationDateKey])
                if files.count > 100 {
                    let ordered = files.sorted {
                        ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) >
                        ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                    }
                    for old in ordered.dropFirst(100) { try? FileManager.default.removeItem(at: old) }
                }
            } catch { /* Cache failure does not disconnect a session. */ }
        }
    }
}
