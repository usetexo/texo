import Combine
import TexoCore

/// Owns persistent native surfaces at the View layer. Publishing readiness is
/// distinct from the live content updates emitted by each pane's own model.
@MainActor
final class WorkspacePaneCoordinator: ObservableObject {
    @Published var terminals: [String: TerminalPane] = [:]
    @Published var web: [String: WebPane] = [:]
    @Published var agents: [String: AgentStreamModel] = [:]
}
