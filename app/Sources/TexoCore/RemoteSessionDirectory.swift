import Foundation

///
///
///
///
public final class RemoteSessionDirectory {
    public struct Applied: Decodable, Equatable, Sendable {
        public let event: String?
        public let changed: Bool
        public let layoutChanged: Bool
        public let skipped: Bool
        private enum CodingKeys: String, CodingKey {
            case event, changed, skipped
            case layoutChanged = "layout_changed"
        }
    }

    public struct ResetSummary: Decodable, Equatable, Sendable {
        public let active: Int
        public let archived: Int
        public let skipped: Int
    }

    public struct Machine: Decodable, Equatable, Sendable {
        public let machine: String
        public let offline: Bool
        public let active: Int
        public let archived: Int
        public let coreBuild: String?
        private enum CodingKeys: String, CodingKey {
            case machine, offline, active, archived
            case coreBuild = "core_build"
        }
    }

    private struct Changed: Decodable { let changed: Bool }

    private struct Lossy: Decodable {
        let session: Session?
        init(from decoder: Decoder) throws { session = try? Session(from: decoder) }
    }

    private let kernel = ResidentSessionDirectory()
    private var sockets: [String: String] = [:]
    private var saved: (url: URL, data: Data)?

    public init() {}


    ///
    @discardableResult
    public func reset(_ origin: RemoteOrigin, sessions: [Session], archived: Set<String> = [],
                      coreBuild: String? = nil) throws -> ResetSummary {
        var arguments: [String: Any] = [
            "machine": origin.name,
            "sessions": sessions.filter { ($0.origin?.name ?? origin.name) == origin.name }.map(\.brokerObject),
            "archived": archived.map { Self.raw($0, machine: origin.name) }.sorted(),
        ]
        if let coreBuild { arguments["core_build"] = coreBuild }
        let summary = try kernel.call("reset", arguments, as: ResetSummary.self)
        sockets[origin.name] = origin.socket
        return summary
    }

    ///
    @discardableResult
    public func apply(_ machine: String, event: BrokerEvent) throws -> Applied? {
        let body: [String: Any]
        switch event {
        case let .sessionAdded(session): body = ["event": "session_added", "session": session.brokerObject]
        case let .sessionChanged(session): body = ["event": "session_changed", "session": session.brokerObject]
        case let .sessionRemoved(id): body = ["event": "session_removed", "session": Self.raw(id, machine: machine)]
        default: return nil
        }
        return try kernel.call("apply", ["machine": machine, "event": body], as: Applied.self)
    }

    @discardableResult
    public func offline(_ machine: String) throws -> Bool {
        try kernel.call("offline", ["machine": machine], as: Changed.self).changed
    }

    @discardableResult
    public func live(_ machine: String) throws -> Bool {
        try kernel.call("live", ["machine": machine], as: Changed.self).changed
    }

    @discardableResult
    public func forget(_ machine: String) throws -> Bool {
        let changed = try kernel.call("forget", ["machine": machine], as: Changed.self).changed
        sockets.removeValue(forKey: machine)
        return changed
    }


    ///
    public func sessions(_ machine: String, origin: RemoteOrigin? = nil) throws -> [Session] {
        struct Reply: Decodable { let sessions: [Lossy] }
        let origin = origin ?? RemoteOrigin(name: machine, socket: sockets[machine] ?? "")
        return try kernel.call("sessions", ["machine": machine], as: Reply.self).sessions
            .compactMap { $0.session?.tagged(origin: origin) }
    }

    public func allSessions() throws -> [Session] {
        try machines().flatMap { try sessions($0.machine) }
    }

    public func machines() throws -> [Machine] {
        struct Reply: Decodable { let machines: [Machine] }
        return try kernel.call("machines", as: Reply.self).machines
    }

    public func archivedIDs(_ machine: String) throws -> Set<String> {
        struct Reply: Decodable { let archived: [String: [String]] }
        let ids = try kernel.call("archived_ids", ["machine": machine], as: Reply.self).archived[machine] ?? []
        return Set(ids.map { "\(machine)/\($0)" })
    }


    public func cacheData() throws -> Data {
        var cache = try kernel.callObject("export")
        let known = Set((cache["machines"] as? [String: Any])?.keys.map { $0 } ?? [])
        cache["origins"] = sockets.filter { known.contains($0.key) }
        return try JSONSerialization.data(withJSONObject: cache, options: [.sortedKeys])
    }

