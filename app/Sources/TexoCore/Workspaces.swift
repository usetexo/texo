import Foundation
import SQLite3

///
///
public struct Workspace: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var layout: SidebarLayout
    ///
    public var members: Set<String>
    ///
    ///
    ///
    public var webProfile: String?
    ///
    ///
    ///
    public var cwd: String?
    ///
    public var remoteCwds: [String: String]?

    public init(
        id: String = UUID().uuidString,
        name: String,
        layout: SidebarLayout = SidebarLayout(),
        members: Set<String> = [],
        webProfile: String? = nil,
        cwd: String? = nil,
        remoteCwds: [String: String]? = nil
    ) {
        self.id = id
        self.name = name
        self.layout = layout
        self.members = members
        self.webProfile = webProfile
        self.cwd = cwd
        self.remoteCwds = remoteCwds
    }

    ///
    public func defaultCwd(on remote: String? = nil) -> String? {
        let here = remote.map { remoteCwds?[$0] } ?? cwd
        guard let here, !here.isEmpty else { return nil }
        return here
    }

    ///
    public func resolvedCwd(of folder: String?, on remote: String? = nil) -> String? {
        LayoutKernel.context(layout,workspace:self,folder:folder,machine:remote).cwd
    }

    ///
    public func resolvedWebProfile(of folder: String?) -> String? {
        LayoutKernel.context(layout,workspace:self,folder:folder).profile
    }
}

///
///
///
public struct Workspaces: Codable, Equatable, Sendable {
    public private(set) var list: [Workspace]
    public var currentID: String {
        didSet { if index(of: currentID) == nil { currentID = oldValue } }
    }

    private enum CodingKeys: String, CodingKey {
        case list, currentID
    }

    public init(list: [Workspace], currentID: String? = nil) {
        self.list = list
        self.currentID = currentID ?? list.first?.id ?? ""
        normalize()
    }

    /// Accept only the exact result of removing one explicitly selected subtree.
    /// In particular, losing a member or an unrelated workspace is never a deletion.
    public func matchesLastFolderRemoval(from old: Workspaces, removed: Set<String>) -> Bool {
        guard !removed.isEmpty, !hasLayoutContent,
              old.list.allSatisfy({ $0.members.isEmpty && $0.layout.placement.isEmpty }) else { return false }
        let folders = old.list.flatMap(\.layout.folders)
        guard folders.count == removed.count, Set(folders.map(\.id)) == removed,
              let root = folders.first(where: { $0.parent == nil }),
              let owner = old.owner(ofFolder: root.id) else { return false }
        var expected = old
        expected.updateLayout(of: owner) { $0.removeFolder(root.id) }
        return expected == self
    }

    ///
    public var hasLayoutContent: Bool {
        list.contains { !$0.layout.folders.isEmpty || !$0.layout.placement.isEmpty || !$0.members.isEmpty }
    }

    public init() {
        self.init(list: [Workspace(name: Workspaces.firstName)])
    }

