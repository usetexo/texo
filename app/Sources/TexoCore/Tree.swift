import Foundation

///
///
public struct ExternalRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let createdAt: UInt64
    ///
    public let container: String?

    public init(id: String, title: String, createdAt: UInt64, container: String?) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.container = container
    }
}

public enum TreeNode: Identifiable, Equatable, Sendable {
    case folder(SidebarLayout.Folder, children: [TreeNode])
    case session(Session)
    ///
    case change(FileChange, session: String)
    case subagent(AgentBackgroundTask, session: String)
    ///
    case external(ExternalRow)

    public var id: String {
        switch self {
        case let .folder(f, _): "f:" + f.id
        case let .session(s): "s:" + s.id
        //
        case let .change(c, session): "c:" + session + ":" + (c.repoRoot ?? "") + ":" + c.path
        case let .subagent(task, session): "a:" + session + ":" + task.id
        case let .external(x): "x:" + x.id
        }
    }

    public var children: [TreeNode] {
        switch self {
        case let .folder(_, children): children
        case .session, .change, .subagent, .external: []
        }
    }

    public var isFolder: Bool {
        if case .folder = self { return true }
        return false
    }

    public var canContain: Bool { isFolder }
}

///
public enum SortMode: String, Codable, CaseIterable, Sendable {
    case manual
    case priority
    case recent
    case name

    public var label: String {
        switch self {
        case .manual: L10n.tr("Manual order")
        case .priority: "Priority"
        case .recent: L10n.tr("Recent")
        case .name: "Name"
        }
    }
}

public struct SessionFilter: Codable, Equatable, Sendable {
    public var text: String = ""
    ///
    public var onlyAttention: Bool = false
    public var onlyAgents: Bool = false {
        didSet { if onlyAgents { onlyWeb = false } }
    }
    public var onlyWeb: Bool = false {
        didSet { if onlyWeb { onlyAgents = false } }
    }
    ///
    ///
    public var onlyPriority: SidebarLayout.Priority?
    ///
    ///
    public var onlyStatus: SidebarLayout.Status?
    ///
    ///
    ///
    public var tags: Set<String> = []
    public var onlySuspended: Bool = false
    ///
    ///
    public var hideSuspended: Bool = false
    public var showArchived: Bool = false

    public var isActive: Bool {
        !text.isEmpty || onlyAttention || onlyAgents || onlyWeb || onlyPriority != nil || showArchived
            || onlyStatus != nil || !tags.isEmpty || onlySuspended || hideSuspended
    }
    ///
    public var narrowsResults: Bool {
        !text.isEmpty || onlyAttention || onlyAgents || onlyWeb || onlyPriority != nil
            || onlyStatus != nil || onlySuspended || hideSuspended
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        onlyAttention = try c.decodeIfPresent(Bool.self, forKey: .onlyAttention) ?? false
        onlyAgents = try c.decodeIfPresent(Bool.self, forKey: .onlyAgents) ?? false
        onlyWeb = try c.decodeIfPresent(Bool.self, forKey: .onlyWeb) ?? false
        if onlyWeb { onlyAgents = false }
        onlyPriority = (try? c.decodeIfPresent(SidebarLayout.Priority.self, forKey: .onlyPriority))
            .flatMap { $0 }
        onlyStatus = (try? c.decodeIfPresent(SidebarLayout.Status.self, forKey: .onlyStatus))
            .flatMap { $0 }
        tags = try c.decodeIfPresent(Set<String>.self, forKey: .tags) ?? []
        onlySuspended = try c.decodeIfPresent(Bool.self, forKey: .onlySuspended) ?? false
        hideSuspended = try c.decodeIfPresent(Bool.self, forKey: .hideSuspended) ?? false
        showArchived = try c.decodeIfPresent(Bool.self, forKey: .showArchived) ?? false
    }

    ///
    public func statusMatches(_ status: SidebarLayout.Status?) -> Bool {
        guard let onlyStatus else { return true }
        return status == onlyStatus
    }