    @discardableResult
    public func importCache(_ data: Data) throws -> [String] {
        guard let cache = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LayoutKernel.Failure(message: "离线缓存不是一个对象")
        }
        struct Reply: Decodable { let imported: [String] }
        let imported = try kernel.call("import", ["cache": cache], as: Reply.self).imported
        let origins = cache["origins"] as? [String: String] ?? [:]
        for name in imported {
            if let socket = origins[name] { sockets[name] = socket }
        }
        return imported
    }

    @discardableResult
    public func importLegacy(_ legacy: RemoteSessionCache) throws -> [String] {
        let (machines, origins) = legacy.directoryCache()
        guard !machines.isEmpty else { return [] }
        let cache: [String: Any] = ["version": 1, "machines": machines, "origins": origins]
        return try importCache(JSONSerialization.data(withJSONObject: cache))
    }

    @discardableResult
    public func save(at url: URL = file) -> Bool {
        do {
            let data = try cacheData()
            if let saved, saved.url == url, saved.data == data { return true }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            saved = (url, data)
            return true
        } catch { return false }
    }

    public static func load(at url: URL = file, legacy: URL = RemoteSessionCache.file) -> RemoteSessionDirectory {
        let directory = RemoteSessionDirectory()
        if let data = try? Data(contentsOf: url) {
            if (try? directory.importCache(data)) != nil { directory.saved = (url, data) }
            return directory
        }
        guard FileManager.default.fileExists(atPath: legacy.path) else { return directory }
        guard (try? directory.importLegacy(RemoteSessionCache.load(at: legacy))) != nil,
              directory.save(at: url) else { return directory }
        let retired = legacy.appendingPathExtension("migrated")
        try? FileManager.default.removeItem(at: retired)
        try? FileManager.default.moveItem(at: legacy, to: retired)
        return directory
    }

    public static func cachedMachines(at url: URL = file) -> Set<String> {
        guard let data = try? Data(contentsOf: url),
              let cache = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let machines = cache["machines"] as? [String: Any] else { return [] }
        return Set(machines.keys)
    }

    public static var file: URL { URL(fileURLWithPath: Paths.root()).appendingPathComponent("remote-sessions.json") }

    static func raw(_ id: String, machine: String) -> String {
        id.hasPrefix(machine + "/") ? String(id.dropFirst(machine.count + 1)) : id
    }
}

extension Session {
    ///
    var brokerObject: [String: Any] {
        var body: [String: Any] = ["id": rawID, "title": title, "created_at": createdAt, "kind": kind.tag]
        if archived { body["archived"] = true }
        if renamed { body["renamed"] = true }
        if let contentTitle { body["content_title"] = contentTitle }
        if let task { body["task"] = task }
        if let foreground { body["foreground"] = foreground }
        if !programRecords.isEmpty { body["program_records"] = programRecords.map(\.brokerObject) }
        if terminalReports { body["terminal_reports"] = true }
        if !shellCommands.isEmpty { body["shell_commands"] = shellCommands.map(\.brokerObject) }
        if let parent {
            body["parent"] = origin.map { RemoteSessionDirectory.raw(parent, machine: $0.name) } ?? parent
        }
        if let agent { body["agent"] = ["tool": agent.tool.rawName, "id": agent.id, "cwd": agent.cwd] }
        if let creation { body["creation"] = creation.brokerJSON }
        if let hostBuild { body["host_build"] = hostBuild }
        if !touched.isEmpty { body["touched"] = touched }
        if let handoff { body["handoff"] = handoff }
        switch kind {
        case let .terminal(command, cwd, env, login), let .agentStream(command, cwd, env, login):
            body["command"] = command
            body["cwd"] = cwd
            let pairs = env.filter { $0.count == 2 }
            if !pairs.isEmpty { body["env"] = pairs }
            if login { body["login"] = true }
        case let .web(url, profile, onHost):
            body["url"] = url
            if let profile { body["profile"] = profile }
            if onHost { body["on_host"] = true }
        case let .file(path): body["path"] = path
        case let .page(page): body["page"] = page
        }
        switch state {
        case .idle: body["state"] = "idle"
        case let .busy(what):
            body["state"] = "busy"
            if let what { body["what"] = what }
        case let .waiting(why):
            body["state"] = "waiting"
            if let why { body["why"] = why }
        case let .scheduled(nextAt, interval):
            body["state"] = "scheduled"
            if let ms = nextAt.flatMap({ Self.whole($0.timeIntervalSince1970 * 1000) }) { body["next_at_ms"] = ms }
            if let seconds = interval.flatMap(Self.whole) { body["interval_seconds"] = seconds }
        case let .exited(code):
            body["state"] = "exited"
            body["code"] = code
        }
        switch liveness {
        case let .hosted(socket, pid):
            body["liveness"] = "hosted"
            body["socket"] = socket
            body["pid"] = pid
        case let .external(handle):
            body["liveness"] = "external"
            body["handle"] = handle
        case .restorable:
            body["liveness"] = "restorable"
        }
        return body
    }

    private static func whole(_ value: Double) -> UInt64? {
        guard value.isFinite, value >= 0, value < 1.8e19 else { return nil }
        return UInt64(value.rounded())
    }
}