    ///
    public static let firstName = "默认"

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        list = try container.decode([Workspace].self, forKey: .list)
        currentID = try container.decode(String.self, forKey: .currentID)
        normalize()
        //
        for i in list.indices { list[i].layout.migrateLegacyMarks() }
    }


    public var current: Workspace {
        get { self[currentID] ?? list[0] }
        set { self[currentID] = newValue }
    }

    public var currentLayout: SidebarLayout {
        get { current.layout }
        set { replaceLayout(newValue, of: currentID) }
    }

    ///
    ///
    ///
    @discardableResult
    public mutating func replaceLayout(_ newValue: SidebarLayout, of id: String) -> Bool {
        guard let i = index(of: id) else { return false }
        guard newValue.businessValue != SidebarLayout()
            || list[i].layout.businessValue == SidebarLayout() else { return false }
        list[i].layout = newValue
        return true
    }

    ///
    public mutating func updateLayout(of id: String, _ body: (inout SidebarLayout) -> Void) {
        guard let i = index(of: id) else { return }
        body(&list[i].layout)
    }

    public func index(of id: String) -> Int? { list.firstIndex { $0.id == id } }

    public func workspace(_ id: String) -> Workspace? { self[id] }

    public subscript(id: String) -> Workspace? {
        get { index(of: id).map { list[$0] } }
        set {
            guard let i = index(of: id), let newValue else { return }
            list[i] = newValue
        }
    }

    public func owner(of session: String) -> String? {
        list.first { $0.members.contains(session) }?.id
    }

    public func owner(ofFolder id: String) -> String? {
        list.first { $0.layout.folder(id) != nil }?.id
    }

    public func owns(_ session: String, in workspace: String? = nil) -> Bool {
        self[workspace ?? currentID]?.members.contains(session) ?? false
    }

    /// Compatibility value adapter; validation and business mutation live in Rust.
    private mutating func applyCore(_ command:[String:Any]) {
        do {self=try LayoutKernel.mutate(self,command:command)}
        catch {preconditionFailure("texo-layout command failed: \(error)")}
    }


    ///
    @discardableResult
    public mutating func adopt(_ session: String, into workspace: String? = nil) -> Bool {
        guard owner(of:session)==nil, let target=self[workspace ?? currentID] else {return false}
        applyCore(["op":"adopt_session","workspace":target.id,"session":session])
        return true
    }

    ///
    public mutating func forget(session: String) {
        applyCore(["op":"forget_session","session":session])
    }

    ///
    ///
    struct Marks {
        var priority: SidebarLayout.Priority
        var tags: Set<String>
        var tagColors: [String: SidebarLayout.TagColor]
        var status: SidebarLayout.Status?
        var suspended: Bool
        var note: SidebarLayout.Note?

        init(of node: String, in layout: SidebarLayout) {
            priority = layout.priorityOf(node)
            tags = layout.tags(of: node)
            tagColors = layout.colors(for: tags)
            status = layout.statusOf(node)
            suspended = layout.isSuspended(node)
            note = layout.note(of: node)
        }

        func apply(to node: String, in layout: inout SidebarLayout) {
            let knownTags = Set(layout.allTags)
            layout.setPriority(priority, for: node)
            layout.setTags(tags, for: node)
            for (tag, color) in tagColors where !knownTags.contains(tag) && layout.tagColors?[tag] == nil {
                layout.setTagColor(color, for: tag)
            }
            layout.setStatus(status, for: node)
            layout.setSuspended(suspended, for: node)
            if let note { layout.setNote(note.text, for: node, at: note.at ?? 0) }
        }
    }

    ///
    public mutating func move(session: String, to workspace: String) {
        guard let from=owner(of:session), from != workspace, self[workspace] != nil else {return}
        applyCore(["op":"move_to_workspace","session":session,"from":from,"to":workspace])
    }

    ///
    ///
    public mutating func move(folder id: String, to workspace: String) {
        guard let from=owner(ofFolder:id), from != workspace, self[workspace] != nil else {return}
        applyCore(["op":"move_folder_to_workspace","folder":id,"from":from,"to":workspace])
    }


    @discardableResult
    public mutating func add(name: String, id: String = UUID().uuidString) -> String {
        applyCore(["op":"create_workspace","id":id,"name":name])
        return id
    }

    ///
    public mutating func setWebProfile(_ token: String?, for id: String) {
        guard self[id] != nil else {return}
        applyCore(["op":"set_workspace_web_profile","workspace":id,"profile":token as Any? ?? NSNull()])
    }

    ///
    public mutating func setCwd(_ path: String?, for id: String, on remote: String? = nil) {
        guard self[id] != nil else {return}
        applyCore(["op":"set_workspace_cwd","workspace":id,"machine":remote ?? "local","cwd":path as Any? ?? NSNull()])
    }

    ///
    public mutating func forgetWebProfile(_ token: String) {
        applyCore(["op":"forget_web_profile","profile":token])
    }

    public mutating func rename(_ id: String, to name: String) {
        let name=name.trimmingCharacters(in:.whitespacesAndNewlines)
        guard self[id] != nil, !name.isEmpty else {return}
        applyCore(["op":"rename_workspace","workspace":id,"name":name])
    }

    ///
    ///
    @discardableResult
    public mutating func remove(_ id: String) -> Bool {
        guard list.count>1, self[id] != nil else {return false}
        applyCore(["op":"delete_workspace","workspace":id])
        return true
    }

    ///
    public func neighbor(_ step: Int) -> String? { neighbor(step, of: currentID) }

    public func neighbor(_ step: Int, of id: String) -> String? {
        guard let i = index(of: id) else { return list.first?.id }
        let target = i + step
        guard list.indices.contains(target) else { return nil }
        return list[target].id
    }

    ///
    private mutating func normalize() {
        if list.isEmpty { list = [Workspace(name: Workspaces.firstName)] }
        if index(of: currentID) == nil { currentID = list[0].id }
        var seen = Set<String>()
        for i in list.indices {
            list[i].layout.dissolveRetiredItems()
            list[i].members = list[i].members.filter {
                !SidebarLayout.looksLikeRetiredItemID($0) && seen.insert($0).inserted
            }
        }
    }
}