    public func matches(
        _ session: Session, priority: SidebarLayout.Priority, tags sessionTags: Set<String>,
        suspended: Bool
    ) -> Bool {
        if session.archived, !showArchived { return false }
        if hideSuspended, suspended { return false }
        if onlySuspended, !suspended { return false }
        if onlyAttention, !session.wantsAttention { return false }
        if onlyAgents, !session.isAgentSession { return false }
        if onlyWeb {
            guard case .web = session.kind else { return false }
        }
        if let onlyPriority, priority != onlyPriority { return false }
        if !tags.isEmpty, !tags.isSubset(of: sessionTags) { return false }
        if !text.isEmpty, !session.displayName.localizedCaseInsensitiveContains(text) {
            return false
        }
        return true
    }
}

public enum Tree {
    ///
    ///
    public static func build(
        layout: SidebarLayout,
        sessions: [Session],
        externals: [ExternalRow] = [],
        sort: SortMode = .manual,
        filter: SessionFilter = SessionFilter(),
        documents: [String: [Session]] = [:]
    ) -> [TreeNode] {
        //
        let filteredSessions = sessions.filter {
            !$0.isTUIViewHelper && filter.matches(
                $0, priority: layout.priorityOf($0.id), tags: layout.tags(of: $0.id),
                suspended: layout.isSuspended($0.id)
            ) && filter.statusMatches(layout.statusOf($0.id))
        }

        let visibleSessions = Set(filteredSessions.map(\.id))
        let nestedDocuments = Set(documents.flatMap { parent, documents in
            visibleSessions.contains(parent) ? documents.map(\.id) : []
        })
        let sessions = filteredSessions.filter { !nestedDocuments.contains($0.id) }
        let knownFolders = Set(layout.folders.map(\.id))

        var byFolder: [String?: [Session]] = [:]
        for session in sessions {
            let folder = layout.placement[session.id]
            byFolder[folder.flatMap { knownFolders.contains($0) ? $0 : nil }, default: []]
                .append(session)
        }

        var externalsByContainer: [String?: [ExternalRow]] = [:]
        for row in externals {
            guard let container = row.container else {
                externalsByContainer[nil, default: []].append(row)
                continue
            }
            //
            guard knownFolders.contains(container) else { continue }
            externalsByContainer[container, default: []].append(row)
        }


        /// See [`SidebarLayout.rank(of:kind:in:)`].
        func rank(_ node: TreeNode, in container: String?) -> Int {
            switch node {
            case let .folder(folder, _): layout.rank(of: folder.id, kind: .folder, in: container)
            case let .session(session): layout.rank(of: session.id, kind: .session, in: container)
            // See [`DragPayload.kind`].
            case let .external(row): layout.rank(of: row.id, kind: .session, in: container)
            case .change, .subagent: SidebarLayout.trailing
            }
        }

        func kindOf(_ node: TreeNode) -> Int {
            switch node {
            case .folder: NodeKind.folder.rawValue
            case .session, .change, .subagent, .external: NodeKind.session.rawValue
            }
        }

        func displayName(_ node: TreeNode) -> String {
            switch node {
            case let .folder(folder, _): folder.name
            case let .session(session): session.displayName
            case let .change(change, _): change.path
            case let .subagent(task, _): task.displayTitle
            case let .external(row): row.title
            }
        }

        func priorityWeight(_ node: TreeNode) -> Int {
            switch node {
            case .folder: SidebarLayout.Priority.none.sortWeight
            case let .session(session): layout.priorityOf(session.id).sortWeight
            case let .external(row): layout.priorityOf(row.id).sortWeight
            case .change, .subagent: SidebarLayout.Priority.none.sortWeight
            }
        }

        ///
        func recency(_ node: TreeNode) -> UInt64 {
            switch node {
            case let .session(session): session.createdAt
            case let .external(row): row.createdAt
            case .change, .subagent: 0
            case let .folder(_, children): children.map(recency).max() ?? 0
            }
        }

        ///
        func sortChildren(_ nodes: [TreeNode], in container: String?) -> [TreeNode] {
            guard nodes.count > 1 else { return nodes }
            func manualKey(_ node: TreeNode) -> (Int, Int, String, UInt64, String) {
                let leaf: UInt64? = switch node {
                case let .session(one): one.createdAt
                case let .external(one): one.createdAt
                default: nil
                }
                return (
                    rank(node, in: container), kindOf(node),
                    leaf == nil ? displayName(node) : "",
                    leaf ?? 0, node.id
                )
            }
            switch sort {
            case .manual:
                return nodes.sorted { manualKey($0) < manualKey($1) }
            case .priority:
                return nodes.sorted {
                    let (a, b) = (priorityWeight($0), priorityWeight($1))
                    if a != b { return a > b }
                    return manualKey($0) < manualKey($1)
                }
            case .recent:
                return nodes.sorted {
                    let (a, b) = (recency($0), recency($1))
                    if a != b { return a > b }
                    return manualKey($0) < manualKey($1)
                }
            case .name:
                return nodes.sorted {
                    let result = displayName($0).localizedCompare(displayName($1))
                    return result == .orderedSame ? $0.id < $1.id : result == .orderedAscending
                }
            }
        }

        var visited = Set<String>()

        func node(for folder: SidebarLayout.Folder) -> TreeNode {
            visited.insert(folder.id)
            return .folder(folder, children: children(of: folder.id))
        }

        func children(of container: String?) -> [TreeNode] {
            let folders = layout.children(of: container)
                .filter { !visited.contains($0.id) }
                .map(node(for:))
            let sessions = (byFolder[container] ?? []).map(TreeNode.session)
            let externals = (externalsByContainer[container] ?? []).map(TreeNode.external)
            return sortChildren(folders + sessions + externals, in: container)
        }

        let roots = children(of: nil)

        //
        var rescuedNodes: [TreeNode] = []
        for folder in layout.folders where !visited.contains(folder.id) {
            rescuedNodes.append(node(for: folder))
        }

        let all = roots + rescuedNodes
        let visible = filter.narrowsResults ? all.compactMap(pruneEmpty) : all
        func isTemporary(_ node: TreeNode) -> Bool {
            if case let .session(session) = node { return layout.isTemporary(session.id) }
            return false
        }
        return visible.filter { !isTemporary($0) } + visible.filter(isTemporary)
    }

