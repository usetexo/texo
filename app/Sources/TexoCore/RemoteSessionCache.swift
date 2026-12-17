import Foundation

/// Sanitized remote tab metadata: the snapshot codec of `RemoteArchiveStore`
/// entries, and the reader of the legacy offline cache `remote-tabs.json`.
///
/// Offline remote tabs now live in `RemoteSessionDirectory` (the shared Rust
/// session directory, persisted as `remote-sessions.json`); this file is only
/// read once at startup to migrate an existing cache. Live state and executable
/// environment stay on the remote broker.
public struct RemoteSessionCache: Codable, Equatable, Sendable {
    private struct Record: Codable, Equatable, Sendable {
        var remote: String
        var socket: String
        var session: Data
    }
    private var records: [Record] = []

    public init() {}

    public var sessions: [Session] {
        records.compactMap { record in
            guard let session = try? JSONDecoder().decode(Session.self, from: record.session) else { return nil }
            return session.tagged(origin: RemoteOrigin(name: record.remote, socket: record.socket))
        }
    }

    @discardableResult
    public mutating func replace(remote: String, sessions: [Session], includeArchived: Bool = false) -> Bool {
        let fresh = sessions.filter { (includeArchived || !$0.archived) && $0.origin?.name == remote }.compactMap(Self.record)
        let next = (records.filter { $0.remote != remote } + fresh).sorted {
            $0.remote == $1.remote ? $0.session.lexicographicallyPrecedes($1.session) : $0.remote < $1.remote
        }
        guard records != next else { return false }
        records = next
        return true
    }

    @discardableResult
    public mutating func remove(remote: String) -> Bool {
        let count = records.count
        records.removeAll { $0.remote == remote }
        return count != records.count
    }

    private static func record(_ session: Session) -> Record? {
        guard let origin = session.origin else { return nil }
        var body: [String: Any] = [
            "id": session.rawID, "title": session.title, "renamed": session.renamed,
            "kind": session.kind.tag, "created_at": session.createdAt,
            "state": "idle", "liveness": "restorable",
            "archived": session.archived,
        ]
        body["content_title"] = session.contentTitle
        body["task"] = session.task
        body["foreground"] = session.foreground
        if !session.shellCommands.isEmpty { body["shell_commands"] = session.shellCommands.map(\.brokerObject) }
        if let agent = session.agent {
            body["agent"] = ["tool": agent.tool.rawName, "id": agent.id, "cwd": agent.cwd]
        }
        body["parent"] = session.parent.map { $0.hasPrefix(origin.name + "/") ? String($0.dropFirst(origin.name.count + 1)) : $0 }
        switch session.kind {
        case let .terminal(command, cwd, _, login), let .agentStream(command, cwd, _, login):
            body["command"] = command
            body["cwd"] = cwd
            body["login"] = login
        case let .web(url, profile, onHost):
            body["url"] = url
            body["profile"] = profile
            if onHost { body["on_host"] = true }
        case let .file(path): body["path"] = path
        case let .page(page): body["page"] = page
        }
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return nil }
        return Record(remote: origin.name, socket: origin.socket, session: data)
    }

    public static func load(at url: URL = file) -> Self {
        guard let data = try? Data(contentsOf: url), let cache = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return cache
    }

    /// Per-machine wire-format bodies (raw ids) and forwarded sockets, in the
    /// shape `RemoteSessionDirectory.importLegacy` feeds to the Rust directory.
    func directoryCache() -> (machines: [String: Any], origins: [String: String]) {
        var machines: [String: [Any]] = [:]
        var origins: [String: String] = [:]
        for record in records {
            guard let body = try? JSONSerialization.jsonObject(with: record.session) else { continue }
            machines[record.remote, default: []].append(body)
            origins[record.remote] = record.socket
        }
        return (machines.mapValues { ["sessions": $0] }, origins)
    }

    /// Legacy offline cache location (read once for migration; never written).
    public static var file: URL { URL(fileURLWithPath: Paths.root()).appendingPathComponent("remote-tabs.json") }
}
