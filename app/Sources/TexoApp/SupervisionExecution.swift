import TexoCore

///
///
///
struct SupervisionExecution: Equatable {
    enum Source: Equatable {
        case tuiView(panel: String)
    }

    let source: Source
    let session: Session?
    let waiting: String?

    init(source: Source, session: Session?, waiting: String?) {
        self.source = source
        self.session = session
        self.waiting = waiting
    }
}

extension WorkspaceModel {
    func paneExecution(for anchor: Session, in window: WindowState? = nil) -> SupervisionExecution? {
        tuiViewExecution(for: anchor, in: window ?? activeWindow)
    }

    func presentedExecution(for anchor: Session?, in window: WindowState? = nil) -> Session? {
        guard let anchor else { return nil }
        guard let execution = paneExecution(for: anchor, in: window) else { return anchor }
        return execution.session
    }
}
