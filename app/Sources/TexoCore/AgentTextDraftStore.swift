import Combine
import Foundation

/// The original Composer text values, shared only within one Native process.
/// No file, history accessor, transport, attachment, or runtime is owned here.
@MainActor
public final class AgentTextDraftStore {
    public static let shared = AgentTextDraftStore()
    public static func identity(sessionID:String,replicaScope:String?,canonical:String?) -> String {
        if let replicaScope,let canonical {return replicaScope+"/"+canonical}
        return "local/"+sessionID
    }
    public struct Value: Equatable, Sendable {
        public let identity: String
        public let storeEpoch: String
        public let version: UInt64
        public let text: String
    }
    public enum Mutation: Equatable, Sendable {
        case applied(Value), unchanged(Value), conflict(Value), exhausted(Value)
        public var value: Value {
            switch self {case let .applied(v),let .unchanged(v),let .conflict(v),let .exhausted(v):v}
        }
        public var accepted: Bool {
            switch self {case .applied,.unchanged:true;case .conflict,.exhausted:false}
        }
    }
    private struct Entry { var text: String; var version: UInt64 }
    private let epoch: String
    // Empty text keeps a version tombstone: A -> empty -> A cannot revive an
    // old CAS value. These are process-lifetime values, not durable receipts.
    private var entries: [String:Entry] = [:]
    private let changed = PassthroughSubject<Value,Never>()
    private var keyedChanges: [String:PassthroughSubject<Value,Never>] = [:]
    public var changes: AnyPublisher<Value,Never> { changed.eraseToAnyPublisher() }
    public func changes(for identity: String) -> AnyPublisher<Value,Never> {
        if let subject=keyedChanges[identity] { return subject.eraseToAnyPublisher() }
        let subject=PassthroughSubject<Value,Never>()
        keyedChanges[identity]=subject
        return subject.eraseToAnyPublisher()
    }

    public init(epoch: String = UUID().uuidString.lowercased()) { self.epoch=epoch }
    public func value(for identity: String) -> Value {
        let entry=entries[identity]
        return Value(identity:identity,storeEpoch:epoch,version:entry?.version ?? 0,text:entry?.text ?? "")
    }
    @discardableResult
    public func set(_ text: String, for identity: String, matching expected: Value? = nil) -> Mutation {
        let current=value(for:identity)
        if let expected, expected != current { return .conflict(current) }
        guard !current.text.utf8.elementsEqual(text.utf8) else { return .unchanged(current) }
        guard current.version < UInt64.max else { return .exhausted(current) }
        entries[identity]=Entry(text:text,version:current.version+1)
        let next=value(for:identity)
        keyedChanges[identity]?.send(next)
        changed.send(next)
        return .applied(next)
    }
    /// Original pending-tab handoff: empty text never replaces an existing value.
    @discardableResult
    public func preserve(_ text: String, for identity: String) -> Mutation? {
        text.isEmpty ? nil : set(text,for:identity)
    }
    @discardableResult
    public func clear(ifUnchanged expected: Value) -> Mutation {
        set("",for:expected.identity,matching:expected)
    }
}
