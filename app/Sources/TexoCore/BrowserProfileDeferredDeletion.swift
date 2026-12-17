import Foundation

/// Bound to the Model's original already-owned clients and Native instances.
/// The closures must validate that original ownership before and after awaits.
/// No connection, alternate account or Native backend-clear claim is created.
public struct BrowserProfileDeferredParticipant {
    public struct Source {
        public let route:String
        public let snapshot:BrowserProfileReferenceSnapshot
        public init(route:String,snapshot:BrowserProfileReferenceSnapshot) {self.route=route;self.snapshot=snapshot}
    }
    public let snapshot:@MainActor () async throws -> [Source]
    public let transact:@MainActor (String,BrowserProfileReferenceIntent,Bool) async throws -> BrowserProfileReferenceReceipt
    public let retire:@MainActor () async throws -> Void
    public init(snapshot:@escaping @MainActor () async throws -> [Source],
                transact:@escaping @MainActor (String,BrowserProfileReferenceIntent,Bool) async throws -> BrowserProfileReferenceReceipt,
                retire:@escaping @MainActor () async throws -> Void) {
        self.snapshot=snapshot;self.transact=transact;self.retire=retire
    }
}

/// Stored only in the original Book. A successful definition mutation never
/// moves the raw Native fence to acknowledged, including after Desktop ACK.
struct BrowserProfileDeferredDeletion:Codable,Equatable {
    let version:Int
    let scope:BrowserProfileReferenceScope
    var definitionSaved=false
    var desktopAcknowledgementJSON:String?
    init(scope:BrowserProfileReferenceScope) {version=1;self.scope=scope}
    var valid:Bool {version==1 && scope.valid && (desktopAcknowledgementJSON == nil || definitionSaved)}
}
