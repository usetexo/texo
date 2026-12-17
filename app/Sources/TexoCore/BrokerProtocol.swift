import Foundation

///


public enum BrokerRequest: Sendable {
    case controlPlaneQuery(op: String, args: [String: ControlPlaneValue])
    case controlPlaneCommand(requestId: String, op: String, args: [String: ControlPlaneValue])
    indirect case createOnce(BrokerRequest, SessionCreationIntent)
    case getCreation(String)
    case creationScope
    case webProfileReferenceSnapshot
    case clearWebProfileReference(BrowserProfileReferenceIntent)
    case queryWebProfileReference(BrowserProfileReferenceIntent)
    case readAgentHistory(session: String, epoch: String?, before: UInt64?)
    case listSessions(includeArchived: Bool)
    case createSession(
        command: [String], cwd: String, title: String?, login: Bool = false,
        stream: Bool = false, tmux: Bool = false, env: [[String]] = [], parent: String? = nil
    )
    ///
    case createWebSession(url: String, title: String?, parent: String?, profile: String?, onHost: Bool = false)
    ///
    case createFileSession(path: String, title: String?)
    ///
    case createPageSession(page: String, title: String?)
    ///
    case renameSession(session: String, title: String?)
    case closeSession(session: String)
    ///
    case clearTouchedFiles(session: String)
    case setSessionArchived(session: String, archived: Bool)
    ///
    case restartSession(session: String, cols: UInt16?, rows: UInt16?)
    case acknowledgeSession(session: String)
    case setSessionState(session: String, state: SessionState)
    case setSessionContentTitle(session: String, title: String?)
    case setSessionURL(session: String, url: String)
    ///
    case setSessionWebProfile(session: String, profile: String?)
    ///
    case hello
    ///
    case shutdown
    case subscribe

    case listRemotes
    case reloadRelay
    case addRemote(name: String, host: String, texoHome: String?, auto: Bool)
    case removeRemote(name: String)
    case connectRemote(name: String)
    case disconnectRemote(name: String)
    ///
    ///
    ///
    case listDir(path: String)
    ///
    ///
    ///
    case readFile(path: String, offset: UInt64, len: Int)
    ///
    case readAttachment(session: String, name: String, offset: UInt64, len: Int)
    ///
    ///
    case runGit(cwd: String, args: [String])
    /// Replace repository watches on this connection; closing it releases them.
    case watchGit(paths: [String])
    ///
    case pathsExist(paths: [String])
    case transcript(session: String, limit: Int)
    ///
    case attachSession(session: String)
    /// M3: Engine-owned workspace layout, settings, and E2EE sync RPCs.
    case engineLayoutQuery
    case engineLayoutCommand(requestJSON: Data)
    case engineWorkspacesLoad
    case engineWorkspacesSave(workspacesJSON: Data, intentionallyRemovedFolders: [String])
    case engineSettingsGet
    case engineSettingsPatch(patchJSON: Data)
    case engineSyncStatus
    case engineSyncNow(reason: String?)
    case engineSyncReload
    case warmIsolatedWorkspace(source: String)
    case prepareIsolatedWorkspace(source: String, mode: IsolationMode = .cow, root: String? = nil, label: String? = nil)
    case addManagedPath(session: String, managed: ManagedPathRecord)

