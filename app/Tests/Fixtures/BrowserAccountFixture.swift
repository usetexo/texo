// Test-only executable, never an App target or renderer API. Uses the production
// socket, account service and real Vault with a new private file key. Its injected
// authentication is test evidence only, not real OS authentication evidence.
import AppKit
import TexoCore
import Foundation
import Darwin
@main struct BrowserAccountFixture {
    @MainActor final class State {var account="fixture-account-A";var cleanupFails=false;var authenticationCount=0}
    @MainActor static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited);umask(0o077)
        let root=Paths.root()
        guard root.contains("texo-browser-reliability-"),FileManager.default.fileExists(atPath:root+"/web-vault.key") else {throw CocoaError(.fileReadNoPermission)}
        let owner=try BrowserVaultOwnership.acquire(root:root,handoff:false),state=State()
        let accountLease=try WorkspaceCommandLease(root:root,name:"browser-account"),admission=try BrowserProfileJarAdmission(root:root)
        try admission.bindOwnerValidation {try accountLease.check();_ = owner}
        let vault=WebCredentialVault(url:URL(fileURLWithPath:root+"/web-credentials.json"),keySource:FileVaultKey(root:root,allowLegacyMigration:false))
        let service=try BrowserAccountService(vault:vault,root:root,authenticate:{_ in state.authenticationCount+=1;return true},cleanup:{_,current in guard current(),!state.cleanupFails else {throw CocoaError(.fileWriteUnknown)}},copy:{_ in},canDeleteProfile:true,profileAdmission:admission,accountScope:{state.account})
        let server=try WorkspaceCommandServer(root:root,name:"browser-account",ownerLease:accountLease) {data in
            let controlled:Data? = await MainActor.run {
                guard let c=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],let action=c["action"] as? String,action.hasPrefix("fixture_") else {return nil as Data?}
                func reply(_ success:Bool)->Data {try! JSONSerialization.data(withJSONObject:["fixture":success])}
                if action=="fixture_authentication_count" {return try! JSONSerialization.data(withJSONObject:["fixture":true,"count":state.authenticationCount])}
                if action=="fixture_account",let value=c["value"] as? String {state.account=value;service.invalidateAccountScope();return reply(true)}
                if action=="fixture_cleanup" {state.cleanupFails=c["fails"] as? Bool ?? false;return reply(true)}
                if action=="fixture_profile",let token=c["token"] as? String,let id=UUID(uuidString:token),let name=c["name"] as? String {vault.putProfile(.init(id:id,name:name));return reply(vault.flushNow())}
                if action=="fixture_sync",let token=c["token"] as? String,let id=UUID(uuidString:token),let name=c["name"] as? String {
                    let peer=WebCredentialVault(url:URL(fileURLWithPath:root+"/peer.json"),keySource:FileVaultKey(root:root,allowLegacyMigration:false),clock:{Date().timeIntervalSince1970+60})
                    peer.putProfile(.init(id:id,name:name));guard let container=peer.exportContainer() else {return reply(false)};let result=vault.merge(remoteContainer:container);return reply(result&&vault.flushNow())
                }
                return reply(false)
            }
            if let controlled {return controlled}
            return await service.handle(data)
        }
        Task.detached {_ = FileHandle.standardInput.readDataToEndOfFile();exit(0)}
        while true {try await Task.sleep(for:.seconds(60));_ = owner;_ = server}
    }
}
