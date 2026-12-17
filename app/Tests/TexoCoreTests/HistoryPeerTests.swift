import CryptoKit
import Foundation
import Network
import Testing
@testable import TexoCore

private actor PeerLink: HistoryPeerAccess {
    let source: AgentHistoryReplica
    let destination: AgentHistoryReplica
    var cursor: HistoryPeerCursor?
    var online = true
    var reads = 0
    init(source: AgentHistoryReplica, destination: AgentHistoryReplica) { self.source = source; self.destination = destination }
    func setOnline(_ value: Bool) { online = value }
    func synchronize() async throws {
        guard online else { throw HistoryPeerError.unavailable }
        let page = try await source.peerChanges(epoch: cursor?.epoch, after: cursor?.sequence ?? 0)
        for item in page.items { try await destination.importPeerItem(item) }
        cursor = .init(epoch: page.epoch, sequence: page.cursor)
    }
    func object(_ id: String) async throws -> Data? {
        guard online else { throw HistoryPeerError.unavailable }
        reads += 1; return try await source.peerObject(id)
    }
}

struct HistoryPeerTests {
    @Test func verifiedCloudMigrationAndCorruptionRefusal() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let address = env["TEXO_HISTORY_MIGRATION_SERVER"], let good = env["TEXO_HISTORY_MIGRATION_SWIFT_TOKEN"],
              let bad = env["TEXO_HISTORY_MIGRATION_BAD_TOKEN"], let path = env["TEXO_HISTORY_TEST_DIRECTORY"] else { return }
        let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: TestSources.root.appendingPathComponent("test-fixtures/agent-history-v1.json"))) as! [String:Any]
        let key = SymmetricKey(data: Data(base64Encoded: fixture["key"] as! String)!)
        let root = URL(fileURLWithPath: path).appendingPathComponent("migration-swift")
        let service = try PeerHistoryService(key: key,root: root,server: URL(string: address)!,token: good,email: "migration-swift@example.test",device: "migration-swift")
        let objects = fixture["objects"] as! [String:String]; let id = objects.keys.sorted().first!
        try await service.replica.importPeerObject(id,blob: Data(base64Encoded: objects[id]!)!)
        try await service.migrateCloud()
        #expect(try await service.replica.cachedLatest(identity: "host/session")?.sequence == 10000)
        try await service.migrateCloud() // already completed; no full download
        await service.stop()
        let offline = AgentHistoryReplica(key: key,directory: root,account: address + "\nmigration-swift@example.test")
        #expect(try await offline.cachedLatest(identity: "host/session")?.sequence == 10000)
        #expect(try await offline.page(identity: "host/session",epoch: "e",before: 101,sequence: 10000,refresh: false)?.sequence == 100)
        let corrupt = try PeerHistoryService(key: key,root: root.appendingPathComponent("bad"),server: URL(string: address)!,token: bad,email: "migration-bad@example.test",device: "migration-bad")
        await #expect(throws: (any Error).self) {try await corrupt.migrateCloud()}
        await corrupt.stop()
    }
    @Test func swiftKotlinLiveTransports() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let address = env["TEXO_HISTORY_TEST_SERVER"], let token = env["TEXO_HISTORY_TEST_TOKEN"],
              let rendezvous = env["TEXO_HISTORY_TEST_DIRECTORY"] else { return }
        let root = URL(fileURLWithPath: rendezvous); let key = SymmetricKey(data: Data(repeating: 42, count: 32))
        let server = URL(string: address)!; let email = "peer-integration@example.test"
        let service = try PeerHistoryService(key: key,root: root.appendingPathComponent("swift-a"),server: server,token: token,email: email,device: "swift-a")
        try await service.replica.record(identity: "integration/swift",envelope: frame(10,text: "Swift 正文 + tool output"))
        await service.start()
        try HistoryPeerJournal.write(Data(),to: root.appendingPathComponent("swift-ready"))
        do {
            for _ in 0..<120 {
                if FileManager.default.fileExists(atPath: root.appendingPathComponent("kotlin-ready").path) { break }
                try await Task.sleep(for: .seconds(1))
            }
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("kotlin-ready").path))
            // Independently exercise both physical TCP and forwarding WebSocket,
            // using the Kotlin provider's exact same encrypted RPC protocol.
            let crypto = HistoryPeerCrypto(vaultKey: key,account: try HistoryPeerCrypto.account(server: server,email: email))
            let peer = crypto.name(device: "kotlin-b")
            var req = URLRequest(url: server.appendingPathComponent("v1/relay/hosts")); req.setValue("Bearer " + token,forHTTPHeaderField: "Authorization")
            let (data,_) = try await URLSession.shared.data(for: req)
            let entries = (try JSONSerialization.jsonObject(with: data) as! [String:Any])["history_peers"] as! [[String:String]]
            let entry = try #require(entries.first { $0["name"] == peer })
            let ad = try crypto.advertisement(entry["hint"]!,name: peer)
            let endpoint = try #require(ad.endpoints.first)
            for direct in [true,false] {
                print("interop: transport \(direct ? "direct" : "relay") connecting")
                let wire: any HistoryPeerWire
                if direct {
                    let tcp = HistoryPeerTCP(NWConnection(host: .init("127.0.0.1"),port: .init(rawValue: endpoint.port)!,using: .tcp))
                    try await historyPeerDeadline(5,wire: tcp) {try await tcp.start()}; wire = tcp
                } else {
                    var parts = URLComponents(url: server.appendingPathComponent("v1/relay/connect"),resolvingAgainstBaseURL: false)!
                    parts.scheme = "ws"; parts.queryItems = [.init(name: "name",value: peer)]
                    var req = URLRequest(url: parts.url!); req.setValue("Bearer " + token,forHTTPHeaderField: "Authorization")
                    let ws = URLSession.shared.webSocketTask(with: req); wire = HistoryPeerWebSocket(ws); ws.resume()
                }
                let client = HistoryPeerConsumer(wire: wire,crypto: crypto,name: peer)
                do {
                    try await historyPeerDeadline(8,wire: wire) {try await client.handshake()}
                    print("interop: authenticated")
                    let page = try #require(try await client.request(op: "changes").page)
                    print("interop: catalog \(page.items.count)")
                    let receiver = AgentHistoryReplica(key: key,directory: root.appendingPathComponent(direct ? "direct" : "relay"),account: "test")
                    for item in page.items {
                        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: Data(base64Encoded: item.blob)!),using:
                            HKDF<SHA256>.deriveKey(inputKeyMaterial: key,salt: Data("coai-context/agent-history/v1".utf8),info: Data("entry".utf8),outputByteCount: 32),authenticating: Data(item.head.utf8))
                        let index = try JSONDecoder().decode(AgentHistoryReplica.Index.self,from: plain)
                        for id in Set(index.pages.flatMap(\.chunks)) {
                            let object = try #require(try await client.request(op: "object",object: id).object)
                            print("interop: object")
                            try await receiver.importPeerObject(id,blob: Data(base64Encoded: object)!)
                        }
                        try await receiver.importPeerItem(item)
                    }
                    #expect(try await receiver.cachedLatest(identity: "integration/kotlin")?.frames.first?.contains("Kotlin 正文") == true)
                    #expect(try await receiver.cachedLatest(identity: "integration/swift")?.sequence == 10)
                } catch {await client.close();throw error}
                await client.close()
            }
            // The original source is now gone. A new Swift client fills its
            // history from Kotlin's materialized cache, then reads it offline.
            await service.stop()
            print("interop: original offline; third client")
            let c = try PeerHistoryService(key: key,root: root.appendingPathComponent("swift-c"),server: server,token: token,email: email,device: "swift-c")
            await c.start()
            print("interop: third client started")
            _ = try await c.replica.refreshLatest(identity: "integration/swift")
            #expect(try await c.replica.cachedLatest(identity: "integration/swift")?.sequence == 10)
            await c.stop()
            let offline = AgentHistoryReplica(key: key,directory: root.appendingPathComponent("swift-c"),account: address + "\n" + email)
            #expect(try await offline.cachedLatest(identity: "integration/swift")?.sequence == 10)
            try HistoryPeerJournal.write(Data(),to: root.appendingPathComponent("swift-done"))
        } catch { await service.stop();try? HistoryPeerJournal.write(Data(),to: root.appendingPathComponent("swift-done"));throw error }
    }
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("peer-history-test-\(UUID())") }
    private func frame(_ sequence: Int, text: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": 1, "type": "panel_snapshot", "epoch": "e", "sequence": sequence,
            "before": NSNull(), "events": [["type": "user_message", "seq": sequence, "text": text]], "state": []])
    }
    @Test func incrementalPeerMergePreservesOfflineBodyAndCanServeAnotherDevice() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let key = SymmetricKey(size: .bits256)
        let a = AgentHistoryReplica(key: key, directory: root.appendingPathComponent("a"), account: "test")
        let bridge = HistoryPeerRemote()
        let b = AgentHistoryReplica(key: key, directory: root.appendingPathComponent("b"), account: "test", remote: bridge)
        let link = PeerLink(source: a, destination: b); await bridge.bind(link)
        try await a.record(identity: "host/s", envelope: frame(10, text: "first + tool output"))
        #expect(try await b.refreshLatest(identity: "host/s")?.sequence == 10)
        #expect(await link.reads == 1)
        let first = try await a.peerChanges(epoch: nil, after: 0)
        #expect(first.items.count == 1)
        #expect(try await a.peerChanges(epoch: first.epoch, after: first.cursor).items.isEmpty)
        try await b.publishPeerChanges()
        let echoed = try await b.peerChanges(epoch: nil, after: 0)
        #expect(echoed.items.first?.id == first.items.first?.id)
        try await a.record(identity: "host/s", envelope: frame(20, text: "new progress"))
        try await link.synchronize() // catalog received, body still absent
        await link.setOnline(false)
        await #expect(throws: (any Error).self) { try await b.refreshLatest(identity: "host/s") }
        #expect(try await b.cachedLatest(identity: "host/s")?.sequence == 10)
        let cBridge = HistoryPeerRemote()
        let c = AgentHistoryReplica(key: key, directory: root.appendingPathComponent("c"), account: "test", remote: cBridge)
        let secondLink = PeerLink(source: b, destination: c); await cBridge.bind(secondLink)
        #expect(try await c.refreshLatest(identity: "host/s")?.sequence == 10)
        await link.setOnline(true)
        #expect(try await b.refreshLatest(identity: "host/s")?.sequence == 20)
        await b.stop()
        let reopened = AgentHistoryReplica(key: key, directory: root.appendingPathComponent("b"), account: "test")
        #expect(try await reopened.cachedLatest(identity: "host/s")?.sequence == 20)
        let second = try await reopened.peerChanges(epoch: echoed.epoch, after: echoed.cursor)
        #expect(second.epoch == echoed.epoch && second.cursor > echoed.cursor && second.items.count == 1)
    }
    @Test func challengeSequenceAccountAndCiphertextAreAuthenticated() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let key = SymmetricKey(size: .bits256), crypto = HistoryPeerCrypto(vaultKey: SymmetricKey(data: Data(repeating: 7, count: 32)), account: "https://sync.example\na@example.test")
        let name = crypto.name(device: "install-a")
        let replica = AgentHistoryReplica(key: key, directory: root, account: "test")
        let provider = HistoryPeerProviderSession(replica: replica, crypto: crypto, name: name)
        let hello = try crypto.open(HistoryPeerHello.self, data: await provider.hello(), name: name, domain: "hello")
        let request = HistoryPeerRequest(challenge: hello.challenge, sequence: 1, op: "changes", after: 0)
        let bytes = try crypto.seal(request, name: name, domain: "request")
        let response = try crypto.open(HistoryPeerResponse.self, data: await provider.receive(bytes), name: name, domain: "response")
        #expect(response.sequence == 1 && response.page?.items.isEmpty == true)
        await #expect(throws: (any Error).self) { try await provider.receive(bytes) }
        let another = HistoryPeerProviderSession(replica: replica, crypto: crypto, name: name)
        await #expect(throws: (any Error).self) { try await another.receive(bytes) }
        let other = HistoryPeerCrypto(vaultKey: SymmetricKey(data: Data(repeating: 7, count: 32)), account: "https://sync.example\nb@example.test")
        #expect(throws: (any Error).self) { try other.open(HistoryPeerRequest.self, data: bytes, name: name, domain: "request") }
        #expect(throws: (any Error).self) { try crypto.open(HistoryPeerRequest.self, data: bytes, name: name, domain: "response") }
    }
    @Test func journalRestartsAndTornAppendNeverAdvancesAcknowledgedCursor() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let a = try HistoryPeerJournal(directory: root)
        let record = HistoryPeerJournal.Record(sequence: 0, head: String(repeating: "a", count: 64), id: String(repeating: "b", count: 64), name: String(repeating: "c", count: 64))
        try a.update(head: record.head, desired: [record])
        let file = root.appendingPathComponent("peer-events.jsonl")
        let handle = try FileHandle(forWritingTo: file); try handle.seekToEnd(); try handle.write(contentsOf: Data("{\"version\":".utf8)); try handle.close()
        let b = try HistoryPeerJournal(directory: root)
        #expect(b.epoch == a.epoch && b.sequence == 1 && b.records(after: 0, through: 1).count == 1)
        #expect(try b.update(head: record.head, desired: [record]) == false)
        try b.update(head: record.head, desired: [])
        let c = try HistoryPeerJournal(directory: root)
        #expect(c.sequence == 2 && c.records(after: 0, through: 2).isEmpty)
        try "bad\n".data(using: .utf8)!.write(to: file)
        #expect(throws: (any Error).self) { try HistoryPeerJournal(directory: root) }
    }
}
