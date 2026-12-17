import Foundation
import Testing
@testable import TexoCore

@Suite("账号虚拟网络", .serialized)
struct NetworkConfigurationTests {
    @Test("自动网络服务不能借用旧 socket、过期或未知协议的状态")
    func serviceHeartbeat() throws {
        let now = Date(timeIntervalSince1970: 1000)
        for (version, updated, expected) in [(1, 1000, true), (1, 971, true), (1, 970, false), (1, 1001, false), (2, 1000, false)] {
            let data = try JSONSerialization.data(withJSONObject: ["protocol":version, "updated_at":updated])
            #expect(NetworkConfiguration.currentServiceStatus(data: data, now: now) == expected)
        }
        #expect(!NetworkConfiguration.systemServiceReady(path: "/missing/texo-service.json", now: now))
    }
    @Test("凭据只在本机保存且重复同步不重写")
    func scopedCredentialLifecycle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-net-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let device = String(repeating: "a", count: 32)
        let config = NetworkConfiguration.Config(server: "https://sync.example/sync", token: "network-only", name: "mac-test", device: device, hostname: "texo-\(device)", generation: "generation")
        #expect(try NetworkConfiguration.write(config, root: root.path))
        #expect(NetworkConfiguration.load(root: root.path) == config)
        let path = root.appendingPathComponent("network.json")
        #expect((try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try !NetworkConfiguration.write(config, root: root.path))
        NetworkConfiguration.clear(root: root.path)
        #expect(NetworkConfiguration.load(root: root.path) == nil)
        #expect(NetworkConfiguration.status(root: root.path).phase == "SignedOut")
    }
    @Test("账号切换、过期和未来状态不能借用上一账号的虚拟 IP")
    func staleStatusDoesNotCrossAccounts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-net-state-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let device = String(repeating: "b", count: 32), now = Date(timeIntervalSince1970: 1000)
        let config = NetworkConfiguration.Config(server: "https://sync.example/sync", token: "scoped", name: "mac-test", device: device, hostname: "texo-\(device)", generation: "current")
        try NetworkConfiguration.write(config, root: root.path)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("network"), withIntermediateDirectories: true)
        func save(generation: String = "current", time: Int = 1000) throws {
            let body: [String: Any] = ["phase":"Running", "message":"已连接", "addresses":["100.64.0.1"], "device":device, "generation":generation, "updated_at":time]
            try JSONSerialization.data(withJSONObject: body).write(to: root.appendingPathComponent("network/status.json"))
        }
        try save(); #expect(NetworkConfiguration.status(root: root.path, now: now).addresses == ["100.64.0.1"])
        try save(generation: "previous-account"); #expect(NetworkConfiguration.status(root: root.path, now: now).phase == "Connecting")
        try save(time: 950); #expect(NetworkConfiguration.status(root: root.path, now: now).addresses.isEmpty)
        try save(time: 1001); #expect(NetworkConfiguration.status(root: root.path, now: now).addresses.isEmpty)
    }
    @Test("无效设备身份被拒绝且实例身份稳定")
    func invalidIdentityCannotBeSaved() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-net-invalid-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let invalid = NetworkConfiguration.Config(server: "https://sync.example/sync", token: "network", name: "mac-test", device: "malformed", hostname: "texo-malformed", generation: "hash")
        #expect(!NetworkConfiguration.valid(invalid))
        #expect(throws: Error.self) { try NetworkConfiguration.write(invalid, root: root.path) }
        #expect(NetworkConfiguration.instance(name: "mac-test").count == 32)
        #expect(NetworkConfiguration.instance(name: "mac-test") == NetworkConfiguration.instance(name: "mac-test"))
    }
    @Test("切换账号保留待撤销凭据，同设备刷新不撤销新凭据")
    func profileSwitchAndRetirement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-net-switch-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let a = String(repeating: "a", count: 32), b = String(repeating: "b", count: 32)
        var config = NetworkConfiguration.Config(server: "https://sync.example/sync", token: "first", name: "mac-test", device: a, hostname: "texo-\(a)", generation: "one")
        try NetworkConfiguration.write(config, root: root.path)
        config.token = "refreshed"; config.generation = "two"
        try NetworkConfiguration.write(config, root: root.path)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("network/revoke-\(a).json").path))
        config.device = b; config.hostname = "texo-\(b)"; config.token = "other-account"; config.generation = "three"
        try NetworkConfiguration.write(config, root: root.path)
        let pending = root.appendingPathComponent("network/revoke-\(a).json")
        let previous = try JSONDecoder().decode(NetworkConfiguration.Config.self, from: Data(contentsOf: pending))
        #expect(previous.token == "refreshed")
        #expect((try FileManager.default.attributesOfItem(atPath: pending.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        try NetworkConfiguration.retire(root: root.path)
        #expect(NetworkConfiguration.load(root: root.path) == nil)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("network/revoke-\(b).json").path))
        let marker = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("network/logout.json"))) as? [String: String]
        #expect(marker?["device"] == b)
        #expect(marker?["generation"] == "three")
        config.server = "http://public.example"; #expect(!NetworkConfiguration.valid(config))
        config.server = "https://user:password@sync.example"; #expect(!NetworkConfiguration.valid(config))
    }

}