    func json(seq: UInt64) -> [String: Any] {
        var o: [String: Any] = ["seq": seq]
        switch self {
        case let .controlPlaneQuery(op, args):
            o["req"] = "control_plane_query"; o["query"] = ["v": 1, "op": op, "args": args.mapValues(\.foundation)]
        case let .controlPlaneCommand(requestId, op, args):
            o["req"] = "control_plane_command"; o["command"] = ["v": 1, "request_id": requestId, "op": op, "args": args.mapValues(\.foundation)]
        case let .createOnce(request,intent):
            o=request.json(seq:seq);o["req"]="create_session_once"
            o["creation"]=intent.brokerJSON
        case let .readAgentHistory(session, epoch, before):
            o["req"]="read_agent_history";o["session"]=session
            if let epoch {o["epoch"]=epoch};if let before {o["before"]=before}
        case .creationScope:o["req"]="creation_scope"
        case .webProfileReferenceSnapshot:o["req"]="web_sessions"
        case let .clearWebProfileReference(intent):
            o["req"]="web_session_command";o["intent"]=intent.brokerJSON;o["mutation"]=BrowserProfileReferenceIntent.mutationJSON
        case let .queryWebProfileReference(intent):
            o["req"]="web_session_query";o["intent"]=intent.brokerJSON
        case let .getCreation(id):
            o["req"]="get_creation";o["request_id"]=id
        case let .listSessions(includeArchived):
            o["req"] = "list_sessions"
            if !includeArchived { o["include_archived"] = false }
        case let .createSession(command, cwd, title, login, stream, tmux, env, parent):
            o["req"] = "create_session"
            o["kind"] = stream ? "agent_stream" : "terminal"
            if let parent { o["parent"] = parent }
            o["command"] = command
            o["cwd"] = cwd
            if !env.isEmpty { o["env"] = env }
            if login { o["login"] = true }
            if tmux, !stream { o["tmux"] = true }
            if let title { o["title"] = title }
        case let .createWebSession(url, title, parent, profile, onHost):
            o["req"] = "create_session"
            o["kind"] = "web"
            o["url"] = url
            if let title { o["title"] = title }
            if let parent { o["parent"] = parent }
            if let profile { o["profile"] = profile }
            if onHost { o["on_host"] = true }
        case let .createFileSession(path, title):
            o["req"] = "create_session"
            o["kind"] = "file"
            o["path"] = path
            if let title { o["title"] = title }
        case let .createPageSession(page, title):
            o["req"] = "create_session"
            o["kind"] = "page"
            o["page"] = page
            if let title { o["title"] = title }
        case let .renameSession(session, title):
            o["req"] = "rename_session"
            o["session"] = session
            if let title { o["title"] = title }
        case let .closeSession(session):
            o["req"] = "close_session"
            o["session"] = session
        case let .clearTouchedFiles(session):
            o["req"] = "clear_touched_files"
            o["session"] = session
        case let .setSessionArchived(session, archived):
            o["req"] = "set_session_archived"
            o["session"] = session
            o["archived"] = archived
        case let .restartSession(session, cols, rows):
            o["req"] = "restart_session"
            o["session"] = session
            if let cols { o["cols"] = cols }
            if let rows { o["rows"] = rows }
        case let .acknowledgeSession(session):
            o["req"] = "acknowledge_session"
            o["session"] = session
        case let .setSessionState(session, state):
            o["req"] = "set_session_state"
            o["session"] = session
            switch state {
            case .idle: o["state"] = "idle"
            case let .busy(what):
                o["state"] = "busy"
                if let what { o["what"] = what }
            case let .waiting(why):
                o["state"] = "waiting"
                if let why { o["why"] = why }
            case let .scheduled(nextAt, interval):
                o["state"] = "scheduled"
                if let nextAt {
                    o["next_at_ms"] = Int64((nextAt.timeIntervalSince1970 * 1000).rounded())
                }
                if let interval { o["interval_seconds"] = Int64(interval) }
            case let .exited(code):
                o["state"] = "exited"
                o["code"] = code
            }
        case let .setSessionContentTitle(session, title):
            o["req"] = "set_session_content_title"
            o["session"] = session
            if let title { o["title"] = title }
        case let .setSessionURL(session, url):
            o["req"] = "set_session_url"
            o["session"] = session
            o["url"] = url
        case let .setSessionWebProfile(session, profile):
            o["req"] = "set_session_web_profile"
            o["session"] = session
            if let profile { o["profile"] = profile }
        case .hello: o["req"] = "hello"
        case .shutdown: o["req"] = "shutdown"
        case .subscribe: o["req"] = "subscribe"
        case .listRemotes: o["req"] = "list_remotes"
        case .reloadRelay: o["req"] = "reload_relay"
        case let .addRemote(name, host, texoHome, auto):
            o["req"] = "add_remote"
            o["name"] = name
            o["host"] = host
            if let texoHome { o["texo_home"] = texoHome }
            o["auto"] = auto
        case let .removeRemote(name):
            o["req"] = "remove_remote"
            o["name"] = name
        case let .connectRemote(name):
            o["req"] = "connect_remote"
            o["name"] = name
        case let .disconnectRemote(name):
            o["req"] = "disconnect_remote"
            o["name"] = name
        case let .listDir(path):
            o["req"] = "list_dir"
            o["path"] = path
        case let .readFile(path, offset, len):
            o["req"] = "read_file"
            o["path"] = path
            o["offset"] = offset
            o["len"] = len
        case let .readAttachment(session, name, offset, len):
            o["req"] = "read_attachment"
            o["session"] = session
            o["name"] = name
            o["offset"] = offset
            o["len"] = len
        case let .runGit(cwd, args):
            o["req"] = "run_git"
            o["cwd"] = cwd
            o["args"] = args
        case let .transcript(session, limit):
            o["req"] = "transcript"
            o["session"] = session
            o["limit"] = limit
        case let .watchGit(paths):
            o["req"] = "watch_git"
            o["paths"] = paths
        case let .pathsExist(paths):
            o["req"] = "paths_exist"
            o["paths"] = paths
        case let .attachSession(session):
            o["req"] = "attach_session"
            o["session"] = session
        case .engineLayoutQuery:
            o["req"] = "engine_layout_query"
        case let .engineLayoutCommand(requestJSON):
            o["req"] = "engine_layout_command"
            o["request"] = (try? JSONSerialization.jsonObject(with: requestJSON)) ?? [:]
        case .engineWorkspacesLoad:
            o["req"] = "engine_workspaces_load"
        case let .engineWorkspacesSave(workspacesJSON, removed):
            o["req"] = "engine_workspaces_save"
            o["workspaces"] = (try? JSONSerialization.jsonObject(with: workspacesJSON)) ?? [:]
            if !removed.isEmpty { o["intentionally_removed_folders"] = removed }
        case .engineSettingsGet:
            o["req"] = "engine_settings_get"
        case let .engineSettingsPatch(patchJSON):
            o["req"] = "engine_settings_patch"
            o["patch"] = (try? JSONSerialization.jsonObject(with: patchJSON)) ?? [:]
        case .engineSyncStatus:
            o["req"] = "engine_sync_status"
        case let .engineSyncNow(reason):
            o["req"] = "engine_sync_now"
            if let reason { o["reason"] = reason }
        case .engineSyncReload:
            o["req"] = "engine_sync_reload"
        case let .warmIsolatedWorkspace(source):
            o["req"] = "session_cleanup"
            o["control"] = ["op": "warm_isolated", "source": source]
        case let .prepareIsolatedWorkspace(source, mode, root, label):
            var control: [String: Any] = [
                "op": "prepare_isolated",
                "source": source,
                "mode": mode.rawValue,
            ]
            if let root { control["root"] = root }
            if let label { control["label"] = label }
            o["req"] = "session_cleanup"
            o["control"] = control
        case let .addManagedPath(session, managed):
            var control: [String: Any] = [
                "op": "add_path",
                "session": session,
                "path": managed.path,
                "kind": managed.kind,
            ]
            if let source = managed.source { control["source"] = source }
            if let sourceHead = managed.sourceHead { control["source_head"] = sourceHead }
            if let mode = managed.isolationMode { control["isolation_mode"] = mode.rawValue }
            if let shareGroup = managed.shareGroup { control["share_group"] = shareGroup }
            o["req"] = "session_cleanup"
            o["control"] = control
        }
        return o
    }
}


