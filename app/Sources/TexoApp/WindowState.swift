import Combine
import TexoCore
import Foundation

///
///
///
///
///
///
///
@MainActor
final class WindowState: ObservableObject, Identifiable {
    nonisolated let id = UUID()

    @Published var workspaceID: String?

    ///
    @Published var selection: String?

    @Published var leftSessionID: String?

    @Published var focusedColumn: WorkspaceModel.PaneColumn = .left

    @Published var agentLaunch: AgentLaunch?

    @Published var tuiViewModes: [String: TUIViewMode] = [:]

    init(workspaceID: String? = nil) {
        self.workspaceID = workspaceID
    }

}
