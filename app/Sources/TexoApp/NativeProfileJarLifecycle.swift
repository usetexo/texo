import TexoCore
import Foundation

/// All Native pane engines and WK keepers share the very same journal as the
/// account service. A private pre-start probe may be the first caller; ordinary
/// GUI/headless startup restores this before its Model is constructed.
@MainActor enum NativeProfileJarLifecycle {
    private static var root:String?
    private static var admission:BrowserProfileJarAdmission?
    private struct SensitiveIO {let profile:String;let client:AnyObject}
    private static var sensitive:[UUID:SensitiveIO]=[:]
    static func prepare(root requested:String) throws -> BrowserProfileJarAdmission {
        try BrowserVaultOwnership.checkPaths(root:requested,children:[])
        let canonical=URL(fileURLWithPath:requested).resolvingSymlinksInPath().path
        if let admission {
            guard root==canonical,admission.allowsJar(nil) else {throw CocoaError(.fileLocking)}
            return admission
        }
        let value=try BrowserProfileJarAdmission(root:canonical)
        root=canonical;admission=value;return value
    }
    static func permits(_ profile:String?) -> Bool {
        guard let value=try? prepare(root:Paths.root()) else {return false}
        return value.allowsJar(profile)
    }
    static func beginSensitiveIO(profile:String?,client:AnyObject) -> UUID? {
        guard permits(profile) else {return nil}
        let id=UUID();sensitive[id]=SensitiveIO(profile:profile?.lowercased() ?? "",client:client);return id
    }
    static func finishSensitiveIO(_ id:UUID) {sensitive.removeValue(forKey:id)}
    static func hasSensitiveIO(profile:String) -> Bool {sensitive.values.contains {$0.profile==profile.lowercased()}}
}
