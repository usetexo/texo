import Foundation
import Testing
@testable import TexoCore

struct OfflineReconnectJournalTests {
    @Test func existingLayoutIdentityCannotInitializeOrAdoptAReplacement() throws {
        let dir=try root();defer {try? FileManager.default.removeItem(at:dir)}
        let journal=try LayoutTransactionJournal(root:dir.path)
        #expect(throws:(any Error).self) {try journal.existingIdentity(account:"fixture")}
        #expect(try FileManager.default.contentsOfDirectory(atPath:dir.path).isEmpty)
        let identity=try journal.identity(account:"fixture")
        #expect(try journal.existingIdentity(account:"fixture")==identity)
        let file=dir.appendingPathComponent("layout-operations/native/receipts.json")
        var data=try JSONSerialization.jsonObject(with:Data(contentsOf:file)) as! [String:Any]
        data["resource"]=UUID().uuidString.lowercased()
        try JSONSerialization.data(withJSONObject:data).write(to:file)
        #expect(throws:(any Error).self) {try journal.existingIdentity(account:"fixture")}
    }
    private func root() throws -> URL {
        let url=FileManager.default.temporaryDirectory.appendingPathComponent("offline-intent-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true);return url
    }
    private func intent(_ id: String = UUID().uuidString.lowercased(), config: String = "b") -> OfflineReconnectJournal.Intent {
        .init(requestID:id,nativeEpoch:UUID().uuidString,resource:"root",source:"source",window:"w",document:"d",workspace:"ws",
              nativeID:"remote/id",created:123,kind:"agent_stream",cacheRevision:UUID().uuidString,
              targetRevision:String(repeating:"a",count:64)+"/"+String(repeating:config,count:64),expires:Date().addingTimeInterval(120).timeIntervalSince1970)
    }
    @Test func readAndPreparingAStoreDoNotCreateAnyFiles() throws {
        let dir=try root();defer {try? FileManager.default.removeItem(at:dir)}
        let journal=try OfflineReconnectJournal(root:dir.path)
        #expect(try journal.read(UUID().uuidString)==nil)
        #expect(try !journal.hasUnknown(targetRevision:"a/b",source:"source"))
        #expect(try FileManager.default.contentsOfDirectory(atPath:dir.path).isEmpty)
    }
    @Test func durableAdmissionSurvivesRestartAndIsNeverReplaced() throws {
        let dir=try root();defer {try? FileManager.default.removeItem(at:dir)}
        let original=intent(),journal=try OfflineReconnectJournal(root:dir.path)
        #expect(try journal.begin(original).outcome=="unknown")
        let bytes=try Data(contentsOf:dir.appendingPathComponent("offline-operations/reconnect.json"))
        let reopened=try OfflineReconnectJournal(root:dir.path)
        #expect(try reopened.read(original.requestID)?.intent==original)
        #expect(try reopened.begin(original).outcome=="unknown")
        #expect(try Data(contentsOf:dir.appendingPathComponent("offline-operations/reconnect.json"))==bytes)
        #expect(throws:(any Error).self) {try reopened.begin(intent(original.requestID))}
    }
    @Test func unknownTargetCannotBeBypassedByNewUUIDOrConfigRevision() throws {
        let dir=try root();defer {try? FileManager.default.removeItem(at:dir)}
        let original=intent(),journal=try OfflineReconnectJournal(root:dir.path)
        _ = try journal.begin(original)
        #expect(try journal.hasUnknown(targetRevision:intent(config:"c").targetRevision,source:"source"))
        #expect(throws:(any Error).self) {try journal.begin(intent(config:"c"))}
        #expect(try journal.acknowledge(original).outcome=="acknowledged")
        #expect(try !journal.hasUnknown(targetRevision:original.targetRevision,source:"source"))
    }
    @Test func failedAdmissionLeavesNoKnownReceipt() throws {
        let dir=try root();defer {try? FileManager.default.removeItem(at:dir)}
        let original=intent(),journal=try OfflineReconnectJournal(root:dir.path,beforeSave:{throw CocoaError(.fileWriteUnknown)})
        #expect(throws:(any Error).self) {try journal.begin(original)}
        #expect(try journal.read(original.requestID)==nil)
    }
    @Test func parentDirectorySyncFailureCannotCompleteAdmissionOrReplaceUnknown() throws {
        let dir=try root();defer {try? FileManager.default.removeItem(at:dir)}
        var rootSyncs=0
        let journal=try OfflineReconnectJournal(root:dir.path,beforeRootSync:{rootSyncs+=1;throw CocoaError(.fileWriteUnknown)})
        let original=intent()
        #expect(throws:(any Error).self) {try journal.begin(original)}
        #expect(rootSyncs==1)
        // The file may be visible but admission was not returned to an IO
        // executor. Its original UUID remains unknown, never silently retried.
        #expect(try journal.read(original.requestID)?.outcome=="unknown")
        #expect(try journal.hasUnknown(targetRevision:original.targetRevision,source:original.source))
    }
    @Test func layoutParentSyncFailurePreventsFirstIdentityAndRejectsReplacedRootFD() throws {
        let dir=try root(),old=dir.appendingPathExtension("old")
        defer {try? FileManager.default.removeItem(at:dir);try? FileManager.default.removeItem(at:old)}
        var syncs=0
        let journal=try LayoutTransactionJournal(root:dir.path,beforeRootSync:{syncs+=1;throw CocoaError(.fileWriteUnknown)})
        #expect(throws:(any Error).self) {try journal.identity(account:"fixture")}
        #expect(syncs==1)
        let binding=try LayoutRootBinding(root:dir.path)
        try FileManager.default.moveItem(at:dir,to:old);try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        #expect(throws:(any Error).self) {try binding.synchronizeDirectories([])}
    }
    @Test func failedSettlementPreservesUnknownAndBlocksNewTargetIntent() throws {
        let dir=try root();defer {try? FileManager.default.removeItem(at:dir)}
        var writes=0
        let journal=try OfflineReconnectJournal(root:dir.path,beforeSave:{writes+=1;if writes==2 {throw CocoaError(.fileWriteUnknown)}})
        let original=intent();_ = try journal.begin(original)
        #expect(throws:(any Error).self) {try journal.acknowledge(original)}
        #expect(try journal.read(original.requestID)?.outcome=="unknown")
        #expect(try journal.hasUnknown(targetRevision:original.targetRevision,source:original.source))
        #expect(try OfflineReconnectJournal(root:dir.path).read(original.requestID)?.outcome=="unknown")
    }
    @Test func rootReplacementAndReceiptSymlinkAreRejected() throws {
        let dir=try root(),old=dir.appendingPathExtension("old")
        defer {try? FileManager.default.removeItem(at:dir);try? FileManager.default.removeItem(at:old)}
        let journal=try OfflineReconnectJournal(root:dir.path),original=intent()
        _ = try journal.begin(original)
        try FileManager.default.moveItem(at:dir,to:old)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        #expect(throws:(any Error).self) {try journal.read(original.requestID)}
        let fresh=try OfflineReconnectJournal(root:dir.path)
        try FileManager.default.createSymbolicLink(at:dir.appendingPathComponent("offline-operations"),withDestinationURL:old.appendingPathComponent("offline-operations"))
        #expect(throws:(any Error).self) {try fresh.read(original.requestID)}
    }
}