public enum IsolationMode: String, Codable, Equatable, Sendable, CaseIterable {
    case cow
    case worktree

    public var label: String {
        switch self {
        case .cow: "CoW Copy"
        case .worktree: "Git Worktree"
        }
    }

    public var toggleLabel: String {
        switch self {
        case .cow: "Isolated Copy"
        case .worktree: "Isolated Worktree"
        }
    }
}

public struct ManagedPathRecord: Codable, Equatable, Sendable {
    public var path: String
    public var kind: String
    public var source: String?
    public var sourceHead: String?
    public var isolationMode: IsolationMode?
    public var shareGroup: String?

    private enum CodingKeys: String, CodingKey {
        case path
        case kind
        case source
        case sourceHead = "source_head"
        case isolationMode = "isolation_mode"
        case shareGroup = "share_group"
    }

    public init(path: String, kind: String = "isolated_workspace", source: String? = nil,
                sourceHead: String? = nil, isolationMode: IsolationMode? = nil, shareGroup: String? = nil) {
        self.path = path
        self.kind = kind
        self.source = source
        self.sourceHead = sourceHead
        self.isolationMode = isolationMode
        self.shareGroup = shareGroup
    }
}

public struct PreparedIsolation: Codable, Equatable, Sendable {
    public var path: String
    public var managed: ManagedPathRecord

    public init(path: String, managed: ManagedPathRecord) {
        self.path = path
        self.managed = managed
    }
}

