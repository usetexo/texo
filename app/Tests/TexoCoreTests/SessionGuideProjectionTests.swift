import Foundation
import Testing
@testable import TexoCore

@Suite("Visible sidebar session connectors")
struct SessionGuideProjectionTests {
    private func agent(_ id: String, parent: String? = nil) -> Session {
        Session(id: id, kind: .agentStream(command: ["texo-agent", "--stdio"], cwd: "/task/\(id)", env: [], login: true),
                title: id, renamed: false, contentTitle: nil, task: nil, foreground: nil,
                state: .idle, liveness: .restorable, createdAt: 0, parent: parent, agent: nil)
    }

    private func rows(_ sessions: [Session], choices: [String: Bool] = [:],
                      expanded: Set<String> = [], changes: [String: [FileChange]] = [:]) -> [Tree.Row] {
        let children = SessionHierarchy.children(in: sessions)
        return Tree.projectingSessionGuides(Tree.rows(
            Tree.build(layout: SidebarLayout(), sessions: sessions, documents: children),
            expanded: expanded, changes: changes, documents: children, documentExpansion: choices))
    }

    @Test func nestedAncestorsAndLastSiblingUseRealParentage() throws {
        let visible = rows([agent("root"), agent("a", parent: "root"),
            agent("a1", parent: "a"), agent("a2", parent: "a"), agent("b", parent: "root")])
        func guides(_ id: String) throws -> [Tree.SessionGuide] {
            try #require(visible.first { $0.id == "s:" + id }).sessionGuides
        }
        #expect(try guides("root") == [.init(depth: 0, connection: .start)])
        #expect(try guides("a") == [.init(depth: 0, connection: .branch), .init(depth: 1, connection: .start)])
        #expect(try guides("a1") == [.init(depth: 0, connection: .through), .init(depth: 1, connection: .branch)])
        #expect(try guides("a2") == [.init(depth: 0, connection: .through), .init(depth: 1, connection: .last)])
        #expect(try guides("b") == [.init(depth: 0, connection: .last)])
    }

    @Test func filesNeverGetSessionElbowsAndParentFilesHaveNoTrunk() throws {
        let files = ["root": [FileChange(path: "root.swift", status: .modified)],
                     "a": [FileChange(path: "a.swift", status: .modified)]]
        let visible = rows([agent("root"), agent("a", parent: "root"), agent("b", parent: "root")],
                           expanded: ["root", "a"], changes: files)
        let aFile = try #require(visible.first { if case .change(_, session: "a") = $0.node { true } else { false } })
        #expect(aFile.sessionGuides == [.init(depth: 0, connection: .through)])
        let rootFile = try #require(visible.first { if case .change(_, session: "root") = $0.node { true } else { false } })
        #expect(rootFile.sessionGuides.isEmpty)
    }

    @Test func finalVisibleSiblingTerminatesAfterFiltering() throws {
        let full = rows([agent("root"), agent("a", parent: "root"), agent("b", parent: "root")])
        let filtered = Tree.projectingSessionGuides(full.filter { $0.id != "s:b" })
        #expect(try #require(filtered.last).sessionGuides == [.init(depth: 0, connection: .last)])
        #expect(Tree.projectingSessionGuides(filtered.filter { $0.id != "s:root" }).allSatisfy { $0.sessionGuides.isEmpty })
    }

    @Test func hiddenLastParentSiblingDoesNotLeaveAncestorLineThroughDescendants() throws {
        let full = rows([agent("root"), agent("a", parent: "root"),
                         agent("a1", parent: "a"), agent("b", parent: "root")])
        let filtered = Tree.projectingSessionGuides(full.filter { $0.id != "s:b" })
        #expect(try #require(filtered.first { $0.id == "s:a" }).sessionGuides == [
            .init(depth: 0, connection: .last), .init(depth: 1, connection: .start)])
        #expect(try #require(filtered.first { $0.id == "s:a1" }).sessionGuides == [.init(depth: 1, connection: .last)])
    }

    @Test func newSiblingUpdatesPriorLastGuideWithoutChangingExplicitCollapse() throws {
        let root = agent("root"), a = agent("a", parent: "root"), b = agent("b", parent: "root")
        #expect(try #require(rows([root, a]).last).sessionGuides == [.init(depth: 0, connection: .last)])
        #expect(try #require(rows([root, a, b]).first { $0.id == "s:a" }).sessionGuides == [.init(depth: 0, connection: .branch)])
        let collapsed = rows([root, a, b], choices: ["root": false])
        #expect(collapsed.map(\.id) == ["s:root"])
        #expect(collapsed.allSatisfy { $0.sessionGuides.isEmpty })
    }

    @Test func fileAndChildExpansionRemainIndependent() {
        let sessions = [agent("root"), agent("child", parent: "root")]
        let file = FileChange(path: "file.swift", status: .modified)
        let childOnly = rows(sessions, changes: ["root": [file]])
        #expect(childOnly.map(\.id) == ["s:root", "s:child"])
        let fileOnly = rows(sessions, choices: ["root": false], expanded: ["root"], changes: ["root": [file]])
        #expect(fileOnly.count == 2)
        #expect(fileOnly.allSatisfy { $0.sessionGuides.isEmpty })
        #expect(rows(sessions, expanded: ["root"], changes: ["root": [file]]).count == 3)
    }

    @Test func folderIndentationIsNotADelegationRelationship() {
        var layout = SidebarLayout()
        layout.addFolder(name: "folder", id: "f")
        layout.placement["a"] = "f"; layout.placement["b"] = "f"
        let nodes = Tree.build(layout: layout, sessions: [agent("a"), agent("b")])
        #expect(Tree.projectingSessionGuides(Tree.rows(nodes)).allSatisfy { $0.sessionGuides.isEmpty })
    }

    @Test func searchPromotesMatchingChildWithoutOrphanConnector() {
        let sessions = [agent("root"), agent("needle", parent: "root")]
        let children = SessionHierarchy.children(in: sessions)
        var filter = SessionFilter(); filter.text = "needle"
        let visible = Tree.projectingSessionGuides(Tree.rows(
            Tree.build(layout: SidebarLayout(), sessions: sessions, filter: filter, documents: children), documents: children))
        #expect(visible.map(\.id) == ["s:needle"])
        #expect(visible.allSatisfy { $0.sessionGuides.isEmpty })
    }

    @Test func contentRefreshRetainsImmutableHierarchyProjection() throws {
        let original = try #require(rows([agent("root"), agent("a", parent: "root")]).last)
        let updated = original.replacingNode(.session(agent("renamed")))
        #expect(updated.sessionAncestors == original.sessionAncestors)
        #expect(updated.sessionGuides == original.sessionGuides)
        #expect(updated.depth == original.depth)
    }

    @Test func parentLeadInOnlyExistsWithAVisibleChild() throws {
        let full = rows([agent("root"), agent("a", parent: "root"), agent("a1", parent: "a")])
        #expect(try #require(full.first).sessionGuides == [.init(depth: 0, connection: .start)])
        let filtered = Tree.projectingSessionGuides(full.filter { $0.id != "s:a1" })
        #expect(try #require(filtered.first { $0.id == "s:a" }).sessionGuides == [.init(depth: 0, connection: .last)])
        let rootOnly = Tree.projectingSessionGuides(filtered.filter { $0.id == "s:root" })
        #expect(try #require(rootOnly.first).sessionGuides.isEmpty)
        let promoted = Tree.projectingSessionGuides(full.filter { $0.id != "s:root" })
        #expect(try #require(promoted.first).sessionGuides == [.init(depth: 1, connection: .start)])
    }
}
