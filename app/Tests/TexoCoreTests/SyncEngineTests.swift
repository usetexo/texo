import CryptoKit
import Foundation
import Testing
@testable import TexoCore

@Suite("同步引擎：变更与游标", .serialized)
struct SyncEngineTests {
    @Test("订阅确认只写绑定的账号，旧决定不能覆盖撤回")
    func subscriptionAutomation() async throws {
        let w = try ReplicaWorld(boundAccount: true)
        defer { w.close() }
        let email = "test@example.test"
        await #expect(throws: SyncEngine.Failure.notLoggedIn) {
            try await w.engine.subscriptionAutomation(for: "other@example.test", changing: nil)
        }
        #expect(w.server.requests.isEmpty)
        let off = try await w.engine.subscriptionAutomation(for: email, changing: nil)
        #expect(!off.accepted && off.revision == 0)
        let on = try await w.engine.subscriptionAutomation(for: email, changing: off)
        #expect(on.accepted && on.revision == 1)
        let revoked = try await w.engine.subscriptionAutomation(for: email, changing: on)
        #expect(!revoked.accepted && revoked.revision == 2)
        await #expect(throws: (any Error).self) {
            try await w.engine.subscriptionAutomation(for: email, changing: off)
        }
    }

    @Test("空设备只引导一次，空转不再传索引或密文，本地修改只上传一个条目")
    func bootstrapIdleAndSmallWrites() async throws {
        let w=try ReplicaWorld();defer {w.close()}
        let site=WebCredentialKey(profile:nil,scheme:"https",host:"fixture.example",port:443,realm:"test")
        let source=WebCredentialVault(url:w.root.appendingPathComponent("source.json"),keySource:w.key)
        let fields=Dictionary(uniqueKeysWithValues:(0..<2000).map {(WorkspaceSyncProjection.key(["session","host/s\($0)","note"]),Data("\"fixture\"".utf8))})
        try source.collectWorkspaceOperations(local:.init(fields:fields),writer:"host")
        source.save(.init(user:"test",password:"initial"),for:site)
        w.server.adopt(try #require(source.exportContainer()))
        try await w.engine.sync()
        #expect(w.vault.credential(for:site)?.password == "initial")
        try await w.engine.sync() // receive the one-time encoding migration's own event
        w.server.clearRequests()
        try await w.engine.sync()
        #expect(w.server.requests.map(\.path) == ["/sync/v2/replica/state","/sync/v2/replica/changes"])
        #expect(w.server.requests[0].responseBytes < 300)
        w.server.clearRequests()
        w.vault.save(.init(user:"test",password:"changed"),for:site)
        try await w.engine.sync()
        let pushes=w.server.requests.filter {$0.path.hasSuffix("/push")}
        #expect(pushes.count == 1 && pushes[0].requestBytes < 2000)
        #expect(w.vault.replica?.pending.isEmpty == true)
    }
    @Test("非空旧缓存升级只发指纹，匹配的条目不重传")
    func migrationUsesOnlyFingerprintDifference() async throws {
        let w=try ReplicaWorld();defer {w.close()}
        w.vault.updateRemote(name:"fixture") {$0.host="fixture"}
        w.server.adopt(try #require(w.vault.exportContainer()))
        // A new journal is initialized by the engine, before any network request.
        try await w.engine.sync()
        #expect(w.server.requests.map(\.path) == ["/sync/v2/replica/state","/sync/v2/replica/reconcile","/sync/v2/replica/changes"])
        #expect(w.vault.replica?.pending.isEmpty == true)
    }
    @Test("旧服务不回退整包，未确认变更跨重启保留")
    func oldServiceRetainsQueue() async throws {
        let w=try ReplicaWorld();defer {w.close()}
        w.vault.updateRemote(name:"offline") {$0.host="fixture"}
        w.server.unavailable=true
        await #expect(throws:(any Error).self) {try await w.engine.sync()}
        let ids=w.vault.replica!.pending.map(\.id)
        #expect(!ids.isEmpty)
        #expect(w.server.requests.allSatisfy {$0.path.contains("/v2/")})
        let vault=WebCredentialVault(url:w.root.appendingPathComponent("vault.json"),keySource:w.key)
        let engine=SyncEngine(vault:vault,client:SyncClient(baseURL:w.base,session:w.session),stateURL:w.root.appendingPathComponent("account.json"))
        #expect(vault.replica!.pending.map(\.id) == ids)
        w.server.unavailable=false
        try await engine.sync()
        #expect(vault.replica!.pending.isEmpty)
    }
    @Test("响应丢失重发相同事件，写回执不越过并发读游标")
    func lostReceiptIsIdempotent() async throws {
        let w=try ReplicaWorld();defer {w.close()}
        try await w.engine.sync()
        w.vault.updateRemote(name:"offline") {$0.host="fixture"}
        let id=w.vault.replica!.pending.first!.id
        let cursor=w.vault.replica!.cursor
        w.server.loseReceipt=true
        await #expect(throws:(any Error).self) {try await w.engine.sync()}
        #expect(w.vault.replica!.cursor == cursor)
        #expect(w.vault.replica!.pending.first!.id == id)
        try await w.engine.sync()
        #expect(w.vault.replica!.pending.isEmpty)
        #expect(w.server.receipts.filter {$0==id}.count == 2)
    }
}

private struct ReplicaWorld {
    let root:URL;let server=ReplicaStub();let key=FixedVaultKey()
    let vault:WebCredentialVault;let engine:SyncEngine;let session:URLSession;let base:URL
    init(boundAccount: Bool = false) throws {
        root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        var account: [String: Any] = ["email":"test@example.test","token":"fixture","version":0]
        if boundAccount { account["server"] = "https://\(server.host)/sync" }
        try JSONSerialization.data(withJSONObject: account).write(to:root.appendingPathComponent("account.json"))
        vault=WebCredentialVault(url:root.appendingPathComponent("vault.json"),keySource:key)
        let config=URLSessionConfiguration.ephemeral;config.protocolClasses=[ReplicaStubProtocol.self]
        session=URLSession(configuration:config);base=URL(string:"https://\(server.host)/sync")!
        engine=SyncEngine(vault:vault,client:SyncClient(baseURL:base,session:session),stateURL:root.appendingPathComponent("account.json"))
    }
    func close() {session.invalidateAndCancel();try? FileManager.default.removeItem(at:root)}
}
private final class ReplicaStub: @unchecked Sendable {
    var consentRevision = 0
    struct Seen {let path:String;let requestBytes:Int;let responseBytes:Int}
    nonisolated(unsafe) static var registry:[String:ReplicaStub]=[:]
    static let registryLock=NSLock()
    let host="replica-\(UUID().uuidString.lowercased()).example"
    private let lock=NSLock()
    private var cursor:Int64=0
    private var values:[String:[ReplicaHead]]=[:]
    private var seen=Set<String>()
    var receipts:[String]=[];var requests:[Seen]=[];var unavailable=false;var loseReceipt=false
    init() {Self.registryLock.lock();Self.registry[host]=self;Self.registryLock.unlock()}
    static func lookup(_ host:String)->ReplicaStub? {registryLock.lock();defer {registryLock.unlock()};return registry[host]}
    func clearRequests() {lock.lock();requests=[];lock.unlock()}
    func adopt(_ data:Data) {
        lock.lock();defer {lock.unlock()}
        let container=try! VaultEntryContainer(data:data)
        for entry in container.entries {
            let event=ReplicaMutation(key:entry.id,box:entry.box,parents:[])
            values[entry.id]=[.init(id:event.id,box:event.box,retired:false)];seen.insert(event.id);cursor+=1
        }
    }
    func respond(_ request:URLRequest)->(Int,Data) {
        lock.lock();defer {lock.unlock()}
        let body:Data
        if let bytes=request.httpBody {body=bytes}
        else if let stream=request.httpBodyStream {
            stream.open();defer {stream.close()};var data=Data();var buffer=[UInt8](repeating:0,count:8192)
            while stream.hasBytesAvailable {let n=stream.read(&buffer,maxLength:buffer.count);if n<=0 {break};data.append(buffer,count:n)};body=data
        } else {body=Data()}
        let path=request.url!.path;let sent=(try? JSONSerialization.jsonObject(with:body)) as? [String:Any] ?? [:]
        func reply(_ status:Int,_ object:[String:Any])->(Int,Data) {
            let bytes=try! JSONSerialization.data(withJSONObject:object)
            requests.append(.init(path:path,requestBytes:body.count,responseBytes:bytes.count));return(status,bytes)
        }
        func page(_ keys:[String])->[String:Any] {
            let records=keys.map {key in ["id":key,"heads":values[key,default:[]].map {["id":$0.id,"box":$0.box,"retired":$0.retired] as [String:Any]}] as [String:Any]}
            return ["cursor":cursor,"upper":cursor,"has_more":false,"records":records,"wrapped_key":"AA==","has_recovery":false]
        }
        if path == "/sync/v1/agent/subscription-automation" {
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture" else {return reply(401, [:])}
            if request.httpMethod == "PUT" {
                guard sent["revision"] as? Int == consentRevision else {return reply(412, [:])}
                guard sent["accepted"] as? Bool == consentRevision.isMultiple(of: 2) else {return reply(400, [:])}
                consentRevision += 1
            }
            return reply(200, ["accepted": !consentRevision.isMultiple(of: 2), "revision": consentRevision])
        }
        if unavailable {return reply(404,["error":"upgrade required"])}
        if path.hasSuffix("/state") {return reply(200,["epoch":1])}
        if path.hasSuffix("/changes") {
            let after=URLComponents(url:request.url!,resolvingAgainstBaseURL:false)!.queryItems!.first {$0.name=="after"}!.value.flatMap(Int64.init)!
            return reply(200,page(after==cursor ? []:values.keys.sorted()))
        }
        if path.hasSuffix("/keys") {return reply(200,page(sent["keys"] as! [String]))}
        if path.hasSuffix("/reconcile") {
            let hashes=sent["fingerprints"] as! [String:String]
            let changed=values.keys.filter {key in values[key]!.count != 1 || hashes[key].map {ReplicaMutation.id(key:key,boxHash:$0)} != values[key]![0].id}
            return reply(200,["cursor":cursor,"changed":changed,"missing":hashes.keys.filter {values[$0]==nil}])
        }
        if path.hasSuffix("/push") {
            let events=try! JSONDecoder().decode([ReplicaMutation].self,from:JSONSerialization.data(withJSONObject:sent["mutations"]!))
            for event in events {
                receipts.append(event.id)
                if seen.insert(event.id).inserted {
                    values[event.key,default:[]].removeAll {event.parents.contains($0.id)}
                    values[event.key,default:[]].append(.init(id:event.id,box:event.box,retired:event.retired));cursor+=1
                }
            }
            if loseReceipt {loseReceipt=false;return reply(500,["error":"lost receipt"])}
            return reply(200,["acked":events.map(\.id)])
        }
        return reply(500,["error":"unexpected endpoint"])
    }
}
private final class ReplicaStubProtocol:URLProtocol,@unchecked Sendable {
    override class func canInit(with request:URLRequest)->Bool {request.url?.host.flatMap {ReplicaStub.lookup($0)} != nil}
    override class func canonicalRequest(for request:URLRequest)->URLRequest {request}
    override func startLoading() {
        let (status,data)=ReplicaStub.lookup(request.url!.host!)!.respond(request)
        let response=HTTPURLResponse(url:request.url!,statusCode:status,httpVersion:"HTTP/1.1",headerFields:["Content-Type":"application/json"])!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed);client?.urlProtocol(self,didLoad:data);client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
