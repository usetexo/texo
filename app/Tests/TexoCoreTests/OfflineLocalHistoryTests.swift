import CryptoKit
import Foundation
import Testing
@testable import TexoCore

private actor OfflineHistoryRemote: AgentHistoryRemote {
    var calls=0
    func head(_ id: String) -> (Int,Data?) {calls+=1;return (0,nil)}
    func putHead(_ id: String, version: Int, blob: Data, objects: [String]) -> Int {calls+=1;return 1}
    func object(_ id: String) -> Data? {calls+=1;return nil}
    func putObject(_ id: String, blob: Data) {calls+=1}
    func synchronize() {calls+=1}
}
struct OfflineLocalHistoryTests {
    private func root() throws -> URL {
        let url=FileManager.default.temporaryDirectory.appendingPathComponent("offline-local-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true);return url
    }
    private func frame(_ seq: Int, before: Int? = nil, text: String = "fixture") throws -> Data {
        try JSONSerialization.data(withJSONObject:["type":"panel_snapshot","version":1,"epoch":"e","sequence":seq,
            "before":before as Any? ?? NSNull(),"events":[["type":"user_message","seq":seq,"text":text]],"state":[]])
    }
    private func files(_ root: URL) throws -> [String:Data] {
        var result: [String:Data]=[:]
        for case let file as URL in FileManager.default.enumerator(at:root,includingPropertiesForKeys:[.isRegularFileKey])! {
            if try file.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile==true {result[file.path]=try Data(contentsOf:file)}
        }
        return result
    }
    @Test func localLatestAndOlderPagesDoNotFetchOrWrite() async throws {
        let dir=try root();defer {try? FileManager.default.removeItem(at:dir)}
        let remote=OfflineHistoryRemote(),replica=AgentHistoryReplica(key:SymmetricKey(size:.bits256),directory:dir,account:"fixture",remote:remote)
        try await replica.record(identity:"host/id",envelope:frame(100))
        try await replica.record(identity:"host/id",envelope:frame(1000,before:900))
        let baseline=try files(dir)
        let latest=await replica.localPage(identity:"host/id")
        #expect(latest.state=="partial" && latest.page?.lower==900)
        let old=await replica.localPage(identity:"host/id",epoch:"e",before:900,sequence:1000,expectedRevision:latest.revision)
        #expect(old.state=="partial" && old.page?.lower==0 && old.gapUntil==900)
        #expect(await remote.calls==0)
        #expect(try files(dir)==baseline)
    }
    @Test func missingChunksArePartialAndCannotStartRemoteDownload() async throws {
        let dir=try root();defer {try? FileManager.default.removeItem(at:dir)}
        let remote=OfflineHistoryRemote(),replica=AgentHistoryReplica(key:SymmetricKey(size:.bits256),directory:dir,account:"fixture",remote:remote)
        try await replica.record(identity:"s",envelope:frame(10))
        for path in try files(dir).keys where path.hasSuffix(".chunk") {try FileManager.default.removeItem(atPath:path)}
        let page=await replica.localPage(identity:"s")
        #expect(page.state=="partial" && page.page==nil)
        #expect(await remote.calls==0)
    }
    @Test func corruptionMissingAndChangedCursorsStayDistinct() async throws {
        let dir=try root();defer {try? FileManager.default.removeItem(at:dir)}
        let replica=AgentHistoryReplica(key:SymmetricKey(size:.bits256),directory:dir,account:"fixture")
        #expect(await replica.localPage(identity:"absent").state=="missing")
        try await replica.record(identity:"s",envelope:frame(10))
        #expect(await replica.localPage(identity:"s",expectedRevision:"wrong").state=="changed")
        for path in try files(dir).keys where path.hasSuffix(".chunk") {try Data("broken".utf8).write(to:URL(fileURLWithPath:path))}
        #expect(await replica.localPage(identity:"s").state=="corrupt")
    }
    @Test func stoppedAndPrunedReplicasDoNotReadOldData() async throws {
        let dir=try root();defer {try? FileManager.default.removeItem(at:dir)}
        let key=SymmetricKey(size:.bits256),replica=AgentHistoryReplica(key:key,directory:dir,account:"fixture")
        try await replica.record(identity:"s",envelope:frame(10))
        await replica.stop()
        #expect(await replica.localPage(identity:"s").state=="unavailable")
        let pruned=AgentHistoryReplica(key:key,directory:dir,account:"fixture",retainsHistory:{_ in false})
        #expect(await pruned.localPage(identity:"s").state=="unavailable")
    }
    @Test func fileBudgetRejectsBeforeReadingAndSymlinksAreUnavailable() throws {
        let dir=try root();defer {try? FileManager.default.removeItem(at:dir)}
        let file=dir.appendingPathComponent("large"),link=dir.appendingPathComponent("link")
        try Data(repeating:1,count:128).write(to:file)
        #expect(throws:LocalHistoryFile.Failure.self) {try LocalHistoryFile.read(file,limit:127)}
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:file)
        #expect(throws:LocalHistoryFile.Failure.self) {try LocalHistoryFile.read(link,limit:1024)}
    }
    @Test func symlinkedCacheNamespaceIsUnavailableWithoutReadingOutsideIt() async throws {
        let dir=try root();defer {try? FileManager.default.removeItem(at:dir)}
        let original=dir.appendingPathComponent("original"),alias=dir.appendingPathComponent("alias")
        let key=SymmetricKey(size:.bits256),replica=AgentHistoryReplica(key:key,directory:original,account:"fixture")
        try await replica.record(identity:"s",envelope:frame(10))
        try FileManager.default.createSymbolicLink(at:alias,withDestinationURL:original)
        let linked=AgentHistoryReplica(key:key,directory:alias,account:"fixture")
        #expect(await linked.localPage(identity:"s").state=="unavailable")
    }
    @Test func olderOnlyLocalIndexIsPartialAndPreservesTheVerifiedOriginalPage() async throws {
        let dir=try root();defer {try? FileManager.default.removeItem(at:dir)}
        let replica=AgentHistoryReplica(key:SymmetricKey(size:.bits256),directory:dir,account:"fixture")
        let data=try JSONSerialization.data(withJSONObject:["type":"panel_history","version":1,"epoch":"e","sequence":100,
            "before":0,"events":[["type":"user_message","seq":10,"text":"original older page"]],"state":[]])
        try await replica.record(identity:"s",envelope:data,requestedBefore:50)
        #expect(try await replica.cachedLatest(identity:"s")==nil)
        let local=await replica.localPage(identity:"s")
        #expect(local.state=="partial" && local.page?.upper==50)
        #expect(local.page?.frames.first?.contains("original older page")==true)
    }
}
