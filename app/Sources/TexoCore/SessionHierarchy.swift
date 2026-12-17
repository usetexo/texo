import Foundation

/// Parentage is independent of folder placement. Invalid/missing/cyclic links
/// never hide a running session; filtered or archived parents promote children.
public enum SessionHierarchy {
    /// Delegated work is visible by default. Keep the existing collapsed default
    /// for saved documents alone; an explicit UI choice wins over either default.
    public static func childrenExpanded(_ children: [Session], hasSubagents: Bool = false, override: Bool? = nil) -> Bool {
        override ?? (hasSubagents || children.contains { $0.isAgentSession })
    }

    public static func children(in sessions: [Session], layout: SidebarLayout = SidebarLayout()) -> [String: [Session]] {
        let known = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var links: [String: String] = [:]
        for session in sessions where !session.archived {
            guard session.isAgentSession, let parent = session.parentSessionID,
                  parent != session.id, let owner = known[parent], !owner.archived,
                  owner.isAgentSession else { continue }
            var seen: Set<String> = [session.id]
            var cursor: String? = parent
            var cycle = false
            while let id = cursor {
                guard seen.insert(id).inserted else { cycle = true; break }
                cursor = known[id]?.parentSessionID
            }
            if !cycle { links[session.id] = parent }
        }
        let folders = Set(layout.folders.map(\.id))
        let placement = layout.placement.filter { folders.contains($0.value) }
        var result: [String: [Session]] = [:]
        for session in sessions {
            guard let parent = links[session.id] else { continue }
            if let folder = placement[session.id] {
                // An unplaced ancestor follows its own parent. A child in a
                // different folder starts a separate branch in the sidebar.
                let placedAncestor = sequence(first: parent, next: { links[$0] })
                    .first { placement[$0] != nil }
                guard placedAncestor.flatMap({ placement[$0] }) == folder else { continue }
            }
            result[parent, default: []].append(session)
        }
        return result.mapValues { $0.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) } }
    }

    /// Returns non-archived attached descendants (subsessions and saved web
    /// documents) in depth-first pre-order, excluding detached branches placed
    /// in another folder.
    public static func attachedDescendants(
        of rootID: String,
        in sessions: [Session],
        layout: SidebarLayout = SidebarLayout()
    ) -> [Session] {
        var childMap = children(in: sessions, layout: layout)
        let known = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let folders = Set(layout.folders.map(\.id))
        let placement = layout.placement.filter { folders.contains($0.value) }
        var webDocs: [String: [Session]] = [:]
        for session in sessions where !session.archived {
            guard case .web = session.kind,
                  let parent = session.parentSessionID,
                  parent != session.id,
                  let owner = known[parent], !owner.archived else { continue }
            if let folder = placement[session.id] {
                var seen: Set<String> = [session.id]
                var cursor: String? = parent
                var placedFolder: String?
                while let id = cursor {
                    guard seen.insert(id).inserted else { break }
                    if let ancestorFolder = placement[id] {
                        placedFolder = ancestorFolder
                        break
                    }
                    cursor = known[id]?.parentSessionID
                }
                guard placedFolder == folder else { continue }
            }
            webDocs[parent, default: []].append(session)
        }
        for (parent, docs) in webDocs {
            let sorted = docs.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            childMap[parent, default: []].append(contentsOf: sorted)
        }
        var result: [Session] = []
        var visited: Set<String> = [rootID]
        func walk(_ id: String) {
            for child in childMap[id] ?? [] where visited.insert(child.id).inserted {
                result.append(child)
                walk(child.id)
            }
        }
        walk(rootID)
        return result
    }

    /// Returns non-archived descendant agent sessions attached to `rootID` in
    /// depth-first pre-order, excluding TUI view helpers, external references,
    /// and branches detached into another folder.
    public static func attachedSubsessions(
        of rootID: String,
        in sessions: [Session],
        layout: SidebarLayout = SidebarLayout()
    ) -> [Session] {
        let eligible = sessions.filter { !$0.isTUIViewHelper && !$0.isExternalReference }
        let childMap = children(in: eligible, layout: layout)
        var result: [Session] = []
        var visited: Set<String> = [rootID]
        func walk(_ id: String) {
            for child in childMap[id] ?? [] where visited.insert(child.id).inserted {
                result.append(child)
                walk(child.id)
            }
        }
        walk(rootID)
        return result
    }

    /// Returns non-archived descendant agent sessions attached to `rootID` in
    /// post-order (deepest descendants before their parent) so archiving drops
    /// shared-path refcounts cleanly and avoids flashing orphaned children.
    public static func archivableSubsessionsBottomUp(
        of rootID: String,
        in sessions: [Session],
        layout: SidebarLayout = SidebarLayout()
    ) -> [Session] {
        let eligible = sessions.filter { !$0.isTUIViewHelper && !$0.isExternalReference }
        let childMap = children(in: eligible, layout: layout)
        var result: [Session] = []
        var visited: Set<String> = [rootID]
        func walk(_ id: String) {
            for child in childMap[id] ?? [] where visited.insert(child.id).inserted {
                walk(child.id)
                result.append(child)
            }
        }
        walk(rootID)
        return result
    }
}

extension Session {
    /// Qualified parents survive cross-machine tagging; `local/` denotes the
    /// desktop's local broker, matching the public /view session-key contract.
    public var parentSessionID: String? {
        parent.map { $0.hasPrefix("local/") ? String($0.dropFirst(6)) : $0 }
    }
}
