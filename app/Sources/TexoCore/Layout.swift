import Foundation

///
///
public enum BindingOwner: Equatable, Hashable, Sendable {
    case folder(String)
    case workspace(String)

    public var id: String {
        switch self {
        case let .folder(id), let .workspace(id): id
        }
    }
}

///
///
///
public enum NodeKind: Int, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case folder = 0
    case session = 2
}

///
///
public struct SidebarLayout: Codable, Equatable, Sendable {
    ///
    ///
    public struct Folder: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var parent: String?
        public var order: Int
        public var collapsed: Bool
        ///
        ///
        public var cwd: String?
        ///
        ///
        ///
        public var remoteCwds: [String: String]?
        ///
        ///
        ///
        ///   See [`Workspace.webProfile`].
        ///
        ///
        public var webProfile: String?

        ///
        public var bound: [BoundDirectory] {
            var out: [BoundDirectory] = []
            if let cwd { out.append(BoundDirectory(remote: nil, path: cwd)) }
            for (name, path) in (remoteCwds ?? [:]).sorted(by: { $0.key < $1.key }) {
                out.append(BoundDirectory(remote: name, path: path))
            }
            return out
        }

        public init(
            id: String, name: String, parent: String? = nil, order: Int = 0,
            collapsed: Bool = false, cwd: String? = nil,
            remoteCwds: [String: String]? = nil, webProfile: String? = nil
        ) {
            self.id = id
            self.name = name
            self.parent = parent
            self.order = order
            self.collapsed = collapsed
            self.cwd = cwd
            self.remoteCwds = remoteCwds
            self.webProfile = webProfile
        }
    }

    ///
    public enum Priority: Int, Codable, Equatable, Sendable, CaseIterable {
        case none = 0
        case low = 1
        case normal = 2
        case high = 3

        public var label: String {
            switch self {
            case .none: L10n.tr("None")
            case .low: "Low"
            case .normal: "Medium"
            case .high: "High"
            }
        }

        ///
        ///
        public var sortWeight: Int {
            switch self {
            case .low: 0
            case .none: 1
            case .normal: 2
            case .high: 3
            }
        }
    }

    ///
    ///
    ///
    public enum Status: String, Codable, Equatable, Sendable, CaseIterable {
        case todo
        case doing
        case waiting
        case done

        public var label: String {
            switch self {
            case .todo: "To-dos"
            case .doing: L10n.tr("In progress")
            case .waiting: L10n.tr("Waiting")
            case .done: "Done"
            }
        }

        ///
        public var next: Status {
            switch self {
            case .todo: .doing
            case .doing: .done
            case .waiting: .done
            case .done: .todo
            }
        }
    }

    ///
    public struct Note: Codable, Equatable, Sendable {
        public var text: String
        ///
        public var at: Double?

        public init(text: String, at: Double? = nil) {
            self.text = text
            self.at = at
        }
    }

    public var folders: [Folder] = []
    public var priority: [String: Priority] = [:]
    ///
    ///
    ///
    public var tags: [String: Set<String>]?
    public var tagColors: [String: String]?

    public enum TagColor: String, Codable, Equatable, Sendable, CaseIterable {
        case red, orange, yellow, green, teal, blue, purple, pink

        public var label: String {
            switch self {
            case .red: L10n.tr("Red")
            case .orange: L10n.tr("Orange")
            case .yellow: L10n.tr("Yellow")
            case .green: L10n.tr("Green")
            case .teal: L10n.tr("Teal")
            case .blue: L10n.tr("Blue")
            case .purple: L10n.tr("Purple")
            case .pink: L10n.tr("Pink")
            }
        }
    }
    ///
    ///
    ///
    public var notes: [String: Note]?
    ///
    ///
    ///
    ///
    ///
    public var suspended: Set<String>?
    ///
    ///
    ///
    ///
    ///
    ///
    public var status: [String: String]?
    ///
    ///
    public var marks: [String: String]?

    ///
    public var todo: Set<String>?

    ///
    public var placement: [String: String] = [:]
    public var temporary: Set<String>?

    public func isTemporary(_ id: String) -> Bool {
        placement[id] == nil && temporary?.contains(id) == true
    }

    public mutating func setTemporary(_ value: Bool, for id: String) {
        applyCore(["op":"set_temporary","session":id,"temporary":value])
    }
    ///
    public var order: [String: Int] = [:]
    ///
    ///
    ///
    public var mergedContainers: Set<String>?
    ///
    ///
    ///
    public var externalMembers:Set<String>?
    public var rootExternals: Set<String>?
    ///
    ///
    ///
    public var rightPane: String?
    ///
    public var rightPaneFraction: Double?

    public static let rightPaneFractionRange: ClosedRange<Double> = 0.2 ... 0.7
    public static let defaultRightPaneFraction: Double = 0.42

    public var resolvedRightPaneFraction: Double {
        let value = rightPaneFraction ?? Self.defaultRightPaneFraction
        return min(max(value, Self.rightPaneFractionRange.lowerBound),
                   Self.rightPaneFractionRange.upperBound)
    }

    public init() {}

    private mutating func applyCore(_ command:[String:Any]) {
        do { self=try LayoutKernel.mutate(self,command:command) }
        catch { preconditionFailure("texo-layout command failed: \(error)") }
    }


    public func folder(_ id: String) -> Folder? { folders.first { $0.id == id } }

    public func priorityOf(_ session: String) -> Priority { priority[session] ?? .none }

    public func effectivePriority(
        ofSession session: String, parentOf: (String) -> String? = { _ in nil },
        ancestorPriority: ((String) -> Priority)? = nil
    ) -> Priority {
        let own = priorityOf(session)
        if own != .none { return own }
        var ancestor = parentOf(session)
        var ancestors: Set<String> = [session]
        while let id = ancestor, ancestors.count <= 64, ancestors.insert(id).inserted {
            let priority = ancestorPriority?(id) ?? priorityOf(id)
            if priority != .none { return priority }
            ancestor = parentOf(id)
        }
        var current = placement[session]
        var visited: Set<String> = []
        while let folderID = current, visited.insert(folderID).inserted, visited.count <= 64 {
            let folderPriority = priorityOf(folderID)
            if folderPriority != .none { return folderPriority }
            current = folder(folderID)?.parent
        }
        return .none
    }

    public mutating func setPriority(_ value: Priority, for session: String) {
        applyCore(["op":"set_priority","session":session,"value":value == .none ? NSNull() : value.rawValue as Any])
    }


    ///
    public func statusOf(_ node: String) -> Status? {
        status?[node].flatMap(Status.init(rawValue:))
    }

    public mutating func setStatus(_ value: Status?, for node: String) {
        applyCore(["op":"set_status","session":node,"status":value?.rawValue as Any? ?? NSNull()])
    }

    public mutating func advanceStatus(_ node: String) {
        setStatus(statusOf(node)?.next ?? .doing, for: node)
    }


    public func isSuspended(_ session: String) -> Bool { suspended?.contains(session) ?? false }

    public mutating func setSuspended(_ value: Bool, for session: String) {
        applyCore(["op":"set_suspended","session":session,"suspended":value])
    }

    public mutating func toggleSuspended(_ session: String) {
        setSuspended(!isSuspended(session), for: session)
    }


    public func tags(of session: String) -> Set<String> { tags?[session] ?? [] }

    public func tagColor(_ tag: String) -> TagColor? {
        tagColors?[tag].flatMap(TagColor.init(rawValue:))
    }

    public func colors(for tags: Set<String>) -> [String: TagColor] {
        Dictionary(uniqueKeysWithValues: tags.compactMap { tag in
            tagColor(tag).map { (tag, $0) }
        })
    }

    public mutating func setTagColor(_ color: TagColor?, for raw: String) {
        guard let tag=Self.normalizedTag(raw) else {return}
        applyCore(["op":"set_tag_color","tag":tag,"color":color?.rawValue as Any? ?? NSNull()])
    }

    public var allTags: [String] {
        Set((tags ?? [:]).values.flatMap { $0 }).sorted { $0.localizedCompare($1) == .orderedAscending }
    }

    ///
    public static func normalizedTag(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public mutating func setTags(_ value: Set<String>, for session: String) {
        applyCore(["op":"set_tags","session":session,"tags":value.compactMap(Self.normalizedTag).sorted()])
    }

    public mutating func addTags(_ value: Set<String>, to session: String) {
        setTags(tags(of: session).union(value), for: session)
    }

    public mutating func toggleTag(_ raw: String, for session: String) {
        guard let tag = Self.normalizedTag(raw) else { return }
        var current = tags(of: session)
        if current.contains(tag) { current.remove(tag) } else { current.insert(tag) }
        setTags(current, for: session)
    }

    ///
    public mutating func forgetTag(_ raw: String) {
        guard let tag=Self.normalizedTag(raw) else {return}
        applyCore(["op":"forget_tag","tag":tag])
    }


    public func note(of session: String) -> Note? { notes?[session] }

    public func noteText(of session: String) -> String { notes?[session]?.text ?? "" }

    ///
    ///
    public mutating func setNote(
        _ raw: String?, for session: String, at now: Double = Date().timeIntervalSince1970
    ) {
        applyCore(["op":"set_note","node":session,"text":raw as Any? ?? NSNull(),"at":now])
    }

    ///
    ///
    ///
    public mutating func migrateLegacyMarks() {
        var folded: [String: Priority] = [:]
        for (session, raw) in marks ?? [:] {
            switch raw {
            case "todo": folded[session] = .normal
            case "suspended": folded[session] = .low
            default: break
            }
        }
        for session in todo ?? [] where folded[session] == nil { folded[session] = .normal }

        for (session, value) in folded where priority[session] == nil {
            priority[session] = value
        }
        marks = nil
        todo = nil
    }

    ///
    public struct BoundDirectory: Equatable, Sendable, Identifiable {
        public let remote: String?
        public let path: String

        public var id: String { "\(remote ?? "")\u{1}\(path)" }

        ///
        public var label: String {
            let last = (path as NSString).lastPathComponent
            return remote.map { "\($0):\(last)" } ?? last
        }
    }

    public func children(of parent: String?) -> [Folder] {
        folders.filter { $0.parent == parent }.sorted { (rank(of: $0), $0.name) < (rank(of: $1), $1.name) }
    }


    public static let rootContainerKey = ""

    ///
    static let bandStride = 1 << 20
    ///
    static let unranked = bandStride - 1
    static let trailing = Int.max / 2

    public func isMerged(container: String?) -> Bool {
        mergedContainers?.contains(container ?? Self.rootContainerKey) ?? false
    }

    ///
    public func rank(of id: String, kind: NodeKind, in container: String?) -> Int {
        let stored = kind == .folder ? folder(id)?.order : order[id]
        guard !isMerged(container: container) else { return stored ?? Self.trailing }
        return (stored ?? Self.unranked) + kind.rawValue * Self.bandStride
    }

    func rank(of folder: Folder) -> Int {
        rank(of: folder.id, kind: .folder, in: folder.parent)
    }

    ///
    func endOrder(in container: String?, kind: NodeKind = .folder) -> Int {
        var maximum = -1
        for folder in folders where folder.parent == container {
            maximum = max(maximum, folder.order)
        }
        guard isMerged(container: container) else { return maximum + 1 }
        for (id, value) in order where placement[id] == container && folder(id) == nil {
            maximum = max(maximum, value)
        }
        return maximum + 1
    }

    public struct Sibling: Equatable, Sendable {
        public let id: String
        public let kind: NodeKind

        public init(id: String, kind: NodeKind) {
            self.id = id
            self.kind = kind
        }
    }

    ///
    public func orderedChildren(in container: String?, sessions: [String] = []) -> [Sibling] {
        var rows: [(Sibling, Int, Int)] = []   // (sibling, position, tie-breaking order)
        for folder in folders where folder.parent == container {
            rows.append((Sibling(id: folder.id, kind: .folder), rank(of: folder), 0))
        }
        for (position, id) in sessions.enumerated() where placement[id] == container {
            rows.append((
                Sibling(id: id, kind: .session), rank(of: id, kind: .session, in: container), position
            ))
        }
        return rows.sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
            if lhs.0.kind != rhs.0.kind { return lhs.0.kind.rawValue < rhs.0.kind.rawValue }
            if lhs.0.kind == .folder {
                return (self.folder(lhs.0.id)?.name ?? "") < (self.folder(rhs.0.id)?.name ?? "")
            }
            return lhs.2 < rhs.2
        }.map(\.0)
    }

    ///
    ///
    ///
    public func resolvedCwd(of folder: String?, on remote: String? = nil) -> String? {
        LayoutKernel.context(self,folder:folder,machine:remote).cwd
    }

    ///
    ///
    public func declaredWebProfile(of folder: String?) -> String? {
        LayoutKernel.context(self,folder:folder).declaredProfile
    }

    ///
    public func isWithin(_ candidate: String, _ ancestor: String) -> Bool {
        var seen = Set<String>()
        var current: String? = candidate
        while let id = current {
            if id == ancestor { return true }
            guard seen.insert(id).inserted else { return true }
            current = folder(id)?.parent
        }
        return false
    }


    @discardableResult
    public mutating func addFolder(name: String, parent: String? = nil, id: String = UUID().uuidString, cwd: String? = nil) -> String {
        var command: [String: Any] = ["op":"create_folder","id":id,"name":name,"parent":parent as Any? ?? NSNull()]
        if let cwd { command["cwd"] = cwd }
        applyCore(command)
        return id
    }

    public mutating func rename(_ id: String, to name: String) {
        guard folder(id) != nil else {return}
        applyCore(["op":"rename_folder","folder":id,"name":name])
    }

    public mutating func setCwd(_ path: String?, for id: String, on remote: String? = nil) {
        guard folder(id) != nil else {return}
        let trimmed=path?.trimmingCharacters(in:.whitespacesAndNewlines)
        let value:Any=(trimmed?.isEmpty ?? true) ? NSNull() : trimmed!
        if let remote {applyCore(["op":"set_folder_remote_cwd","folder":id,"machine":remote,"cwd":value])}
        else {applyCore(["op":"set_folder_cwd","folder":id,"cwd":value])}
    }

    ///
    public mutating func setWebProfile(_ token: String?, for id: String) {
        guard folder(id) != nil else {return}
        applyCore(["op":"set_folder_web_profile","folder":id,"profile":token as Any? ?? NSNull()])
    }

    public mutating func forgetWebProfile(_ token: String) {
        for i in folders.indices where folders[i].webProfile == token {
            folders[i].webProfile = nil
        }
    }

    public mutating func toggleCollapsed(_ id: String) {
        guard let i = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[i].collapsed.toggle()
    }

    ///
    ///
    public mutating func reveal(_ id: String) {
        var current: String? = id
        for _ in 0 ... folders.count {
            guard let node = current, let i = folders.firstIndex(where: { $0.id == node }) else { return }
            folders[i].collapsed = false
            current = folders[i].parent
        }
    }

    ///
    ///
    public func removalImpact(of id: String) -> (folders: Int, contents: Int) {
        let doomed = subtree(of: id)
        let contents = placement.values.filter { doomed.contains($0) }.count
        return (doomed.count - 1, contents)
    }

    private func subtree(of id: String) -> Set<String> {
        var doomed: Set<String> = [id]
        var frontier = [id]
        while let current = frontier.popLast() {
            for child in folders where child.parent == current {
                if doomed.insert(child.id).inserted { frontier.append(child.id) }
            }
        }
        return doomed
    }

    ///
    @discardableResult
    public mutating func removeFolder(_ id: String) -> [String] {
        guard folder(id) != nil else {return []}
        let doomed=subtree(of:id)
        let displaced=placement.filter {doomed.contains($0.value)}.map(\.key)
        applyCore(["op":"delete_folder_tree","folder":id])
        return displaced
    }

    ///
    ///
    ///
    ///
    @discardableResult
    public mutating func move(
        _ id: String, kind: NodeKind, to container: String?, index: Int,
        among siblings: [Sibling], temporary: Bool = false
    ) -> Bool {
        guard kind != .folder || folder(id) != nil else {return false}
        if let container, kind == .folder, folder(container) == nil || isWithin(container,id) {return false}
        let rows=siblings.filter {$0.id != id}
        let at=min(max(index,0),rows.count)
        // Root saved and temporary rows have separate order axes. Translate the
        // UI's visible index before Core validates and commits the entire move.
        func onAxis(_ row: Sibling) -> Bool {
            row.kind == .folder ? !temporary : isTemporary(row.id) == temporary
        }
        let after = rows.prefix(at).last(where: onAxis)?.id
        let command:[String:Any]=["op":"place_node","node":id,"kind":kind == .folder ? "folder":"session",
            "parent":container as Any? ?? NSNull(),"after":after as Any? ?? NSNull(),
            "temporary":temporary,"siblings":rows.filter(onAxis).map(\.id)]
        do {self=try LayoutKernel.mutate(self,command:command,members:Set(rows.filter {$0.kind == .session}.map(\.id)).union(kind == .session ? [id]:[]));return true}
        catch {return false}
    }

    ///
    @discardableResult
    public mutating func move(
        _ id: String, kind: NodeKind, to container: String?, index: Int,
        sessions: [String] = [], temporary: Bool = false
    ) -> Bool {
        move(
            id, kind: kind, to: container, index: index,
            among: orderedChildren(in: container, sessions: sessions), temporary: temporary
        )
    }

    /// Moves a node and, when a session changes folder or temporary status,
    /// moves its attached descendants along into the same destination container.
    @discardableResult
    public mutating func moveWithDescendants(
        _ id: String,
        kind: NodeKind,
        to container: String?,
        index: Int,
        sessions ordered: [String],
        attachedDescendants: [String],
        temporary: Bool = false
    ) -> [String] {
        let previousContainer = kind == .folder ? folder(id)?.parent : placement[id]
        let previousTemporary = kind == .session && isTemporary(id)
        var next = self
        var seenOrdered = Set(ordered)
        var allOrdered = ordered
        for descendant in attachedDescendants where seenOrdered.insert(descendant).inserted {
            allOrdered.append(descendant)
        }
        guard next.move(
            id, kind: kind, to: container, index: index,
            among: next.orderedChildren(in: container, sessions: allOrdered), temporary: temporary
        ) else { return [] }
        var moved = [id]
        if kind == .session && (previousContainer != container || previousTemporary != temporary)
            && !attachedDescendants.isEmpty {
            var anchorID = id
            for childID in attachedDescendants where childID != id {
                let siblings = next.orderedChildren(in: container, sessions: allOrdered)
                let rows = siblings.filter { $0.id != childID }
                let childIndex = rows.firstIndex(where: { $0.id == anchorID }).map { $0 + 1 } ?? rows.count
                if next.move(
                    childID, kind: .session, to: container, index: childIndex,
                    among: siblings, temporary: temporary
                ) {
                    moved.append(childID)
                    anchorID = childID
                }
            }
        }
        self = next
        return moved
    }


    ///
    public func isArranged(external id: String) -> Bool {
        placement[id] != nil || rootExternals?.contains(id) == true
    }

    ///
    public mutating func arrange(external id: String, atRoot: Bool) {
        applyCore(["op":"arrange_external","session":id,"at_root":atRoot])
    }

    ///
    ///
    public mutating func unarrange(external id: String) {
        applyCore(["op":"unarrange_external","session":id])
    }

    public mutating func forget(session id: String) {
        applyCore(["op":"forget_node","session":id])
    }


    ///
    ///
    ///
    @discardableResult
    public mutating func dissolveRetiredItems() -> Bool {
        let folderIDs = Set(folders.map(\.id))
        func retiredID(_ id: String) -> Bool {
            !folderIDs.contains(id) && Self.looksLikeRetiredItemID(id)
        }
        var retired = Set<String>()
        var keyed = Set(placement.keys).union(placement.values).union(order.keys).union(priority.keys)
        keyed.formUnion(folders.compactMap(\.parent))
        keyed.formUnion((tags ?? [:]).keys)
        keyed.formUnion((status ?? [:]).keys)
        keyed.formUnion((notes ?? [:]).keys)
        keyed.formUnion(suspended ?? [])
        keyed.formUnion(mergedContainers ?? [])
        for id in keyed where retiredID(id) { retired.insert(id) }
        guard !retired.isEmpty else { return false }

        ///
        func lift(_ start: String) -> (container: String?, slot: Int?) {
            var current: String? = start
            var outermost = start
            var seen = Set<String>()
            while let id = current, retired.contains(id) {
                guard seen.insert(id).inserted else { return (nil, nil) }
                outermost = id
                current = placement[id]
            }
            return (current, isMerged(container: current) ? order[outermost] : nil)
        }

        for i in folders.indices {
            guard let from = folders[i].parent, retired.contains(from) else { continue }
            let (to, slot) = lift(from)
            folders[i].parent = to
            if let slot { folders[i].order = slot }
        }
        for (key, from) in placement where retired.contains(from) && !retired.contains(key) {
            let (to, slot) = lift(from)
            if let to {
                placement[key] = to
            } else {
                placement.removeValue(forKey: key)
                if key.hasPrefix("external:") { arrange(external: key, atRoot: true) }
            }
            if let slot { order[key] = slot }
        }

        for id in retired {
            placement.removeValue(forKey: id)
            order.removeValue(forKey: id)
            priority.removeValue(forKey: id)
            setTags([], for: id)
            setStatus(nil, for: id)
            setNote(nil, for: id)
            setSuspended(false, for: id)
            mergedContainers?.remove(id)
            if rightPane == id { rightPane = nil }
        }
        if mergedContainers?.isEmpty == true { mergedContainers = nil }
        return true
    }

    public static func looksLikeRetiredItemID(_ id: String) -> Bool {
        guard id.count == 36, id == id.lowercased(), let uuid = UUID(uuidString: id) else {
            return false
        }
        return uuid.uuidString.lowercased() == id
    }
}


