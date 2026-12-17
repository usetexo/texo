import Foundation
import Testing
@testable import TexoCore

@Suite("匿名产品统计")
struct TelemetryTests {
    func scratch() -> URL { URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("texo-telemetry-\(UUID())") }
    func client(_ file: URL) -> TelemetryClient {
        .init(file: file, endpoint: URL(string: "https://example.invalid/events")!, version: "abc123", os: "15.1.0", arch: "arm64")
    }
    func pending(_ file: URL) throws -> [TelemetryEvent] {
        try JSONDecoder().decode(TelemetryClient.Store.self, from: Data(contentsOf: file)).pending
    }
    @Test("默认不采集，启用只计一次启动，关闭会删掉队列")
    func consent() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("events.json"), c = client(file)
        await c.feature(.web)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        await c.setEnabled(true); await c.setEnabled(true)
        await c.active(seconds: 30); await c.active(seconds: 600)
        await c.feature(.web)
        let events = try pending(file)
        #expect(events.map(\.kind) == ["launch", "active", "feature"])
        #expect(events[1].active_seconds == 30)
        await c.setEnabled(false)
        await c.feature(.terminal)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
    @Test("重启保留安装标识、旧事件 ID，但新进程启动单独计数")
    func restart() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("events.json")
        await client(file).setEnabled(true)
        let first = try #require(pending(file).first)
        await client(file).setEnabled(true)
        let events = try pending(file)
        #expect(events.count == 2)
        #expect(events[0].id == first.id)
        #expect(events[1].install_id == first.install_id)
        #expect(events[1].session_id != first.session_id)
    }
    @Test("离线队列有界，保留启动记录")
    func bounded() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("events.json"), c = client(file)
        await c.setEnabled(true)
        for _ in 0..<510 { await c.active(seconds: 30) }
        let events = try pending(file)
        #expect(events.count == 500)
        #expect(events.first?.kind == "launch")
    }
    func crashData(bundle: String = "com.usetexo.app", signal: String = "SIGSEGV") throws -> Data {
        let header: [String: Any] = ["bug_type": "309", "bundleID": bundle, "incident_id": "11111111-1111-4111-8111-111111111111"]
        let body: [String: Any] = [
            "bundleInfo": ["CFBundleIdentifier": bundle, "CFBundleVersion": "old123"],
            "exception": ["type": "EXC_BAD_ACCESS", "signal": signal],
            "procPath": "/Users/secret/Texo.app", "asi": ["secret command and conversation"],
            "faultingThread": 0,
            "threads": [["frames": [["imageIndex": 0, "imageOffset": 100, "symbol": "private-symbol"]]]],
            "usedImages": [["uuid": "22222222-2222-4222-8222-222222222222", "path": "/Users/secret/library"]],
        ]
        return try JSONSerialization.data(withJSONObject: header) + Data([10]) + JSONSerialization.data(withJSONObject: body)
    }
    @Test("崩溃只提取允许字段，拒绝别的应用和强制结束")
    func crashPrivacy() throws {
        let parsed = try #require(TelemetryCrashParser.parse(crashData()))
        #expect(parsed.version == "old123")
        #expect(parsed.crash.frames.first?.offset == 100)
        let encoded = String(decoding: try JSONEncoder().encode(parsed.crash), as: UTF8.self)
        #expect(!encoded.contains("secret")); #expect(!encoded.contains("private-symbol"))
        #expect(TelemetryCrashParser.parse(try crashData(bundle: "other.app")) == nil)
        #expect(TelemetryCrashParser.parse(try crashData(signal: "SIGKILL")) == nil)
        #expect(TelemetryCrashParser.parse(Data("invalid".utf8)) == nil)
    }
    @Test("旧版设置没有统计开关时保持未同意")
    func settingsMigration() throws {
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(settings.telemetryEnabled == nil)
    }
}

private final class TelemetryTestProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var attempts: [Data] = []
    nonisolated(unsafe) static var status = 503
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&bytes, maxLength: bytes.count)
                if n <= 0 { break }
                body.append(contentsOf: bytes.prefix(n))
            }
        }
        Self.attempts.append(body)
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"accepted\":1}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("统计传输", .serialized)
struct TelemetryTransportTests {
    @Test("失败保留队列，成功重试使用同一个事件 ID，关闭后没有请求")
    func retry() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("texo-transport-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("events.json")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TelemetryTestProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = TelemetryClient(file: file, endpoint: URL(string: "https://example.invalid/events")!,
            version: "abc123", os: "15.1.0", arch: "arm64", session: session)
        TelemetryTestProtocol.attempts = []; TelemetryTestProtocol.status = 503
        await client.setEnabled(true); await client.flush()
        var stored = try JSONDecoder().decode(TelemetryClient.Store.self, from: Data(contentsOf: file))
        #expect(stored.pending.count == 1)
        TelemetryTestProtocol.status = 200
        await client.flush()
        stored = try JSONDecoder().decode(TelemetryClient.Store.self, from: Data(contentsOf: file))
        #expect(stored.pending.isEmpty)
        struct Batch: Decodable { var events: [TelemetryEvent] }
        let attempts = try TelemetryTestProtocol.attempts.map { try JSONDecoder().decode(Batch.self, from: $0) }
        #expect(attempts.count == 2)
        #expect(attempts[0].events[0].id == attempts[1].events[0].id)
        await client.setEnabled(false); await client.flush()
        #expect(TelemetryTestProtocol.attempts.count == 2)
    }
}
