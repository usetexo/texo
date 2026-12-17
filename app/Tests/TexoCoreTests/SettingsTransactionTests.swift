import Foundation
import Testing
@testable import TexoCore

struct SettingsTransactionTests {
    private func scratch() throws -> URL {let p=FileManager.default.temporaryDirectory.appendingPathComponent("texo-settings-transaction-"+UUID().uuidString);try FileManager.default.createDirectory(at:p,withIntermediateDirectories:true);return p.appendingPathComponent("settings.json")}
    @Test func staleNativeSaveCannotOverwriteWebOrABA() throws {
        let url=try scratch();defer{try? FileManager.default.removeItem(at:url.deletingLastPathComponent())}
        let a=try SettingsTransactions.read(url)
        let stale=try SettingsTransactions.intent(patch:["homePage":"old"],base:a.authority,id:"old")
        var latest=a
        for value in ["A","B","A","A"] {latest=try SettingsTransactions.execute(SettingsTransactions.intent(patch:["homePage":value],base:latest.authority),url:url)}
        #expect(throws:(any Error).self){try SettingsTransactions.execute(stale,url:url)}
        #expect(try SettingsTransactions.read(url).settings.homePage=="A")
        #expect(try SettingsTransactions.read(url).authority.generation==5)
    }
    @Test func duplicateIdentityHasOneReceiptAndDifferentPatchCannotReuseIt() throws {
        let url=try scratch();defer{try? FileManager.default.removeItem(at:url.deletingLastPathComponent())};let initial=try SettingsTransactions.read(url)
        let i=try SettingsTransactions.intent(patch:["homePage":"A"],base:initial.authority,id:"request")
        let saved=try SettingsTransactions.execute(i,url:url),again=try SettingsTransactions.execute(i,url:url)
        #expect(saved.authority==again.authority)
        let changed=try SettingsTransactions.intent(patch:["homePage":"B"],base:initial.authority,id:"request")
        #expect(throws:(any Error).self){try SettingsTransactions.execute(changed,url:url)}
        #expect(try SettingsTransactions.read(url).settings.homePage=="A")
    }
    @Test func nativeStoreKeepsUnknownFieldsAndDoesNotResetCorruptReceipts() throws {
        let url=try scratch();defer{try? FileManager.default.removeItem(at:url.deletingLastPathComponent())}
        try Data(#"{"futureKey":[1,2],"homePage":"A"}"#.utf8).write(to:url)
        var value=AppSettingsStore.load(from:url);value.homePage="B";AppSettingsStore.save(value,to:url)
        let root=try JSONSerialization.jsonObject(with:Data(contentsOf:url)) as! [String:Any]
        #expect(root["futureKey"] as? [Int]==[1,2]);#expect(try SettingsTransactions.read(url).settings.homePage=="B")
        try Data().write(to:url);#expect(throws:(any Error).self){try SettingsTransactions.read(url)}
        AppSettingsStore.save(value,to:url);#expect(try Data(contentsOf:url).isEmpty)
    }
    @Test func futureBaseConflictAndInvalidMetadataStayFailClosed() throws {
        let url=try scratch();defer{try? FileManager.default.removeItem(at:url.deletingLastPathComponent())}
        let first=try SettingsTransactions.read(url),future=SettingsAuthority(resource:first.authority.resource,generation:50)
        let intent=try SettingsTransactions.intent(patch:["homePage":"unsafe"],base:future,id:"future")
        #expect(throws:(any Error).self){try SettingsTransactions.execute(intent,url:url)}
        #expect(try SettingsTransactions.receipt(intent,url:url)=="conflict")
        #expect(try SettingsTransactions.read(url).authority.generation==1)
        var root=try JSONSerialization.jsonObject(with:Data(contentsOf:url)) as! [String:Any]
        var meta=root["_ctxSettingsTransactions"] as! [String:Any];meta["version"]=true;root["_ctxSettingsTransactions"]=meta
        let damaged=try JSONSerialization.data(withJSONObject:root);try damaged.write(to:url)
        #expect(throws:(any Error).self){try SettingsTransactions.read(url)}
        #expect(try Data(contentsOf:url)==damaged)
    }
    @Test func nativeQueueKeepsRapidEditsOrdered() async throws {
        let url=try scratch();defer{try? FileManager.default.removeItem(at:url.deletingLastPathComponent())}
        let initial=try SettingsTransactions.read(url).settings;var a=initial;a.homePage="A";var b=a;b.homePage="B";var c=b;c.homePage="A"
        let writer=SettingsPersistence(url:url)
        await withCheckedContinuation { continuation in
            writer.enqueue(before:initial,after:a){_,e in #expect(e==nil)}
            writer.enqueue(before:a,after:b){_,e in #expect(e==nil)}
            writer.enqueue(before:b,after:c){_,e in #expect(e==nil);continuation.resume()}
        }
        let final=try SettingsTransactions.read(url);#expect(final.settings.homePage=="A");#expect(final.authority.generation==3)
    }
    @Test func failedNativeHeadDoesNotAutomaticallyOvertakeExternalChange() async throws {
        let url=try scratch();defer{try? FileManager.default.removeItem(at:url.deletingLastPathComponent())}
        let initial=try SettingsTransactions.read(url);var changed=initial.settings;changed.homePage="A"
        _ = try SettingsTransactions.execute(SettingsTransactions.intent(patch:["homePage":"external"],base:initial.authority),url:url)
        let writer=SettingsPersistence(url:url)
        await withCheckedContinuation {c in writer.enqueue(before:initial.settings,after:changed){_,e in #expect(e != nil);c.resume()}}
        var later=changed;later.homePage="B";writer.enqueue(before:changed,after:later){_,_ in Issue.record("failed queue must stay blocked")}
        #expect(SettingsPersistence.waitForPendingIO(timeout:2));#expect(try SettingsTransactions.read(url).settings.homePage=="external")
    }
    @Test func nativeFenceRetainsIdentityAndRefusesLateExecution() throws {
        let url=try scratch();defer{try? FileManager.default.removeItem(at:url.deletingLastPathComponent())}
        let first=try SettingsTransactions.read(url),intent=try SettingsTransactions.intent(patch:["homePage":"late"],base:first.authority,id:"held")
        let fenced=try SettingsTransactions.fence(intent,url:url),bytes=try Data(contentsOf:url)
        #expect(fenced.receiptOutcome=="fenced");#expect(fenced.settings.homePage==first.settings.homePage)
        #expect(try SettingsTransactions.fence(intent,url:url).authority==fenced.authority);#expect(try Data(contentsOf:url)==bytes)
        let replacement=try SettingsTransactions.execute(SettingsTransactions.intent(patch:["homePage":"opposite"],base:fenced.authority),url:url)
        #expect(throws:(any Error).self){try SettingsTransactions.execute(intent,url:url)}
        #expect(try SettingsTransactions.receipt(intent,url:url)=="fenced");#expect(try SettingsTransactions.read(url).authority==replacement.authority)
        let changed=try SettingsTransactions.intent(patch:["homePage":"other"],base:first.authority,id:"held")
        #expect(throws:(any Error).self){try SettingsTransactions.fence(changed,url:url)}
    }
    @Test func nativeFenceReturnsPriorAppliedAndConflictWithoutRewritingHistory() throws {
        let url=try scratch();defer{try? FileManager.default.removeItem(at:url.deletingLastPathComponent())}
        let first=try SettingsTransactions.read(url),a=try SettingsTransactions.intent(patch:["homePage":"A"],base:first.authority,id:"applied"),b=try SettingsTransactions.intent(patch:["homePage":"B"],base:first.authority,id:"conflict")
        let saved=try SettingsTransactions.execute(a,url:url)
        #expect(throws:(any Error).self){try SettingsTransactions.execute(b,url:url)}
        let bytes=try Data(contentsOf:url),applied=try SettingsTransactions.fence(a,url:url),conflict=try SettingsTransactions.fence(b,url:url)
        #expect(applied.receiptOutcome=="applied");#expect(applied.receiptGeneration==saved.receiptGeneration);#expect(conflict.receiptOutcome=="conflict");#expect(try Data(contentsOf:url)==bytes)
    }
    @Test func nativeFenceDoesNotInitializeMissingAuthority() throws {
        let url=try scratch();defer{try? FileManager.default.removeItem(at:url.deletingLastPathComponent())}
        let first=try SettingsTransactions.read(url),intent=try SettingsTransactions.intent(patch:["homePage":"A"],base:first.authority,id:"held")
        try FileManager.default.removeItem(at:url)
        #expect(throws:(any Error).self){try SettingsTransactions.fence(intent,url:url)}
        #expect(!FileManager.default.fileExists(atPath:url.path))
    }
    @Test func nativeQueueRecoversUnknownOnlyAfterExplicitDurableFence() async throws {
        let url=try scratch(),directory=url.deletingLastPathComponent(),fm=FileManager.default
        defer{try? fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:directory.path);try? fm.removeItem(at:directory)}
        let first=try SettingsTransactions.read(url);var draft=first.settings;draft.homePage="retained"
        let before=try Data(contentsOf:url),writer=SettingsPersistence(url:url)
        let (stream,continuation)=AsyncStream.makeStream(of:(SettingsSnapshot?,SettingsPersistence.SaveFailure?).self)
        var events=stream.makeAsyncIterator()
        try fm.setAttributes([.posixPermissions:0o500],ofItemAtPath:directory.path)
        writer.enqueue(before:first.settings,after:draft){s,e in continuation.yield((s,e))}
        let failed=await events.next()!;#expect(failed.1?.canFence==true)
        writer.fence();let failedFence=await events.next()!;#expect(failedFence.1?.canFence==true);#expect(try Data(contentsOf:url)==before)
        try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:directory.path)
        writer.fence();let sealed=await events.next()!;#expect(sealed.0==nil);#expect(sealed.1?.canFence==false)
        #expect(try SettingsTransactions.read(url).settings.homePage==first.settings.homePage)
        writer.reapply();let saved=await events.next()!;#expect(saved.1==nil);#expect(saved.0?.settings.homePage=="retained");#expect(saved.0?.authority.generation==first.authority.generation+2)
        continuation.finish()
    }

}

/// Explicit opt-in cross-process fixture, invoked by settings-transactions-core.mjs.
struct SettingsNativeInteropTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["TEXO_SETTINGS_INTEROP_HOME"] != nil))
    func nativeStoreWritesUseSharedGeneration() throws {
        let env=ProcessInfo.processInfo.environment,home=env["TEXO_SETTINGS_INTEROP_HOME"]!
        guard home.hasPrefix("/tmp/texo-settings-proof-") else{throw CocoaError(.fileReadNoPermission)}
        let root=URL(fileURLWithPath:home),url=root.appendingPathComponent("settings.json")
        let values=try JSONDecoder().decode([String].self,from:Data(env["TEXO_SETTINGS_INTEROP_VALUES"]!.utf8))
        var retained=AppSettingsStore.load(from:url)
        if env["TEXO_SETTINGS_INTEROP_WAIT"]=="1" {
            try Data("ready".utf8).write(to:root.appendingPathComponent("native-ready"))
            for _ in 0..<1000 {if FileManager.default.fileExists(atPath:root.appendingPathComponent("native-release").path){break};Thread.sleep(forTimeInterval:0.02)}
            #expect(FileManager.default.fileExists(atPath:root.appendingPathComponent("native-release").path))
        }
        for value in values {
            if env["TEXO_SETTINGS_INTEROP_WAIT"] != "1" {retained=AppSettingsStore.load(from:url)}
            retained.homePage=value;AppSettingsStore.save(retained,to:url)
        }
        let result=try SettingsTransactions.read(url)
        #expect(result.settings.homePage==env["TEXO_SETTINGS_INTEROP_EXPECT"])
        try JSONEncoder().encode(result.authority).write(to:root.appendingPathComponent("native-result.json"))
    }
}
