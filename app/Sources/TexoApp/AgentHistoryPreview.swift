import AppKit
import TexoCore

struct AgentHistoryAccess: Equatable {
    let identity: String
    let replica: AgentHistoryReplica
    static func == (a: Self, b: Self) -> Bool { a.identity == b.identity && a.replica === b.replica }
}

/// Pure AppKit History Preview view (zero SwiftUI, owns disconnected/offline `AgentStreamModel` + `AgentStreamPaneNSView`).
@MainActor
final class AgentHistoryPreviewNSView: NSView {
    private var identityKey = ""
    private var stream: AgentStreamModel?
    let paneView: AgentStreamPaneNSView

    override var isFlipped: Bool { true }

    init(session: Session, access: AgentHistoryAccess?, reason: String = "Origin machine offline") {
        let initial = AgentStreamModel.historyPreview(session: session, access: access, reason: reason)
        self.identityKey = "\(access?.identity ?? "local")/\(session.id)/\(reason)"
        self.stream = initial
        self.paneView = AgentStreamPaneNSView(model: initial)
        super.init(frame: .zero)
        paneView.autoresizingMask = [.width, .height]
        addSubview(paneView)
        paneView.syncAll()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(
        session: Session,
        access: AgentHistoryAccess?,
        reason: String,
        openURL: @escaping (URL) -> Void,
        windowID: UUID?,
        remoteFiles: any RemoteFileReading = UnavailableRemoteFiles()
    ) {
        let key = "\(access?.identity ?? "local")/\(session.id)/\(reason)"
        if identityKey != key || stream == nil {
            stream?.detach()
            let next = AgentStreamModel.historyPreview(session: session, access: access, reason: reason)
            identityKey = key
            stream = next
            paneView.rebindIfNeeded(model: next, style: .current, layout: AgentTranscriptLayout())
        }
        paneView.remoteFiles = remoteFiles
        paneView.openURLHandler = openURL
        paneView.windowID = windowID
    }

    override func layout() {
        super.layout()
        if paneView.frame != bounds {
            paneView.frame = bounds
        }
    }

    func tearDown() {
        paneView.stop()
        stream?.detach()
        stream = nil
    }
}