public enum BrokerResponse: Equatable, Sendable {
    case sessionCleanup(Data)
    case controlPlaneReply(ControlPlaneValue)
    case webProfileReferences(BrowserProfileReferenceSnapshot)
    case webProfileReferenceReceipt(BrowserProfileReferenceReceipt)
    case agentHistory(session: String, page: Data)
    case creationScope(String)
    case creation(receipt:SessionCreationReceipt?,session:Session?)
    case ok
    case sessions([Session])
    case session(Session)
    ///
    case hello(build: String, pid: UInt32, exe: String?, features: [String])
    case remotes([Remote])
    case remote(Remote)
    case dir(DirListing)
    ///
    case file(data: Data, size: UInt64)
    ///
    case git(stdout: String, stderr: String, code: Int32, truncated: Bool)
    case exists([Bool])
    case transcript([ArchiveTurn])
    case engineLayout(value: Data, revision: UInt64)
    case engineWorkspaces(workspaces: Data?, revision: UInt64)
    case engineSettings(value: Data, revision: UInt64)
    case engineSync(EngineSyncState)
    case error(String)
}

/// Live status snapshot from the Rust Engine-owned E2EE sync loop (M3).
public struct EngineSyncState: Codable, Equatable, Sendable {
    public var phase: String
    public var account: String?
    public var lastSyncedMs: UInt64?
    public var error: String?
    public var hasRecovery: Bool?
    public var revision: UInt64

    private enum CodingKeys: String, CodingKey {
        case phase
        case account
        case lastSyncedMs = "last_synced_ms"
        case error
        case hasRecovery = "has_recovery"
        case revision
    }

    public init(phase: String = "off", account: String? = nil, lastSyncedMs: UInt64? = nil,
                error: String? = nil, hasRecovery: Bool? = nil, revision: UInt64 = 0) {
        self.phase = phase
        self.account = account
        self.lastSyncedMs = lastSyncedMs
        self.error = error
        self.hasRecovery = hasRecovery
        self.revision = revision
    }
}


public enum BrokerEvent: Equatable, Sendable {
    case controlPlaneChanged(scope: String, seq: Int64)
    case gitChanged(paths: [String])
    case sessionAdded(Session)
    case sessionChanged(Session)
    case sessionRemoved(String)
    case remoteChanged(Remote)
    case remoteRemoved(String)
    case layoutChanged(revision: UInt64)
    case settingsChanged(revision: UInt64)
    case syncStateChanged(EngineSyncState)
    case vaultChanged(revision: UInt64)
    case hostMemoryChanged(blocked: Bool, reason: String?)
}

public enum BrokerMessage: Equatable, Sendable {
    case response(seq: UInt64?, BrokerResponse)
    case event(BrokerEvent)
}

public enum BrokerProtocolError: Error, Equatable {
    case unrecognizedLine(String)
}

public enum BrokerDecoder {
    ///
    ///
    public static func decode(line: String) throws -> BrokerMessage {
        guard let data = line.data(using: .utf8) else {
            throw BrokerProtocolError.unrecognizedLine(line)
        }
        let decoder = JSONDecoder()
        if let header = try? decoder.decode(Header.self, from: data) {
            if let event = header.event {
                if let fast = try fastEvent(event, data: data, using: decoder) { return .event(fast) }
            } else if let res = header.res,
                      let fast = try fastResponse(res, data: data, using: decoder) {
                return .response(seq: header.seq, fast)
            }
        }
        return try decodeViaDictionary(line: line, data: data, using: decoder)
    }

