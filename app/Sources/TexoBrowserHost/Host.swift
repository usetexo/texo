import AppKit
import TexoCore
import Darwin

/// Trusted account companion. No scene, UI window, picker, default App or broker.
/// Its caller owns the process; parent EOF shuts it down. A native UI takes over
/// only after flush + service shutdown + release of the account ownership lock.
@main struct TexoBrowserHost {
    @MainActor static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        umask(0o077)
        let root = Paths.root()
        let owner = try BrowserVaultOwnership.acquire(root:root,handoff:false)
        let vault = WebCredentialVault(url:URL(fileURLWithPath:root).appendingPathComponent("web-credentials.json"),keySource:FileVaultKey(root:root,allowLegacyMigration:false))
        let settings=AppSettingsStore.load()
        vault.seedProfiles(from:settings.webProfiles)
        let synchronization=BrowserAccountSync(vault:vault,root:root,server:settings.syncServerURL)
        vault.onChange={Task { @MainActor in synchronization.changed() }}
        synchronization.start()
        let service = try BrowserAccountService(vault:vault,root:root,authenticate:BrowserSystemAuthentication.ask,cleanup: { token,isCurrent in
            guard isCurrent() else {throw CocoaError(.fileReadUnknown)}
            guard UUID(uuidString:token) != nil else { throw CocoaError(.validationMissingMandatoryProperty) }
        },copy: { password in
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(password,forType:.string)
        },canDeleteProfile:false,accountScope:{settings.syncServer+"\n"+synchronization.accountScope},syncIssue:{synchronization.issue})
        let server = try WorkspaceCommandServer(root:root,name:"browser-account") { data in
            if (try? JSONSerialization.jsonObject(with:data) as? [String:String]) == ["action":"handoff"] {
                // The actor serializes this after any started mutation. Pending
                // receipts stay pending; do not fabricate their completion.
                let ok = await MainActor.run { vault.flushNow() }
                guard ok else { return Data("{\"outcome\":\"unknown\"}".utf8) }
                Task { try? await Task.sleep(for:.milliseconds(150)); exit(0) }
                return Data("{\"outcome\":\"released\"}".utf8)
            }
            return await service.handle(data)
        }
        // Parent death must not leave a hidden account writer behind.
        Task.detached {
            _ = FileHandle.standardInput.readDataToEndOfFile()
            exit(0)
        }
        withExtendedLifetime((owner,server)) { }
        // Keep strong owners across suspension and retain the main run loop for LA/WK.
        while true { try await Task.sleep(for:.seconds(60)); _ = owner; _ = server }
    }
}
