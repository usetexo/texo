import CryptoKit
import Foundation

/// Persisted inside the original BrowserOperationJournal, never a second writer.
/// The UUID scopes Native jars across account changes; Desktop stores additionally
/// bind the original root and account authority. Observation revisions are not a
/// substitute for this uninterrupted admission generation.
struct BrowserProfileCleanupFence: Codable, Equatable {
    enum Phase: String, Codable { case held, nativeSaved, acknowledged, legacyUnconfirmed }
    let version: Int
    let requestID: String
    let generation: String
    let profile: String
    let authority: BrowserAuthority
    let root: String
    let rootResource: String
    let originalOwner: BrowserProfileCleanupBinding?
    let sourceKey: String
    let chromiumPartition: String
    let webKitIdentifier: String
    var phase: Phase
    var acknowledgementJSON: String?

    init(intent: BrowserOperationIntent, root: String, resource: String,
         owner: BrowserProfileCleanupBinding?, legacy: Bool = false, generation suppliedGeneration: String? = nil) throws {
        guard (intent.operation=="profile_delete" || BrowserOperationJournal.deferredOperations.contains(intent.operation)), let token = intent.cleanupProfile,
              let id = UUID(uuidString: token), id != UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)),
              intent.authority.resource == resource, UUID(uuidString: intent.requestID) != nil,
              owner == nil || owner?.valid == true, suppliedGeneration == nil || UUID(uuidString:suppliedGeneration!) != nil else { throw CocoaError(.fileReadCorruptFile) }
        version = 1; requestID = intent.requestID; generation = suppliedGeneration ?? UUID().uuidString
        profile = id.uuidString.lowercased(); authority = intent.authority
        self.root = root; rootResource = resource; originalOwner = owner
        sourceKey = try Self.canonical(["root":root,"accountAuthority":["account":authority.account,"resource":authority.resource],"profile":profile])
        let account = SHA256.hash(data: Data((root + "\n" + (try Self.canonical(["account":authority.account,"resource":authority.resource]))).utf8)).map { String(format:"%02x",$0) }.joined()
        chromiumPartition = "persist:texo-web-profile-\(account)-\(profile)"
        var bytes = Array(SHA256.hash(data: Data(("texo-webkit-store-v1\0" + sourceKey).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 15) | 0x50; bytes[8] = (bytes[8] & 63) | 0x80
        let hex = bytes.map { String(format:"%02x",$0) }.joined()
        webKitIdentifier = [0..<8,8..<12,12..<16,16..<20,20..<32].map { range in String(hex[hex.index(hex.startIndex,offsetBy:range.lowerBound)..<hex.index(hex.startIndex,offsetBy:range.upperBound)]) }.joined(separator:"-")
        phase = legacy ? .legacyUnconfirmed : .held
    }
    static func canonical(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys,.withoutEscapingSlashes]),as:UTF8.self)
    }
    func matches(_ intent: BrowserOperationIntent, root: String, resource: String) throws -> Bool {
        let shape = try Self(intent:intent,root:root,resource:resource,owner:originalOwner)
        return version == 1 && UUID(uuidString:generation) != nil && requestID == shape.requestID &&
            profile == shape.profile && authority == shape.authority && self.root == root && rootResource == resource &&
            sourceKey == shape.sourceKey && chromiumPartition == shape.chromiumPartition && webKitIdentifier == shape.webKitIdentifier
    }
}

/// The finite engine acknowledgement is signed by the original private Main
/// coordinator only after actual engine content-clear callbacks. Native validates
/// exact scope/identity and persistence; it does not infer an engine callback from
/// a saved Native receipt or from a list of zero visible pages.
struct BrowserProfileCleanupAcknowledgement: Codable, Equatable {
    struct Engine: Codable, Equatable { let engine: String; let store: String; let sourceKey: String; let cleared: Bool }
    let version: Int
    let requestID: String
    let generation: String
    let authority: BrowserAuthority
    let profile: String
    let root: String
    let rootResource: String
    let engines: [Engine]
    func matches(_ fence: BrowserProfileCleanupFence,chromiumOnly:Bool=false) -> Bool {
        version == (chromiumOnly ? 2:1) && requestID == fence.requestID && generation == fence.generation && authority == fence.authority &&
            profile == fence.profile && root == fence.root && rootResource == fence.rootResource && engines.count == (chromiumOnly ? 1:2) &&
            Set(engines.map(\.engine)) == (chromiumOnly ? ["chromium"]:["chromium","webkit"]) && engines.allSatisfy {
            $0.cleared && $0.sourceKey == fence.sourceKey && $0.store == ($0.engine == "webkit" ? fence.webKitIdentifier : fence.chromiumPartition)
        }
    }
}
