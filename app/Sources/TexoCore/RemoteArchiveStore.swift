import Foundation

/// Durable local intent while a remote broker is unavailable. Confirmed archives
/// retain only sanitized tab metadata so they remain discoverable and restorable.
public struct RemoteArchiveStore: Codable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public let token: String
        public let snapshot: RemoteSessionCache
        public var pending: Bool
        public var session: Session { snapshot.sessions[0] }
    }
    public private(set) var entries: [String: Entry] = [:]
    public init() {}
    public var sessions: [Session] { entries.values.map(\.session) }

    public func applying(to session: Session) -> Session {
        guard let entry = entries[session.id], entry.pending else { return session }
        var session = session
        session.archived = entry.session.archived
        return session
    }

    /// Write before changing the visible inventory. A failed save preserves both
    /// the previous operation and the live tab; never report an in-memory archive.
    public mutating func set(_ archived: Bool, session: Session, pending: Bool, at url: URL = file) throws {
        guard let remote = session.origin?.name else { return }
        var session = session
        session.archived = archived
        var snapshot = RemoteSessionCache()
        snapshot.replace(remote: remote, sessions: [session], includeArchived: true)
        guard snapshot.sessions.count == 1 else { throw CocoaError(.fileWriteUnknown) }
        var next = self
        if !pending && !archived { next.entries.removeValue(forKey: session.id) }
        else { next.entries[session.id] = Entry(token: UUID().uuidString, snapshot: snapshot, pending: pending) }
        try commit(next, at: url)
    }

    /// A delayed acknowledgment must not consume a newer offline operation.
    public mutating func acknowledge(_ id: String, token: String, at url: URL = file) throws {
        guard var entry = entries[id], entry.token == token else { return }
        var next = self
        entry.pending = false
        if entry.session.archived { next.entries[id] = entry }
        else { next.entries.removeValue(forKey: id) }
        try commit(next, at: url)
    }

    public mutating func remove(_ ids: Set<String>, at url: URL = file) throws {
        guard !ids.isDisjoint(with: entries.keys) else { return }
        var next = self
        for id in ids { next.entries.removeValue(forKey: id) }
        try commit(next, at: url)
    }

    private mutating func commit(_ next: Self, at url: URL) throws {
        let data = try JSONEncoder().encode(next)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        self = next
    }

    public static func load(at url: URL = file) -> Self {
        guard let data = try? Data(contentsOf: url), var store = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        store.entries = store.entries.filter { id, entry in
            entry.snapshot.sessions.count == 1 && entry.snapshot.sessions.first?.id == id
                && (entry.pending || entry.snapshot.sessions.first?.archived == true)
        }
        return store
    }
    public static var file: URL { URL(fileURLWithPath: Paths.root()).appendingPathComponent("archives/remote-operations.json") }
}