/// `$TEXO_HOME/workspaces.json`.
///
public enum WorkspacesStore {
    private struct FolderRecord: Codable {
        var workspace: String
        var folder: SidebarLayout.Folder
    }

    public static func defaultURL() -> URL {
        URL(fileURLWithPath: Paths.root()).appendingPathComponent("workspaces.json")
    }

    public static func loadMigrating(
        from url: URL = defaultURL(),
        legacy: @autoclosure () -> SidebarLayout = SidebarLayoutStore.loadMigrating()
    ) -> Workspaces {
        loadForStartup(from: url, legacy: legacy())
            ?? Workspaces(list: [Workspace(name: Workspaces.firstName, layout: legacy())])
    }

    /// Unlike the compatibility fallback above, nil means the initial layout is
    /// unavailable, not an authoritative empty workspace. Never migrate over an
    /// existing SQLite store that could not be read (including a missing migrated DB).
    public static func loadForStartup(
        from url: URL = defaultURL(),
        legacy: @autoclosure () -> SidebarLayout = SidebarLayoutStore.loadMigrating()
    ) -> Workspaces? {
        if let existing = load(from: url) {
            return existing.hasLayoutContent || storedLayoutHasContent(from: url) == false ? existing : nil
        }
        let dbURL = SQLiteCollections.databaseURL(for: url)
        guard !FileManager.default.fileExists(atPath: dbURL.path),
              !FileManager.default.fileExists(atPath: dbURL.appendingPathExtension("migrated").path)
        else { return nil }
        let migrated = Workspaces(list: [Workspace(name: Workspaces.firstName, layout: legacy())])
        // Notes and other workspace-owned data can exist before the first session
        // or layout edit. Persist that initial identity so the next launch reuses it.
        return save(migrated, to: url) ? migrated : nil
    }

