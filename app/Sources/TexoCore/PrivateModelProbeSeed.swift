import Foundation
import Darwin

/// Explicit opt-in probes call this before constructing the real WorkspaceModel.
/// Production stores and leases establish a complete private identity; no shared
/// Model, Keychain migration, raw business JSON write or existing-file reset.
public enum PrivateModelProbeSeed {
    private struct RootStamp:Equatable {
        let device:dev_t;let inode:ino_t
        init(_ root:String) throws {
            var value=stat();guard lstat(root,&value)==0,(value.st_mode&S_IFMT)==S_IFDIR,value.st_uid==getuid() else {throw CocoaError(.fileReadNoPermission)}
            device=value.st_dev;inode=value.st_ino
        }
    }
    public static func prepare(root:String,initial:Workspaces=Workspaces()) throws {
        let stamp=try RootStamp(root),lease=try WorkspaceCommandServer.OwnerLease(root:root)
        let vaultLease=try BrowserVaultOwnership.acquire(root:root,handoff:false)
        try withExtendedLifetime((lease,vaultLease)) {
            func current() throws {guard try RootStamp(root)==stamp else {throw CocoaError(.fileReadNoPermission)}}
            try current()
            let url=URL(fileURLWithPath:root).appendingPathComponent("workspaces.json")
            let sqliteURL=URL(fileURLWithPath:root).appendingPathComponent("workspaces.sqlite3")
            if FileManager.default.fileExists(atPath:url.path) {_ = try JSONDecoder().decode(Workspaces.self,from:Data(contentsOf:url))}
            else if FileManager.default.fileExists(atPath:sqliteURL.path) {guard WorkspacesStore.load(from:url) != nil else {throw CocoaError(.fileReadCorruptFile)}}
            else {guard WorkspacesStore.save(initial,to:url) else {throw CocoaError(.fileWriteUnknown)}}
            try current()
            _ = try SettingsTransactions.read(URL(fileURLWithPath:root).appendingPathComponent("settings.json"))
            try current()
            let key=FileVaultKey(root:root,allowLegacyMigration:false)
            guard key.vaultKey() != nil else {throw CocoaError(.fileReadNoPermission)}
            let vault=WebCredentialVault(url:URL(fileURLWithPath:root).appendingPathComponent("web-credentials.json"),keySource:key)
            guard vault.flushNow() else {throw CocoaError(.fileWriteUnknown)}
            try current()
        }
    }
    /// Standby may inspect an already established private identity, never seed it.
    public static func validateExisting(root:String) throws {
        _ = try RootStamp(root)
        let base=URL(fileURLWithPath:root)
        let workspacesSQLite=base.appendingPathComponent("workspaces.sqlite3")
        guard try Data(contentsOf:workspacesSQLite).prefix(16)==Data("SQLite format 3\0".utf8),
              WorkspacesStore.load(from:base.appendingPathComponent("workspaces.json")) != nil else {throw CocoaError(.fileReadCorruptFile)}
        let settings=try JSONSerialization.jsonObject(with:Data(contentsOf:base.appendingPathComponent("settings.json"))) as? [String:Any]
        guard settings?["_ctxSettingsTransactions"] != nil,
              try Data(contentsOf:base.appendingPathComponent("web-vault.key")).count == 32,
              try Data(contentsOf:base.appendingPathComponent("web-credentials.sqlite3")).prefix(16)==Data("SQLite format 3\0".utf8) else {throw CocoaError(.fileReadCorruptFile)}
    }
}
