import Foundation

/// Derived publication inputs. Changes to process IDs, activity, touched files or
/// other runtime-only fields do not invalidate account snapshot construction.
public struct SessionSyncRevisions {
    private struct Content: Equatable {
        struct Task: Equatable { let text: String; let cwd: String }
        struct Tab: Equatable { let url: String; let title: String; let onHost: Bool }
        struct Sidebar: Equatable {
            let name: String; let rank: Int; let kind: String; let url: String; let onHost: Bool; let parent: String?
        }
        var task: Task?
        var tab: Tab?
        var sidebar: Sidebar?
        init(_ session: Session) {
            guard !session.archived else { return }
            if session.origin == nil {
                if let text = session.task, !text.isEmpty, case let .terminal(_, cwd, _, _) = session.kind {
                    task = Task(text: text, cwd: cwd)
                }
                if case let .web(url, _, _) = session.kind, url != WebAddress.blank {
                    tab = Tab(url: url, title: session.contentTitle ?? session.title, onHost: session.webOnHost)
                }
            }
            let rank: Int
            switch session.state { case .waiting: rank = 0; case .busy: rank = 1; case .exited: rank = 2; case .idle, .scheduled: rank = 3 }
            let url: String
            if case let .web(value, _, _) = session.kind, value != WebAddress.blank { url = value } else { url = "" }
            sidebar = Sidebar(name: session.displayName, rank: rank, kind: session.kind.tag, url: url, onHost: session.webOnHost, parent: session.parentSessionID)
        }
    }
    private var contents: [String: Content] = [:]
    public private(set) var tasks: UInt64 = 0
    public private(set) var tabs: UInt64 = 0
    public private(set) var sidebars: UInt64 = 0
    public private(set) var inspectedRecords = 0
    public init() {}

    public mutating func update(_ session: Session) {
        inspectedRecords += 1
        let previous = contents[session.id], next = Content(session)
        if previous?.task != next.task { tasks &+= 1 }
        if previous?.tab != next.tab { tabs &+= 1 }
        if previous?.sidebar != next.sidebar { sidebars &+= 1 }
        if next.task == nil && next.tab == nil && next.sidebar == nil { contents.removeValue(forKey: session.id) }
        else { contents[session.id] = next }
    }

    public mutating func replace(_ sessions: [Session]) {
        let live = Set(sessions.map(\.id))
        for id in contents.keys.filter({ !live.contains($0) }) {
            let removed = contents.removeValue(forKey: id)!
            if removed.task != nil { tasks &+= 1 }
            if removed.tab != nil { tabs &+= 1 }
            if removed.sidebar != nil { sidebars &+= 1 }
        }
        for session in sessions { update(session) }
    }
}