    /// Independent disk witness for an empty projection. Read-only WAL snapshots
    /// do not wait for the ordered writer or acquire SQLite's writer reservation.
    /// nil means unavailable; false requires a readable, imported workspace row.
    public static func storedLayoutHasContent(from url: URL = defaultURL()) -> Bool? {
        let dbURL = SQLiteCollections.databaseURL(for: url)
        guard FileManager.default.fileExists(atPath: dbURL.path) else {
            guard !FileManager.default.fileExists(atPath: dbURL.appendingPathExtension("migrated").path),
                  let data = try? Data(contentsOf: url),
                  let value = try? JSONDecoder().decode(Workspaces.self, from: data) else { return nil }
            return value.hasLayoutContent
        }
        guard let connection = try? ReadOnlySQLite.open(dbURL, busyTimeout: 50) else { return nil }
        defer { sqlite3_close_v2(connection) }
        guard sqlite3_exec(connection, "BEGIN", nil, nil, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_exec(connection, "ROLLBACK", nil, nil, nil) }
        var statement: OpaquePointer?
        defer { if let statement { sqlite3_finalize(statement) } }
        let sql = "SELECT collection,body FROM records WHERE collection IN ('workspace','folder') "
            + "AND EXISTS(SELECT 1 FROM metadata WHERE key='imported') ORDER BY collection"
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return nil }
        var sawWorkspace = false
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return sawWorkspace ? false : nil }
            guard status == SQLITE_ROW, let collection = sqlite3_column_text(statement, 0) else { return nil }
            // Even an orphan folder proves the database is not an empty layout;
            // a partial projection must not discard it and declare readiness.
            if String(cString: collection) == "folder" { return true }
            guard let bytes = sqlite3_column_blob(statement, 1) else { return nil }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
            guard let workspace = try? JSONDecoder().decode(Workspace.self, from: data) else { return nil }
            sawWorkspace = true
            if !workspace.members.isEmpty || !workspace.layout.folders.isEmpty || !workspace.layout.placement.isEmpty { return true }
        }
    }

    public static func load(from url: URL = defaultURL()) -> Workspaces? {
        let dbURL = SQLiteCollections.databaseURL(for: url)
        let marker = dbURL.appendingPathExtension("migrated")
        if FileManager.default.fileExists(atPath: marker.path),
           !FileManager.default.fileExists(atPath: dbURL.path) {
            return nil
        }
        if FileManager.default.fileExists(atPath: dbURL.path) {
            if let loaded = loadFromSQLite(at: dbURL) {
                return loaded
            }
            if FileManager.default.fileExists(atPath: marker.path) {
                return nil
            }
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let decoded = try? JSONDecoder().decode(Workspaces.self, from: data) else {
            try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("corrupt"))
            return nil
        }
        _ = save(decoded, to: url)
        return decoded
    }

    private static func loadFromSQLite(at dbURL: URL) -> Workspaces? {
        do {
            let db = try SQLiteCollections(url: dbURL, kind: "workspaces")
            guard try db.metadata("imported") != nil else { return nil }
            let workspaceRows = try db.rows("workspace")
            let folderRows = try db.rows("folder")
            let decoder = JSONDecoder()
            var list: [Workspace] = []
            var indexByID: [String: Int] = [:]
            for row in workspaceRows {
                let ws = try decoder.decode(Workspace.self, from: row.body)
                indexByID[ws.id] = list.count
                list.append(ws)
            }
            for row in folderRows {
                let record = try decoder.decode(FolderRecord.self, from: row.body)
                if let at = indexByID[record.workspace] {
                    list[at].layout.folders.append(record.folder)
                }
            }
            guard !list.isEmpty else { return nil }
            let currentID = (try db.metadata("currentID")).map { String(decoding: $0, as: UTF8.self) } ?? list[0].id
            return Workspaces(list: list, currentID: currentID)
        } catch {
            NSLog("读取工作区数据库失败：\(error)")
            return nil
        }
    }

    ///
    ///
    public struct Stamp: Equatable, Sendable {
        public var modified: Date
        public var size: Int

        public init(modified: Date, size: Int) {
            self.modified = modified
            self.size = size
        }
    }

    public static func stamp(for url: URL = defaultURL()) -> Stamp? {
        let target = SQLiteCollections.databaseURL(for: url)
        let inspected = FileManager.default.fileExists(atPath: target.path) ? target : url
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: inspected.path),
              let modified = attrs[.modificationDate] as? Date,
              let size = attrs[.size] as? Int
        else { return nil }
        return Stamp(modified: modified, size: size)
    }


    ///
    ///
    ///
    static func stableJSON<T: Encodable>(of value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let raw = try encoder.encode(value)
        guard var object = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            return raw
        }
        object = Self.sortingSets(in: object) as? [String: Any] ?? object
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static let unorderedKeys: Set<String> = [
        "suspended", "todo", "mergedContainers", "rootExternals", "temporary",
    ]

    private static func sortingSets(in value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, item) in dict {
                if unorderedKeys.contains(key), let list = item as? [String] {
                    out[key] = list.sorted()
                } else {
                    out[key] = sortingSets(in: item)
                }
            }
            return out
        }
        if let list = value as? [Any] { return list.map(sortingSets(in:)) }
        return value
    }

    // The last live member may have been archived before startup. Require
    // broker evidence and an exact round trip through durable recovery records.
    private static func recoversArchivedLayout(_ old: Workspaces, from empty: Workspaces,
                                               archived: Set<String>, root: String) -> Bool {
        let members = Set(old.list.flatMap(\.members))
        guard !members.isEmpty, members.isSubset(of: archived),
              members.isSubset(of: ArchiveSessions.ids(root: root)) else { return false }
        let locations = ArchiveSessions.SidebarLocations(root: root)
        var restored = empty
        for id in members {
            guard let record = try? locations.record(for: id) else { return false }
            restored = record.restoring(in: restored)
        }
        return restored == old
    }

    @discardableResult
    public static func save(_ workspaces: Workspaces, to url: URL = defaultURL(),
                            intentionallyRemovedFolders: Set<String> = [], archivedSessions: Set<String> = []) -> Bool {
        //
        //
        if ProcessInfo.processInfo.environment["TEXO_PROBE"] != nil
            || ProcessInfo.processInfo.environment["TEXO_SMOKE"] != nil {
            let path = url.standardizedFileURL.path
            guard path.contains(".texo-probe") else {
                NSLog("[自检] 拦下一次写向真实配置的保存：\(path)")
                return false
            }
        }
        //
        //
        let dbURL = SQLiteCollections.databaseURL(for: url)
        if let old = loadFromSQLite(at: dbURL) ?? (try? JSONDecoder().decode(Workspaces.self, from: Data(contentsOf: url))) {
            if old.hasLayoutContent, !workspaces.hasLayoutContent,
               !workspaces.matchesLastFolderRemoval(from: old, removed: intentionallyRemovedFolders),
               !recoversArchivedLayout(old, from: workspaces, archived: archivedSessions,
                                       root: url.deletingLastPathComponent().path) {
                NSLog("[layout] 拦下一次整份清空：磁盘上有 \(old.list.count) 个工作区含内容，这次写入的 \(workspaces.list.count) 个工作区一个都不含。整份不写。")
                return false
            }
            for was in old.list {
                guard was.layout.folders.count >= 2,
                      let now = workspaces.list.first(where: { $0.id == was.id }),
                      now.layout.folders.isEmpty,
                      !Set(was.layout.folders.map(\.id)).isSubset(of: intentionallyRemovedFolders)
                else { continue }
                NSLog("""
                    [layout] 拦下一次清空：工作区「\(was.name)」原有 \(was.layout.folders.count)                     个文件夹、\(was.layout.placement.count) 条位置，这次写入一个不剩。整份不写。
                    """)
                return false
            }
        }

        do {
            let db = try SQLiteCollections(url: dbURL, kind: "workspaces")
            try db.transaction {
                let existingWorkspaces = Set(try db.rows("workspace").map(\.key))
                let existingFolders = Set(try db.rows("folder").map(\.key))
                try db.setMetadata("currentID", Data(workspaces.currentID.utf8))
                var keptWorkspaces = Set<String>()
                var keptFolders = Set<String>()
                for (index, workspace) in workspaces.list.enumerated() {
                    var wsOnly = workspace
                    wsOnly.layout.folders = []
                    let wsData = try Self.stableJSON(of: wsOnly)
                    try db.put("workspace", workspace.id, wsData, position: Int64(index))
                    keptWorkspaces.insert(workspace.id)
                    for (folderIndex, folder) in workspace.layout.folders.enumerated() {
                        let folderData = try Self.stableJSON(of: FolderRecord(workspace: workspace.id, folder: folder))
                        try db.put("folder", folder.id, folderData, position: Int64(folderIndex))
                        keptFolders.insert(folder.id)
                    }
                }
                for removed in existingWorkspaces.subtracting(keptWorkspaces) {
                    try db.remove("workspace", removed)
                }
                for removed in existingFolders.subtracting(keptFolders) {
                    try db.remove("folder", removed)
                }
                try db.setMetadata("imported", Data("1".utf8))
            }
            return true
        } catch {
            NSLog("保存工作区失败：\(error)")
            return false
        }
    }
}
