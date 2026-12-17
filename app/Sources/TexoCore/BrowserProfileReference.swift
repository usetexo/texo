import CryptoKit
import Foundation

/// Typed metadata from the already-owned Core. This is data, not proof of an
/// account/owner lease; the Model must retain and validate that original route.
public struct BrowserProfileReferenceSnapshot: Decodable, Equatable, Sendable {
    public let resource: String
    public let sessions: [Session]
    public let bindingGenerations: [String: UInt64]
    public let metadataRevisions: [String: UInt64]
    public let canClearArchivedProfileReferences: Bool
    private enum K: String, CodingKey { case resource, sessions, bindingGenerations = "binding_generations", metadataRevisions = "metadata_revisions",canClearArchivedProfileReferences = "profile_reference_clear_archived" }
    private struct Row: Decodable {
        let session: Session
        private enum K: String, CodingKey { case createdAt = "created_at" }
        init(from decoder: any Decoder) throws {
            session = try Session(from: decoder)
            // Session's legacy decoder defaults a missing birth to zero. This
            // reliable protocol requires its explicit original birth instead.
            let c = try decoder.container(keyedBy: K.self)
            let birth = try c.decode(UInt64.self, forKey: .createdAt)
            guard birth == session.createdAt, birth <= BrowserProfileReferenceIntent.limit else {throw CocoaError(.fileReadCorruptFile)}
        }
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        resource = try c.decode(String.self, forKey: .resource)
        sessions = try c.decode([Row].self, forKey: .sessions).map(\.session)
        bindingGenerations = try c.decode([String: UInt64].self, forKey: .bindingGenerations)
        metadataRevisions = try c.decode([String: UInt64].self, forKey: .metadataRevisions)
        canClearArchivedProfileReferences = try c.decodeIfPresent(Bool.self,forKey:.canClearArchivedProfileReferences) ?? false
        let ids = Set(sessions.map(\.id))
        guard !resource.isEmpty, resource.utf8.count <= 160,
              ids.count == sessions.count, !ids.contains(""),
              sessions.allSatisfy({if case .web = $0.kind {return true};return false}),
              Set(bindingGenerations.keys) == ids, Set(metadataRevisions.keys) == ids,
              bindingGenerations.values.allSatisfy({$0 <= BrowserProfileReferenceIntent.limit}),
              metadataRevisions.values.allSatisfy({$0 <= BrowserProfileReferenceIntent.limit}) else {throw CocoaError(.fileReadCorruptFile)}
    }
    /// Only explicit custom-profile references can produce this nil-profile
    /// intent. Missing/deleted definitions never imply default credentials here.
    public func clearIntent(sessionID: String, originalProfile: String, requestID: String) throws -> BrowserProfileReferenceIntent {
        guard let profile = UUID(uuidString: originalProfile),
              profile != UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)),
              let session = sessions.first(where: {$0.id == sessionID}), !session.archived || canClearArchivedProfileReferences,
              session.webProfile.flatMap(UUID.init(uuidString:)) == profile,
              let binding = bindingGenerations[sessionID], let revision = metadataRevisions[sessionID] else {throw CocoaError(.fileReadCorruptFile)}
        return try BrowserProfileReferenceIntent(requestID: requestID, resource: resource, session: sessionID, created: session.createdAt, bindingGeneration: binding, revision: revision)
    }
}

/// Exact Core web_browser::Intent, restricted to the existing Profile(null)
/// mutation. Persist once in the original Native journal before any submission;
/// decoding this value never allocates a new UUID or chooses another resource.
public struct BrowserProfileReferenceIntent: Codable, Equatable, Sendable {
    static let limit: UInt64 = 9_007_199_254_740_991
    static let mutationBytes = Data(#"{"op":"profile","profile":null}"#.utf8)
    static let mutationFingerprint = SHA256.hash(data: mutationBytes).map {String(format: "%02x", $0)}.joined()
    public let requestID: String
    public let resource: String
    public let session: String
    public let created: UInt64
    public let bindingGeneration: UInt64
    public let revision: UInt64
    public let fingerprint: String
    private enum CodingKeys: String, CodingKey {case requestID = "request_id", resource, session, created, bindingGeneration = "binding_generation", revision, fingerprint}
    fileprivate init(requestID: String, resource: String, session: String, created: UInt64, bindingGeneration: UInt64, revision: UInt64, fingerprint: String = Self.mutationFingerprint) throws {
        guard UUID(uuidString: requestID) != nil, !resource.isEmpty, resource.utf8.count <= 160, !session.isEmpty,
              created <= Self.limit, bindingGeneration < Self.limit, revision < Self.limit,
              fingerprint == Self.mutationFingerprint else {throw CocoaError(.fileReadCorruptFile)}
        self.requestID=requestID;self.resource=resource;self.session=session;self.created=created
        self.bindingGeneration=bindingGeneration;self.revision=revision;self.fingerprint=fingerprint
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(requestID:c.decode(String.self,forKey:.requestID),resource:c.decode(String.self,forKey:.resource),session:c.decode(String.self,forKey:.session),created:c.decode(UInt64.self,forKey:.created),bindingGeneration:c.decode(UInt64.self,forKey:.bindingGeneration),revision:c.decode(UInt64.self,forKey:.revision),fingerprint:c.decode(String.self,forKey:.fingerprint))
    }
    var brokerJSON: [String: Any] {
        ["request_id":requestID,"resource":resource,"session":session,"created":created,"binding_generation":bindingGeneration,"revision":revision,"fingerprint":fingerprint]
    }
    static var mutationJSON: [String: Any] {["op":"profile","profile":NSNull()]}
}

public struct BrowserProfileReferenceReceipt: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable {case unknown, saved, rejected}
    public let intent: BrowserProfileReferenceIntent
    public let outcome: Outcome
    public let revision: UInt64?
    public let bindingGeneration: UInt64?
    private enum K: String, CodingKey {case intent, outcome, revision, bindingGeneration = "binding_generation"}
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        intent=try c.decode(BrowserProfileReferenceIntent.self,forKey:.intent)
        outcome=try c.decode(Outcome.self,forKey:.outcome)
        revision=try c.decodeIfPresent(UInt64.self,forKey:.revision)
        bindingGeneration=try c.decodeIfPresent(UInt64.self,forKey:.bindingGeneration)
        // The factory targets a non-default custom profile, so its successful
        // nil-profile transition increments both original metadata counters.
        guard outcome == .saved ? (revision == intent.revision + 1 && bindingGeneration == intent.bindingGeneration + 1) : (revision == nil && bindingGeneration == nil) else {throw CocoaError(.fileReadCorruptFile)}
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        try c.encode(intent,forKey:.intent);try c.encode(outcome,forKey:.outcome)
        try c.encodeIfPresent(revision,forKey:.revision);try c.encodeIfPresent(bindingGeneration,forKey:.bindingGeneration)
    }
}
