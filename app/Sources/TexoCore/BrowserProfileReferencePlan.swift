import Foundation

/// Internal Native journal metadata, never a caller-supplied Main authorization.
struct BrowserProfileReferenceScope: Codable, Equatable, Sendable {
    let version: Int
    let requestID: String
    let generation: String
    let profile: String
    let authority: BrowserAuthority
    let base: BrowserBase
    let root: String
    let rootResource: String
    let owner: BrowserProfileCleanupBinding
    init(fence: BrowserProfileCleanupFence, intent: BrowserOperationIntent) throws {
        guard let owner=fence.originalOwner,owner.valid else {throw CocoaError(.fileReadCorruptFile)}
        version=1;requestID=fence.requestID;generation=fence.generation;profile=fence.profile
        authority=fence.authority;base=intent.base;root=fence.root;rootResource=fence.rootResource;self.owner=owner
    }
    var valid: Bool {
        version==1 && UUID(uuidString:requestID) != nil && UUID(uuidString:generation) != nil &&
        UUID(uuidString:profile)?.uuidString.lowercased()==profile && profile != "00000000-0000-0000-0000-000000000000" &&
        !authority.account.isEmpty && authority.resource==rootResource && !rootResource.isEmpty && root.hasPrefix("/") && owner.valid && UUID(uuidString:base.epoch) != nil && base.generation.utf8.count<128
    }
    func matches(_ fence: BrowserProfileCleanupFence) -> Bool {
        valid && requestID==fence.requestID && generation==fence.generation && profile==fence.profile &&
        authority==fence.authority && root==fence.root && rootResource==fence.rootResource && owner==fence.originalOwner
    }
}

struct BrowserProfileReferencePlan: Codable, Equatable, Sendable {
    struct Source {
        let route: String
        let snapshot: BrowserProfileReferenceSnapshot
    }
    struct Target: Codable, Equatable, Sendable {
        let route: String
        let intent: BrowserProfileReferenceIntent
    }
    let scope: BrowserProfileReferenceScope
    let sources: [String: String]
    let targets: [Target]
    static func sourceBindings(_ sources:[Source]) throws -> [String:String] {
        guard !sources.isEmpty,sources.count<=256 else {throw CocoaError(.fileReadCorruptFile)}
        var result:[String:String]=[:]
        for source in sources {
            guard !source.route.isEmpty,source.route.utf8.count<=2048,result[source.route]==nil,
                  !result.values.contains(source.snapshot.resource) else {throw CocoaError(.fileReadCorruptFile)}
            result[source.route]=source.snapshot.resource
        }
        return result
    }
    init(scope: BrowserProfileReferenceScope, sources: [Source], makeRequestID: () -> String = {UUID().uuidString}) throws {
        guard scope.valid else {throw CocoaError(.fileReadCorruptFile)}
        let bindings=try Self.sourceBindings(sources)
        var targets:[Target]=[]
        for source in sources {
            for session in source.snapshot.sessions where session.webProfile.flatMap(UUID.init(uuidString:))?.uuidString.lowercased()==scope.profile {
                let intent=try source.snapshot.clearIntent(sessionID:session.id,originalProfile:scope.profile,requestID:makeRequestID())
                targets.append(Target(route:source.route,intent:intent))
            }
        }
        self.scope=scope;self.sources=bindings;self.targets=targets
        guard valid else {throw CocoaError(.fileReadCorruptFile)}
    }
    var valid: Bool {
        guard scope.valid,!sources.isEmpty,sources.count<=256,targets.count<=10000,
              sources.keys.allSatisfy({!$0.isEmpty && $0.utf8.count<=2048}),
              sources.values.allSatisfy({!$0.isEmpty && $0.utf8.count<=160}),Set(sources.values).count==sources.count,
              Set(targets.map(\.intent.requestID)).count==targets.count else {return false}
        var identities=Set<[String]>()
        for target in targets {
            guard sources[target.route]==target.intent.resource,
                  identities.insert([target.intent.resource,target.intent.session]).inserted else {return false}
        }
        return true
    }
}

/// Progress belongs to the original Book, not another receipt store. Source
/// receipts attest only metadata; nativeCleanupStarted is separately persisted
/// before any Native cleanup callback can be entered.
struct BrowserProfileReferenceProgress: Codable, Equatable {
    let plan: BrowserProfileReferencePlan
    var submitted: [String: Bool] = [:]
    var receipts: [String: BrowserProfileReferenceReceipt] = [:]
    var nativeCleanupStarted = false
    var allSaved: Bool {plan.targets.allSatisfy{receipts[$0.intent.requestID]?.outcome == .saved}}
    var valid: Bool {
        let ids=Set(plan.targets.map(\.intent.requestID))
        guard plan.valid,Set(submitted.keys).isSubset(of:ids),submitted.values.allSatisfy({$0}),Set(receipts.keys).isSubset(of:ids),!nativeCleanupStarted || allSaved else {return false}
        for target in plan.targets {
            if let receipt=receipts[target.intent.requestID] {
                guard receipt.intent==target.intent,receipt.outcome == .rejected || submitted[target.intent.requestID]==true else {return false}
            }
        }
        return true
    }
}
