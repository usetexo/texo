import Foundation
import Testing
@testable import TexoCore

@Suite("Original profile observation", .serialized)
@MainActor struct ProfileObservationTests {
    private final class BindingState {
        var value:BrowserProfileCleanupBinding?
    }
    private final class Gate: @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var blocked = false, broken = false
        func waitEntered() -> Bool {entered.wait(timeout:.now()+5) == .success}
        func configure(blocked: Bool = false, broken: Bool = false) {lock.lock();self.blocked=blocked;self.broken=broken;lock.unlock()}
        func validate() throws {
            lock.lock();let wait=blocked,fail=broken;lock.unlock()
            if wait {entered.signal();release.wait()}
            if fail {throw CocoaError(.fileWriteUnknown)}
        }
    }
    private func scratch() throws -> URL {
        let root = URL(fileURLWithPath:NSTemporaryDirectory()).appendingPathComponent("texo-profile-observation-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        return root
    }
    @Test("original tombstone differs from missing; same-value ABA and peer adoption change opaque revision")
    func records() throws {
        let root=try scratch();defer{try? FileManager.default.removeItem(at:root)}
        let key=FixedVaultKey(),vault=WebCredentialVault(url:root.appendingPathComponent("a.json"),keySource:key,clock:{10})
        let profile=WebProfile(name:"Private identity"),missing=UUID().uuidString
        #expect(vault.readSnapshot.profileObservation(missing).state == .missing)
        #expect(vault.readSnapshot.profileObservation("").state == .unavailable)
        vault.putProfile(profile);let first=vault.readSnapshot.profileObservation(profile.token)
        #expect(first.state == .active);#expect(first.revision != nil)
        vault.putProfile(.init(id:profile.id,name:"B"));vault.putProfile(profile)
        #expect(vault.readSnapshot.profileObservation(profile.token).revision != first.revision)
        vault.removeProfile(id:profile.token);let deleted=vault.readSnapshot.profileObservation(profile.token)
        #expect(deleted.state == .deleted);#expect(vault.syncedProfiles().isEmpty)
        #expect(vault.readSnapshot.profileObservation(missing).state == .missing)
        let peer=WebCredentialVault(url:root.appendingPathComponent("b.json"),keySource:key,clock:{20})
        peer.putProfile(profile)
        #expect(vault.merge(remoteContainer:try #require(peer.exportContainer())))
        let adopted=vault.readSnapshot.profileObservation(profile.token)
        #expect(adopted.state == .active);#expect(adopted.revision != deleted.revision)
        let reopened=WebCredentialVault(url:root.appendingPathComponent("a.json"),keySource:key)
        #expect(reopened.readSnapshot.profileObservation(profile.token).state == .active)
        #expect(reopened.readSnapshot.profileObservation(profile.token).revision != adopted.revision)
    }
    @Test("accepted writer invalidates before slow persistence; reads do not take the writer lock; failed publish stays unavailable")
    func writerBoundary() async throws {
        let root=try scratch();defer{try? FileManager.default.removeItem(at:root)}
        let gate=Gate(),vault=WebCredentialVault(url:root.appendingPathComponent("vault.json"),keySource:FixedVaultKey(),validatePersistence:{try gate.validate()})
        let profile=WebProfile(name:"A");vault.putProfile(profile);#expect(vault.readSnapshot.profileObservation(profile.token).state == .active)
        gate.configure(blocked:true)
        let writer=Task.detached {vault.removeProfile(id:profile.token)}
        let entered=await Task.detached {gate.waitEntered()}.value
        #expect(entered)
        // If this read acquired persistenceLock it would deadlock: only this
        // actor can release the deliberately accepted writer below.
        let pending=vault.readSnapshot.profileObservation(profile.token)
        #expect(pending.state == .unavailable);#expect(pending.revision == nil)
        gate.configure();gate.release.signal();await writer.value
        #expect(vault.readSnapshot.profileObservation(profile.token).state == .deleted)
        gate.configure(broken:true);vault.putProfile(profile)
        #expect(vault.readSnapshot.profileObservation(profile.token).state == .unavailable)
        gate.configure();#expect(vault.flushNow())
        #expect(vault.readSnapshot.profileObservation(profile.token).state == .active)
    }
    @Test("profile_context is exact, read-only, default denied, and never grants a Desktop provider")
    func service() async throws {
        let root=try scratch();defer{try? FileManager.default.removeItem(at:root)}
        let vault=WebCredentialVault(url:root.appendingPathComponent("vault.json"),keySource:FixedVaultKey())
        let profile=WebProfile(name:"Private name must not be returned");vault.putProfile(profile)
        var authenticationCalls=0,cleanupCalls=0
        let binding=BindingState()
        let service=try BrowserAccountService(vault:vault,root:root.path,authenticate:{_ in authenticationCalls+=1;return false},cleanup:{_,_ in cleanupCalls+=1},copy:{_ in})
        func call(_ owner:BrowserAccountService,_ command:[String:Any]) async throws -> [String:Any] {
            try JSONSerialization.jsonObject(with:await owner.handle(JSONSerialization.data(withJSONObject:command))) as! [String:Any]
        }
        func request(_ owner:BrowserAccountService,_ token:String)->[String:Any] {
            ["action":"profile_context","authority":try! JSONSerialization.jsonObject(with:JSONEncoder().encode(owner.authority)),"base":try! JSONSerialization.jsonObject(with:JSONEncoder().encode(owner.base)),"profile":token]
        }
        let hello=try await call(service,["action":"hello"])
        #expect(hello["canDeleteProfile"] as? Bool == false)
        let before=try tree(root)
        for _ in 0..<12 {
            let response=try await call(service,request(service,profile.token)),record=try #require(response["profile"] as? [String:Any])
            #expect(record["state"] as? String == "active");#expect(record["revision"] as? String != nil)
            #expect(!String(decoding:try JSONSerialization.data(withJSONObject:response),as:UTF8.self).contains(profile.name))
            #expect((response["profileCleanup"] as? [String:Any])?["jarAdmissionProvider"] as? Bool == false)
        }
        #expect(try tree(root) == before);#expect(authenticationCalls == 0);#expect(cleanupCalls == 0)
        let old=request(service,profile.token);vault.removeProfile(id:profile.token)
        #expect(try await call(service,old)["outcome"] as? String == "rejected")
        let deleted=try await call(service,request(service,profile.token))
        #expect((deleted["profile"] as? [String:Any])?["state"] as? String == "deleted")
        let missing=try await call(service,request(service,UUID().uuidString))
        #expect((missing["profile"] as? [String:Any])?["state"] as? String == "missing")
        let dynamic=try BrowserAccountService(vault:vault,root:root.path,authenticate:{_ in false},cleanup:{_,_ in},copy:{_ in},canDeleteProfile:true,cleanupBinding:{binding.value},profileAdmission:try privateProfileAdmission(root:root.path),prepareCleanup:{_ in true})
        #expect(try await call(dynamic,["action":"hello"])["canDeleteProfile"] as? Bool == false)
        binding.value = .init(ownerEpoch:UUID().uuidString,ownerResource:"private-model-resource",mode:"gui")
        let bound=try await call(dynamic,["action":"hello"]),marker=try #require(bound["profileCleanup"] as? [String:Any])
        #expect(bound["canDeleteProfile"] as? Bool == true);#expect(marker["nativeCleanup"] as? Bool == true)
        #expect(marker["jarAdmissionProvider"] as? Bool == false);#expect(marker["canMainDeleteProfile"] as? Bool == false)
        binding.value=nil
        #expect(try await call(dynamic,["action":"hello"])["canDeleteProfile"] as? Bool == false)
    }
    private func tree(_ root:URL) throws -> [String:Data] {
        var result:[String:Data]=[:]
        for case let file as URL in FileManager.default.enumerator(at:root,includingPropertiesForKeys:[.isRegularFileKey])! {
            if try file.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true {
                let stat=try FileManager.default.attributesOfItem(atPath:file.path)
                var value=try Data(contentsOf:file);value.append(Data(String(describing:stat[.modificationDate]).utf8))
                result[file.path]=value
            }
        }
        return result
    }
}
