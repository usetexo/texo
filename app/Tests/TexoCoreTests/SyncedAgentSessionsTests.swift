import Testing
@testable import TexoCore

struct SyncedAgentSessionsTests {
    @Test func aNewDeviceDiscoversOfflineAgentsUsingStableHostIdentity() {
        let owner = MachineIdentity.relayName(id: "publisher")
        let sidebar = SyncedSidebar(machine: "publisher", machineName: "Publisher", workspace: "w", workspaceName: "Work", current: true, nodes: [
            .init(isFolder: false, id: "one", name: "Local agent", depth: 0, kind: "agent_stream"),
            .init(isFolder: false, id: "core/two", name: "Remote agent", depth: 0, kind: "agent_stream"),
            .init(isFolder: false, id: "shell", name: "Shell", depth: 0, kind: "terminal"),
            .init(isFolder: false, id: "archived", name: "Archive", depth: 0, kind: "agent_stream", archived: true),
        ])
        let identity = WorkspaceSyncIdentity(machine: "this-device", remoteMachines: ["other": owner, "core": "stable-core"])
        let sessions = SyncedAgentSessions.restore([sidebar, sidebar], identity: identity, root: "/isolated")
        #expect(sessions.map(\.id) == ["other/one", "core/two"])
        #expect(sessions.map(\.title) == ["Local agent", "Remote agent"])
        #expect(sessions.allSatisfy { $0.attachTarget == nil && $0.hostIdentity == nil })
        #expect(sessions.allSatisfy { $0.origin?.socket.hasPrefix("/isolated/run/") == true })
        #expect(identity.canonical(sessions[0].id) == owner + "/one")
    }
    @Test func unresolvedHostsRemainReversibleAndDoNotCreateLocalAgents() {
        let owner = MachineIdentity.relayName(id: "publisher")
        let sidebar = SyncedSidebar(machine: "publisher", machineName: "Publisher", workspace: "w", workspaceName: "Work", current: true,
            nodes: [.init(isFolder: false, id: "one", name: "Agent", depth: 0, kind: "agent_stream")])
        let unknown = SyncedAgentSessions.restore([sidebar], identity: .init(machine: "new-device"))
        #expect(unknown.first?.id == "@\(owner)/one")
        #expect(SyncedAgentSessions.restore([sidebar], identity: .init(machine: owner)).isEmpty)
    }
}