    private static func pruneEmpty(_ node: TreeNode) -> TreeNode? {
        switch node {
        case let .folder(folder, children):
            let kept = children.compactMap(pruneEmpty)
            return kept.isEmpty ? nil : .folder(folder, children: kept)
        case .session, .change, .subagent, .external:
            return node
        }
    }

    ///
    ///
    public static func externalIDs(in nodes: [TreeNode]) -> Set<String> {
        var out: Set<String> = []
        func walk(_ nodes: [TreeNode]) {
            for node in nodes {
                if case let .external(row) = node { out.insert(row.id) }
                walk(node.children)
            }
        }
        walk(nodes)
        return out
    }

    ///
    /// - Parameters:
    public static func rows(
        _ nodes: [TreeNode],
        expanded: Set<String> = [],
        changes: [String: [FileChange]] = [:],
        documents: [String: [Session]] = [:],
        documentExpansion: [String: Bool] = [:],
        subagents: [String: [AgentBackgroundTask]] = [:],
        hidden: Set<String> = [],
        onFoldedSession: ((String, CollapsedAttention.Kind?) -> Void)? = nil,
        depth: Int = 0,
        ancestors: Set<String> = [],
        sessionPath: [SessionAncestor] = [],
        inFolder: Bool = false
    ) -> [Row] {
        let outdent = inFolder ? 1 : 0
        return nodes.flatMap { node -> [Row] in
            switch node {
            case let .folder(folder, children):
                var row = Row(node: node, depth: depth, sessionAncestors: sessionPath)
                row.memberCount = Self.sessionCount(children)
                if folder.collapsed {
                    var collapsed = row
                    collapsed.attention = .descendants(children, documents: documents, subagents: subagents, hidden: hidden, onSession: onFoldedSession)
                    return [collapsed]
                }
                return [row] + rows(children, expanded: expanded, changes: changes,
                    documents: documents, documentExpansion: documentExpansion, subagents: subagents,
                    hidden: hidden, onFoldedSession: onFoldedSession, depth: depth + 1, ancestors: ancestors, sessionPath: sessionPath,
                    inFolder: true)
            case let .session(session):
                let row = Row(node: node, depth: depth, indent: depth - outdent, sessionAncestors: sessionPath)
                guard !ancestors.contains(session.id) else { return [] }
                let children = documents[session.id] ?? []
                let tasks = AgentBackgroundTask.ordered(subagents[session.id] ?? [])
                let showsChildren = SessionHierarchy.childrenExpanded(
                    children, hasSubagents: !tasks.isEmpty, override: documentExpansion[session.id]
                )
                let nextPath = sessionPath + [SessionAncestor(id: session.id, depth: depth)]
                let childRows = showsChildren ? rows(
                    children.map(TreeNode.session), expanded: expanded, changes: changes,
                    documents: documents, documentExpansion: documentExpansion, subagents: subagents,
                    hidden: hidden, onFoldedSession: onFoldedSession, depth: depth + 1, ancestors: ancestors.union([session.id]),
                    sessionPath: nextPath, inFolder: inFolder) : []
                let subagentRows = showsChildren ? tasks.map {
                    Row(node: .subagent($0, session: session.id), depth: depth + 1, indent: depth + 1 - outdent,
                        sessionAncestors: nextPath)
                } : []
                let changes = expanded.contains(session.id) ? (changes[session.id] ?? []).map {
                    Row(node: .change($0, session: session.id), depth: depth + 1, indent: depth + 1 - outdent,
                        sessionAncestors: sessionPath)
                } : []
                return [row] + childRows + subagentRows + changes
            case .change, .subagent, .external:
                return [Row(node: node, depth: depth, indent: depth - outdent, sessionAncestors: sessionPath)]
            }
        }
    }

