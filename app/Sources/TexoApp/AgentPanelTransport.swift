import TexoCore
import Foundation

/// Wire encoding and socket ownership live behind an injectable service.
protocol AgentPanelConnection: AnyObject, Sendable {
    func send(_ object: [String: Any]) throws
    func detach()
}

protocol AgentPanelTransport {
    func connect(target: AttachTarget, agentSync: AgentSyncRequest?,
                 onOutput: @escaping SessionConnection.OnOutput,
                 onExit: @escaping SessionConnection.OnExit,
                 onClose: @escaping @Sendable () -> Void,
                 onError: @escaping @Sendable (String) -> Void) throws -> any AgentPanelConnection
}

struct LiveAgentPanelTransport: AgentPanelTransport {
    func connect(target: AttachTarget, agentSync: AgentSyncRequest? = nil,
                 onOutput: @escaping SessionConnection.OnOutput,
                 onExit: @escaping SessionConnection.OnExit,
                 onClose: @escaping @Sendable () -> Void,
                 onError: @escaping @Sendable (String) -> Void) throws -> any AgentPanelConnection {
        try LiveAgentPanelConnection(SessionConnection(target: target, agentSync: agentSync,
            onOutput: onOutput, onExit: onExit, onClose: onClose, onError: onError))
    }
}

private final class LiveAgentPanelConnection: AgentPanelConnection {
    private let connection: SessionConnection
    init(_ connection: SessionConnection) { self.connection = connection }
    func send(_ object: [String: Any]) throws {
        try connection.sendChecked(input: AgentInput.encoded(object))
    }
    func detach() { connection.detach() }
}