public enum SidebarLayoutStore {
    ///
    ///
    ///
    public static func defaultURL() -> URL {
        URL(fileURLWithPath: Paths.root()).appendingPathComponent("layout.json")
    }

    public static func legacyURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("coai-context/layout.json")
    }

    ///
    ///
    ///
    @discardableResult
    public static func migrateIfNeeded(
        to url: URL = defaultURL(),
        from explicitLegacy: URL? = nil,
        environment: [String:String] = ProcessInfo.processInfo.environment,
        defaultLegacy: () -> URL = legacyURL
    ) -> Bool {
        if explicitLegacy == nil {
            let standard=URL(fileURLWithPath:Paths.root(texoHome:nil,home:environment["HOME"])).standardizedFileURL
            let configured=environment["TEXO_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath:$0).standardizedFileURL }
            guard (configured?.path ?? standard.path) == standard.path,
                  url.deletingLastPathComponent().standardizedFileURL.path == standard.path else {return false}
        }
        // Do not even resolve/probe the real legacy location for another identity.
        let legacy=explicitLegacy ?? defaultLegacy()
        let fm = FileManager.default
        guard !fm.fileExists(atPath: url.path), fm.fileExists(atPath: legacy.path) else {
            return false
        }
        do {
            try fm.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try fm.copyItem(at: legacy, to: url)
            NSLog("侧边栏布局从 \(legacy.path) 搬到了 \(url.path)")
            return true
        } catch {
            NSLog("搬运侧边栏布局失败：\(error)")
            return false
        }
    }

    public static func loadMigrating() -> SidebarLayout {
        migrateIfNeeded()
        return load()
    }

    public static func load(from url: URL = defaultURL()) -> SidebarLayout {
        guard let data = try? Data(contentsOf: url) else { return SidebarLayout() }
        guard var layout = try? JSONDecoder().decode(SidebarLayout.self, from: data) else {
            try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("corrupt"))
            return SidebarLayout()
        }
        layout.migrateLegacyMarks()
        return layout
    }

    public static func save(_ layout: SidebarLayout, to url: URL = defaultURL()) {
        if ProcessInfo.processInfo.environment["TEXO_PROBE"] != nil
            || ProcessInfo.processInfo.environment["TEXO_SMOKE"] != nil {
            guard url.standardizedFileURL.path.contains(".texo-probe") else {
                NSLog("[自检] 拦下一次写向真实布局的保存：\(url.path)")
                return
            }
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(layout)
            let tmp = url.appendingPathExtension("\(ProcessInfo.processInfo.processIdentifier).tmp")
            try data.write(to: tmp)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } catch {
            NSLog("保存侧边栏布局失败：\(error)")
        }
    }
}
