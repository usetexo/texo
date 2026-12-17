import CryptoKit
import Foundation
import Testing
@testable import TexoCore

private final class CapacityProbeState: @unchecked Sendable {
    static let shared = CapacityProbeState()
    private let lock = NSLock()
    private var mode = "full"
    private var requests: [URLRequest] = []
    func configure(_ mode: String) { lock.lock(); defer {lock.unlock()}; self.mode = mode; requests = [] }
    func snapshot() -> [URLRequest] { lock.lock(); defer {lock.unlock()}; return requests }
    func respond(_ request: URLRequest) -> (Int, Data) {
        lock.lock(); defer {lock.unlock()}; requests.append(request)
        let path = request.url!.path
        if path.hasSuffix("/status") {
            if mode == "old" { return (404, Data(#"{"error":"not found"}"#.utf8)) }
            return (200, Data((mode == "exists" ? #"{"exists":true,"can_upload":true}"# : #"{"exists":false,"can_upload":false}"#).utf8))
        }
        if request.httpMethod == "PUT", path.contains("/items/") {
            return (200, try! JSONSerialization.data(withJSONObject: ["acked":request.url!.lastPathComponent]))
        }
        return (500, Data(#"{"error":"unexpected body upload"}"#.utf8))
    }
}
private final class CapacityProbeProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (code, data) = CapacityProbeState.shared.respond(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Type":"application/json"])!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:data);client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
@Suite(.serialized) struct HistoryCapacityClientTests {
    private func client() -> SyncClient {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [CapacityProbeProtocol.self]
        return SyncClient(baseURL: URL(string:"https://fixture.test/sync")!,session:URLSession(configuration:config))
    }
    @Test func fullQuotaUsesOnlyASmallAuthenticatedProbeAndKeepsTheOutbox() async throws {
        CapacityProbeState.shared.configure("full")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("capacity-http-\(UUID())")
        defer {try? FileManager.default.removeItem(at:dir)}
        let replica = AgentHistoryReplica(key:SymmetricKey(size:.bits256),directory:dir,account:"test",remote:SyncAgentHistoryRemote(client:client(),token:"fixture"))
        let frame = try JSONSerialization.data(withJSONObject:["version":1,"type":"panel_snapshot","epoch":"e","sequence":1,"before":NSNull(),"state":[],"events":[["type":"user_message","seq":1,"text":String(repeating:"x",count:400_000)]]])
        try await replica.record(identity:"s",envelope:frame)
        for _ in 0..<10 {try? await replica.flushPending()}
        let requests = CapacityProbeState.shared.snapshot()
        #expect(requests.count == 1)
        #expect(requests.first?.httpMethod == "GET" && requests.first?.httpBody == nil)
        #expect(requests.first?.value(forHTTPHeaderField:"Authorization") == "Bearer fixture")
        #expect(requests.first?.url?.path.hasPrefix("/sync/v1/history/objects/") == true)
        #expect(try await replica.cachedLatest(identity:"s")?.sequence == 1)
    }
    @Test func anOlderServiceUsesTheExistingObjectProtocol() async throws {
        CapacityProbeState.shared.configure("old")
        #expect(try await !client().prepareHistoryObject(token:"fixture",id:String(repeating:"a",count:64),bytes:64))
        #expect(CapacityProbeState.shared.snapshot().count == 1)
    }
}