    public static func sessionCount(_ nodes: [TreeNode]) -> Int {
        nodes.reduce(0) { total, node in
            switch node {
            case .session: total + 1
            case let .folder(_, children): total + sessionCount(children)
            default: total
            }
        }
    }

    public struct SessionAncestor: Equatable, Sendable {
        public let id: String
        public let depth: Int
        public init(id: String, depth: Int) { self.id = id; self.depth = depth }
    }

    public struct SessionGuide: Equatable, Sendable {
        public enum Connection: Equatable, Sendable { case start, through, branch, last }
        public let depth: Int
        public let connection: Connection
        public init(depth: Int, connection: Connection) { self.depth = depth; self.connection = connection }
    }

    /// Project connectors after visibility filtering, including the parent's
    /// lead-in through any note area before its first child. A file row never gets an
    /// elbow, but may carry an ancestor trunk to a later visible sibling session.
    /// No folders, missing parents or hidden trailing siblings create branches.
    public static func projectingSessionGuides(_ rows: [Row]) -> [Row] {
        var parents: [String: (index: Int, depth: Int)] = [:]
        var lastChild: [String: Int] = [:]
        for (index, row) in rows.enumerated() {
            switch row.node {
            case let .session(session):
                if let ancestor = row.sessionAncestors.last,
                   let parent = parents[ancestor.id], parent.depth == ancestor.depth {
                    lastChild[ancestor.id] = index
                }
                parents[session.id] = (index, row.depth)
            case .subagent:
                if let ancestor = row.sessionAncestors.last,
                   let parent = parents[ancestor.id], parent.depth == ancestor.depth {
                    lastChild[ancestor.id] = index
                }
            case .folder, .change, .external:
                continue
            }
        }
        return rows.enumerated().map { index, original in
            var row = original
            row.sessionGuides = row.sessionAncestors.compactMap { ancestor in
                guard let parent = parents[ancestor.id], parent.index < index,
                      parent.depth == ancestor.depth, let last = lastChild[ancestor.id],
                      index <= last else { return nil }
                let isChild: Bool
                switch row.node {
                case .session, .subagent:
                    isChild = row.sessionAncestors.last == ancestor
                case .folder, .change, .external:
                    isChild = false
                }
                return SessionGuide(depth: ancestor.depth,
                    connection: isChild ? (index == last ? .last : .branch) : .through)
            }
            // A parent's note belongs to its own row, before the first child.
            // Carry the new trunk through that extra height as well.
            if case let .session(session) = row.node, lastChild[session.id] != nil {
                row.sessionGuides.append(SessionGuide(depth: row.depth, connection: .start))
            }
            return row
        }
    }