    private struct Header: Decodable {
        var event: String?
        var res: String?
        var seq: UInt64?
        private enum CodingKeys: String, CodingKey { case event, res, seq }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            event = try? c.decodeIfPresent(String.self, forKey: .event)
            res = try? c.decodeIfPresent(String.self, forKey: .res)
            seq = (try? c.decodeIfPresent(UInt64.self, forKey: .seq))
                ?? (try? c.decodeIfPresent(Int64.self, forKey: .seq)).map { UInt64(bitPattern: $0) }
        }
    }

    private static func fastEvent(
        _ event: String, data: Data, using decoder: JSONDecoder
    ) throws -> BrokerEvent? {
        switch event {
        case "session_added": return .sessionAdded(try field(Session.self, "session", data, decoder))
        case "session_changed": return .sessionChanged(try field(Session.self, "session", data, decoder))
        case "remote_changed": return .remoteChanged(try field(Remote.self, "remote", data, decoder))
        default: return nil
        }
    }

    private static func fastResponse(
        _ res: String, data: Data, using decoder: JSONDecoder
    ) throws -> BrokerResponse? {
        switch res {
        case "sessions": return .sessions(try list(Session.self, "sessions", data, decoder))
        case "session": return .session(try field(Session.self, "session", data, decoder))
        case "remotes": return .remotes(try list(Remote.self, "remotes", data, decoder))
        case "remote": return .remote(try field(Remote.self, "remote", data, decoder))
        case "transcript": return .transcript(try list(ArchiveTurn.self, "turns", data, decoder))
        default: return nil
        }
    }

    private static func decodeViaDictionary(
        line: String, data: Data, using decoder: JSONDecoder
    ) throws -> BrokerMessage {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]

        if let event = json["event"] as? String {
            return .event(try decodeEvent(event, json: json, using: decoder))
        }
        guard let res = json["res"] as? String else {
            throw BrokerProtocolError.unrecognizedLine(line)
        }
        let seq = (json["seq"] as? NSNumber)?.uint64Value
        switch res {
        case "control_plane_reply": return .response(seq: seq, .controlPlaneReply(try field(ControlPlaneValue.self, "reply", data, decoder)))
        case "session_cleanup":
            let resultData = try JSONSerialization.data(withJSONObject: json["result"] ?? [:])
            return .response(seq: seq, .sessionCleanup(resultData))
        case "ok": return .response(seq: seq, .ok)
        case "error": return .response(seq: seq, .error(json["message"] as? String ?? "未知错误"))
        case "sessions":
            return .response(seq: seq, .sessions(try decodeList(Session.self, json["sessions"], decoder)))
        case "agent_history":
            return .response(seq:seq,.agentHistory(session:json["session"] as? String ?? "",page:try JSONSerialization.data(withJSONObject:json["page"] ?? NSNull())))
        case "creation_scope":return .response(seq:seq,.creationScope(json["scope"] as? String ?? ""))
        case "web_sessions":return .response(seq:seq,.webProfileReferences(try decodeOne(BrowserProfileReferenceSnapshot.self,json,decoder)))
        case "web_session_receipt":return .response(seq:seq,.webProfileReferenceReceipt(try decodeOne(BrowserProfileReferenceReceipt.self,json["receipt"],decoder)))
        case "creation":
            let receipt=try (json["receipt"] as? [String:Any]).map {try decodeOne(SessionCreationReceipt.self,$0,decoder)}
            let session=try (json["session"] as? [String:Any]).map {try decodeOne(Session.self,$0,decoder)}
            return .response(seq:seq,.creation(receipt:receipt,session:session))
        case "session":
            return .response(seq: seq, .session(try decodeOne(Session.self, json["session"], decoder)))
        case "remotes":
            return .response(seq: seq, .remotes(try decodeList(Remote.self, json["remotes"], decoder)))
        case "remote":
            return .response(seq: seq, .remote(try decodeOne(Remote.self, json["remote"], decoder)))
        case "dir":
            return .response(seq: seq, .dir(try decodeOne(DirListing.self, json["dir"], decoder)))
        case "file":
            guard let encoded = json["data"] as? String, let data = Data(base64Encoded: encoded)
            else { throw BrokerProtocolError.unrecognizedLine(line) }
            return .response(seq: seq, .file(
                data: data, size: (json["size"] as? NSNumber)?.uint64Value ?? 0
            ))
        case "transcript":
            return .response(seq: seq, .transcript(try decodeList(ArchiveTurn.self, json["turns"], decoder)))
        case "exists":
            return .response(seq: seq, .exists((json["exists"] as? [Bool]) ?? []))
        case "git":
            return .response(seq: seq, .git(
                stdout: json["stdout"] as? String ?? "",
                stderr: json["stderr"] as? String ?? "",
                code: (json["code"] as? NSNumber)?.int32Value ?? -1,
                truncated: json["truncated"] as? Bool ?? false
            ))
        case "hello":
            return .response(seq: seq, .hello(
                build: json["build"] as? String ?? "unknown",
                pid: (json["pid"] as? NSNumber)?.uint32Value ?? 0,
                exe: json["exe"] as? String,
                features: (json["features"] as? [String]) ?? []
            ))
        case "engine_layout":
            let value = try JSONSerialization.data(withJSONObject: json["value"] ?? [:])
            let rev = (json["revision"] as? NSNumber)?.uint64Value ?? 0
            return .response(seq: seq, .engineLayout(value: value, revision: rev))
        case "engine_workspaces":
            let raw = json["workspaces"]
            let wsData: Data? = (raw == nil || raw is NSNull) ? nil : try JSONSerialization.data(withJSONObject: raw!)
            let rev = (json["revision"] as? NSNumber)?.uint64Value ?? 0
            return .response(seq: seq, .engineWorkspaces(workspaces: wsData, revision: rev))
        case "engine_settings":
            let value = try JSONSerialization.data(withJSONObject: json["value"] ?? [:])
            let rev = (json["revision"] as? NSNumber)?.uint64Value ?? 0
            return .response(seq: seq, .engineSettings(value: value, revision: rev))
        case "engine_sync":
            return .response(seq: seq, .engineSync(try decodeOne(EngineSyncState.self, json["status"], decoder)))
        default:
            throw BrokerProtocolError.unrecognizedLine(line)
        }
    }

    private static func decodeEvent(
        _ event: String, json: [String: Any], using decoder: JSONDecoder
    ) throws -> BrokerEvent {
        switch event {
        case "control_plane_changed": return .controlPlaneChanged(scope: json["scope"] as? String ?? "", seq: (json["seq"] as? NSNumber)?.int64Value ?? 0)
        case "git_changed": return .gitChanged(paths: json["paths"] as? [String] ?? [])
        case "session_added":
            return .sessionAdded(try decodeOne(Session.self, json["session"], decoder))
        case "session_changed":
            return .sessionChanged(try decodeOne(Session.self, json["session"], decoder))
        case "session_removed":
            return .sessionRemoved(json["session"] as? String ?? "")
        case "remote_changed":
            return .remoteChanged(try decodeOne(Remote.self, json["remote"], decoder))
        case "remote_removed":
            return .remoteRemoved(json["remote"] as? String ?? "")
        case "layout_changed":
            return .layoutChanged(revision: (json["revision"] as? NSNumber)?.uint64Value ?? 0)
        case "settings_changed":
            return .settingsChanged(revision: (json["revision"] as? NSNumber)?.uint64Value ?? 0)
        case "sync_state_changed":
            return .syncStateChanged(try decodeOne(EngineSyncState.self, json["status"], decoder))
        case "vault_changed":
            return .vaultChanged(revision: (json["revision"] as? NSNumber)?.uint64Value ?? 0)
        case "host_memory_changed":
            let blocked = (json["blocked"] as? Bool) ?? ((json["blocked"] as? NSNumber)?.boolValue ?? false)
            return .hostMemoryChanged(blocked: blocked, reason: json["reason"] as? String)
        default:
            throw BrokerProtocolError.unrecognizedLine(event)
        }
    }

    ///
    private struct LenientRow<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) {
            do {
                value = try T(from: decoder)
            } catch {
                value = nil
                NSLog("列表里有一条这版解不出来，只丢这一条：\(error)")
            }
        }
    }

    private static func decodeList<T: Decodable>(
        _: T.Type, _ raw: Any?, _ decoder: JSONDecoder
    ) throws -> [T] {
        let data = try JSONSerialization.data(withJSONObject: raw ?? [])
        return try decoder.decode([LenientRow<T>].self, from: data).compactMap(\.value)
    }

    private static func decodeOne<T: Decodable>(
        _: T.Type, _ raw: Any?, _ decoder: JSONDecoder
    ) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: raw ?? [:])
        return try decoder.decode(T.self, from: data)
    }


    private struct FieldKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue _: Int) { nil }
    }

    private static let fieldName = CodingUserInfoKey(rawValue: "ctx.broker.field")!

    private struct Field<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws {
            let name = decoder.userInfo[BrokerDecoder.fieldName] as? String ?? ""
            let container = try decoder.container(keyedBy: FieldKey.self)
            value = try container.decodeIfPresent(T.self, forKey: FieldKey(stringValue: name))
        }
    }

    private static func field<T: Decodable>(
        _: T.Type, _ name: String, _ data: Data, _ decoder: JSONDecoder
    ) throws -> T {
        decoder.userInfo[fieldName] = name
        if let value = try decoder.decode(Field<T>.self, from: data).value { return value }
        return try decoder.decode(T.self, from: Data("{}".utf8))
    }

    private static func list<T: Decodable>(
        _: T.Type, _ name: String, _ data: Data, _ decoder: JSONDecoder
    ) throws -> [T] {
        decoder.userInfo[fieldName] = name
        return try decoder.decode(Field<[LenientRow<T>]>.self, from: data).value?.compactMap(\.value) ?? []
    }
}

/// The broker's normalized, read-only conversation projection.
public struct ArchiveTurn: Decodable, Equatable, Sendable {
    public var role: String
    public var at: String?
    public var text: String?
    public var tools: [Tool]?
    public struct Tool: Decodable, Equatable, Sendable {
        public var name: String
        public var summary: String?
    }
}
