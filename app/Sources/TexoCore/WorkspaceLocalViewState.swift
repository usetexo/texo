import Foundation

/// Device-owned presentation. These values never become account operations.
public struct WorkspaceLocalViewState: Codable, Equatable, Sendable {
    public struct WorkspaceView: Codable, Equatable, Sendable {
        public var collapsed: Set<String>
        public var rightPane: String?
        public var rightPaneFraction: Double?
    }
    public var version = 1
    public var currentID: String
    public var workspaces: [String: WorkspaceView]

    public init(_ source: Workspaces) {
        currentID=source.currentID
        workspaces=Dictionary(uniqueKeysWithValues:source.list.map { workspace in
            (workspace.id,WorkspaceView(collapsed:Set(workspace.layout.folders.filter(\.collapsed).map(\.id)),
                rightPane:workspace.layout.rightPane,rightPaneFraction:workspace.layout.rightPaneFraction))
        })
    }

    public func applying(to source:Workspaces)->Workspaces {
        var result=source
        if result.index(of:currentID) != nil {result.currentID=currentID}
        for (id,view) in workspaces where result.index(of:id) != nil {
            result.updateLayout(of:id) { layout in
                for at in layout.folders.indices {layout.folders[at].collapsed=view.collapsed.contains(layout.folders[at].id)}
                layout.rightPane=view.rightPane
                layout.rightPaneFraction=view.rightPaneFraction
            }
        }
        return result
    }
}

extension SidebarLayout {
    /// Compare account-owned structure independently of a window's presentation.
    var businessValue: SidebarLayout {
        var result = self
        for at in result.folders.indices { result.folders[at].collapsed = false }
        result.rightPane = nil
        result.rightPaneFraction = nil
        return result
    }
}

extension Workspaces {
    /// The compatibility document is a business read cache, not a second preferences file.
    public var businessCache:Workspaces {
        var result=self
        if let first=list.first?.id {result.currentID=first}
        for workspace in list {
            result.updateLayout(of:workspace.id) { $0 = $0.businessValue }
        }
        return result
    }
}