    public struct Row: Identifiable, Equatable, Sendable {
        public let node: TreeNode
        public let depth: Int
        public let indent: Int
        public let sessionAncestors: [SessionAncestor]
        public var attention = CollapsedAttention()
        public var sessionGuides: [SessionGuide]

        public init(node: TreeNode, depth: Int, indent: Int? = nil, sessionAncestors: [SessionAncestor] = [],
                    sessionGuides: [SessionGuide] = []) {
            self.node = node
            self.depth = depth
            self.indent = indent ?? depth
            self.sessionAncestors = sessionAncestors
            self.sessionGuides = sessionGuides
        }

        public var outdent: Int { depth - indent }

        public var siblingIndent: Int {
            if case .folder = node { return depth > 0 ? depth - 1 : depth }
            return indent
        }

        public var memberCount = 0

        public func replacingNode(_ node: TreeNode) -> Row {
            var row = Row(node: node, depth: depth, indent: indent, sessionAncestors: sessionAncestors, sessionGuides: sessionGuides)
            row.memberCount = memberCount
            row.attention = attention
            return row
        }

        public var id: String { node.id }
    }
}


///
public struct SidebarViewState: Codable, Equatable, Sendable {
    public var filters: [String: SessionFilter]
    public var sorts: [String: SortMode]
    public var layout: WorkspaceLocalViewState?

    public init(filters: [String: SessionFilter] = [:], sorts: [String: SortMode] = [:], layout:WorkspaceLocalViewState? = nil) {
        self.filters = filters
        self.sorts = sorts
        self.layout = layout
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        filters = try c.decodeIfPresent([String: SessionFilter].self, forKey: .filters) ?? [:]
        layout = try c.decodeIfPresent(WorkspaceLocalViewState.self,forKey:.layout)
        sorts = (try c.decodeIfPresent([String: String].self, forKey: .sorts) ?? [:])
            .compactMapValues(SortMode.init(rawValue:))
    }
}

public enum SidebarViewStateStore {
    ///
    public static func defaultURL() -> URL {
        URL(fileURLWithPath: Paths.root()).appendingPathComponent("view-state.json")
    }

    public static func load(from url: URL = defaultURL()) -> SidebarViewState {
        guard let data = try? Data(contentsOf: url) else { return SidebarViewState() }
        return (try? JSONDecoder().decode(SidebarViewState.self, from: data)) ?? SidebarViewState()
    }

    @discardableResult
    public static func save(_ state: SidebarViewState, to url: URL = defaultURL()) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(state)
            let tmp = url.appendingPathExtension("\(ProcessInfo.processInfo.processIdentifier).tmp")
            try data.write(to: tmp)
            let handle=try FileHandle(forWritingTo:tmp)
            try handle.synchronize()
            try handle.close()
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            return true
        } catch {
            NSLog("保存侧栏视图状态失败：\(error)")
            return false
        }
    }
}
