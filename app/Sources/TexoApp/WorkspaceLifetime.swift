import Foundation

/// Scene lifetime without ObservableObject invalidation. Construction is lazy:
/// startup/root guards and probe isolation run before any application service.
@MainActor
final class WorkspaceLifetime {
    private let makeModel: () -> WorkspaceModel
    private var stored: WorkspaceModel?
    private var recoveryCards: RecoveryCardPresenter?
    init(makeModel: @escaping () -> WorkspaceModel = { WorkspaceModel() }) {
        self.makeModel = makeModel
    }
    var model: WorkspaceModel {
        if let stored { return stored }
        return autoreleasepool {
            let model = makeModel()
            stored = model
            recoveryCards = RecoveryCardPresenter(sync: model.sync)
            WorkspaceApplicationDelegate.workspace = model
            return model
        }
    }
}
