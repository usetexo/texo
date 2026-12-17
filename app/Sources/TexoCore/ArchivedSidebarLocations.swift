import Foundation

extension ArchiveSessions {
    /// Device-local recovery metadata owned by the archive module. It never
    /// participates in Workspaces equality, sidebar snapshots or account sync.
    public final class SidebarLocations {
        public struct Location: Codable, Equatable, Sendable {
            public var workspace: String
            public var member: Bool
            public var folder: String?
            public var order: Int?
            public var priority: SidebarLayout.Priority?
            public var tags: Set<String>?
            public var status: String?
            public var note: SidebarLayout.Note?
            public var suspended: Bool
            public var temporary: Bool
            public var externalRoot: Bool
        }
        public struct Record: Codable, Equatable, Sendable {
            public var session: String
            public var locations: [Location]

            public init(session: String, in workspaces: Workspaces) {
                self.session = session
                locations = workspaces.list.compactMap { workspace in
                    let layout = workspace.layout
                    guard workspace.members.contains(session) || layout.placement[session] != nil
                        || layout.order[session] != nil || layout.priority[session] != nil
                        || layout.tags?[session] != nil || layout.status?[session] != nil
                        || layout.notes?[session] != nil || layout.suspended?.contains(session) == true
                        || layout.temporary?.contains(session) == true
                        || layout.rootExternals?.contains(session) == true else { return nil }
                    return Location(workspace: workspace.id, member: workspace.members.contains(session),
                        folder: layout.placement[session], order: layout.order[session],
                        priority: layout.priority[session], tags: layout.tags?[session],
                        status: layout.status?[session], note: layout.notes?[session],
                        suspended: layout.suspended?.contains(session) == true,
                        temporary: layout.temporary?.contains(session) == true,
                        externalRoot: layout.rootExternals?.contains(session) == true)
                }
            }

            public func restoring(in workspaces: Workspaces) -> Workspaces {
                var result = workspaces
                for location in locations {
                    // A moved folder keeps its identity. A deleted folder/workspace
                    // is never recreated by restoring a conversation.
                    let owner = location.folder.flatMap { result.owner(ofFolder: $0) }
                        ?? (result[location.workspace] != nil ? location.workspace : result.currentID)
                    if location.member, result.owner(of: session) != nil { continue }
                    guard var workspace = result[owner] else { continue }
                    let existing = Record(session: session, in: Workspaces(list: [workspace]))
                    guard existing.locations.isEmpty else { continue }
                    if location.member { workspace.members.insert(session) }
                    let folder = location.folder.flatMap { workspace.layout.folder($0)?.id }
                    workspace.layout.placement[session] = folder
                    workspace.layout.order[session] = location.order
                    workspace.layout.priority[session] = location.priority
                    if let tags = location.tags { workspace.layout.setTags(tags, for: session) }
                    if let status = location.status {
                        if workspace.layout.status == nil { workspace.layout.status = [:] }
                        workspace.layout.status?[session] = status
                    }
                    if let note = location.note {
                        if workspace.layout.notes == nil { workspace.layout.notes = [:] }
                        workspace.layout.notes?[session] = note
                    }
                    workspace.layout.setSuspended(location.suspended, for: session)
                    if folder == nil { workspace.layout.setTemporary(location.temporary, for: session) }
                    if session.hasPrefix("external:") {
                        workspace.layout.arrange(external: session,
                            atRoot: folder == nil && (location.externalRoot || location.folder != nil))
                    }
                    result[owner] = workspace
                }
                return result
            }
        }

        public let directory: URL
        public private(set) var ids: Set<String> = []
        private var cache: [String: Record] = [:]

        public init(root: String = Paths.root()) {
            directory = URL(fileURLWithPath: root).appendingPathComponent("archives/sidebar-locations", isDirectory: true)
            let files = (try? FileManager.default.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: nil)) ?? []
            ids = Set(files.compactMap { url in
                guard url.pathExtension == "json" else { return nil }
                let encoded = url.deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                let padded = encoded + String(repeating: "=", count: (4 - encoded.count % 4) % 4)
                return Data(base64Encoded: padded).flatMap { String(data: $0, encoding: .utf8) }
            })
        }

        private func url(_ id: String) -> URL {
            let name = Data(id.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            return directory.appendingPathComponent(name + ".json")
        }

        public func record(for id: String) throws -> Record? {
            guard ids.contains(id) else { return nil }
            if let record = cache[id] { return record }
            let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: url(id)))
            guard record.session == id else { throw CocoaError(.fileReadCorruptFile) }
            cache[id] = record
            return record
        }

        /// Save recovery data before removing anything from the live layout.
        /// A failed write leaves the live layout intact; repeating is idempotent.
        public func archiving(_ id: String, in workspaces: Workspaces) throws -> Workspaces {
            let record = Record(session: id, in: workspaces)
            guard !record.locations.isEmpty else { return workspaces }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(record).write(to: url(id), options: .atomic)
            cache[id] = record
            ids.insert(id)
            var updated = workspaces
            updated.forget(session: id)
            for workspace in updated.list {
                updated.updateLayout(of: workspace.id) { $0.arrange(external: id, atRoot: false) }
            }
            return updated
        }

        /// Call only after the restored live layout has been durably saved.
        public func forget(_ id: String) throws {
            guard ids.contains(id) else { return }
            try FileManager.default.removeItem(at: url(id))
            ids.remove(id)
            cache.removeValue(forKey: id)
        }
    }
}
