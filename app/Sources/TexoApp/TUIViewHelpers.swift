import Foundation
import TexoCore

enum TUIViewMode: String, Equatable, Sendable {
    case panel
    case terminal
}

enum TUIViewStatus: Equatable {
    case connecting(String)
    case failed(String)

    var message: String {
        switch self {
        case let .connecting(text), let .failed(text): text
        }
    }

    var isFailed: Bool { if case .failed = self { return true }; return false }
}

///
///
///
///
extension WorkspaceModel {
    static var tuiViewRetryWindow: TimeInterval = 20
    static let tuiViewSettle: TimeInterval = 1.5


    func tuiViewMode(of panelID: String, in window: WindowState) -> TUIViewMode {
        window.tuiViewModes[panelID] ?? .terminal
    }

    func canShowTUIView(_ panel: Session) -> Bool {
        panel.offersTUIView && !panel.archived && !panel.isDead
            && panel.attachTarget != nil && !isRemoteOffline(panel)
    }

    func tuiViewHelpers(for panel: Session) -> [Session] {
        tuiViewHelperIDs.sorted().compactMap { session(withID: $0) }.filter { candidate in
            candidate.origin?.name == panel.origin?.name && candidate.tuiViewTarget == panel.rawID
        }
    }

    func liveTUIViewHelper(for panel: Session) -> Session? {
        tuiViewHelpers(for: panel).first { !$0.archived && !$0.isDead }
    }

    func tuiViewExecution(for panel: Session, in window: WindowState) -> SupervisionExecution? {
        guard panel.offersTUIView, tuiViewMode(of: panel.id, in: window) == .terminal,
              canShowTUIView(panel) else { return nil }
        let status = tuiViewStatus[panel.id]
        let source = SupervisionExecution.Source.tuiView(panel: panel.id)
        let settling = status.map { !$0.isFailed } ?? false
        if !settling, let helper = liveTUIViewHelper(for: panel) {
            return .init(source: source, session: helper, waiting: nil)
        }
        return .init(source: source, session: nil, waiting: status?.message ?? L10n.tr("Opening terminal…"))
    }

    func tuiViewRequest(for panel: Session, in window: WindowState) -> String? {
        guard panel.offersTUIView, tuiViewMode(of: panel.id, in: window) == .terminal,
              canShowTUIView(panel), tuiViewStatus[panel.id] == nil,
              liveTUIViewHelper(for: panel) == nil else { return nil }
        return "\(panel.id)#\(panel.hostIdentity ?? "")"
    }

    func tuiViewStandbyIDs(in window: WindowState) -> Set<String> {
        Set([leftSession(in: window), rightSession(in: window)].compactMap { anchor in
            guard let anchor, anchor.offersTUIView else { return nil }
            return liveTUIViewHelper(for: anchor)?.id
        })
    }

    func tuiViewWanted(_ panelID: String) -> Bool {
        (windows.isEmpty ? [activeWindow] : windows).contains { window in
            (leftSession(in: window)?.id == panelID || rightSession(in: window)?.id == panelID)
                && tuiViewMode(of: panelID, in: window) == .terminal
        }
    }


    func setTUIViewMode(_ mode: TUIViewMode, of panelID: String, in window: WindowState) {
        if mode == .terminal, tuiViewStatus[panelID]?.isFailed == true {
            tuiViewStatus[panelID] = nil
            tuiViewAttachTimes[panelID] = nil
        }
        if tuiViewMode(of: panelID, in: window) != mode { window.tuiViewModes[panelID] = mode }
        if mode == .terminal { requestTUIView(for: panelID) }
        focusPane()
    }

    func requestTUIView(for panelID: String) {
        guard !tuiViewOpening.contains(panelID) else { return }
        Task { @MainActor [weak self] in await self?.ensureTUIView(for: panelID) }
    }

    func ensureTUIView(for panelID: String) async {
        guard tuiViewOpening.insert(panelID).inserted else { return }
        defer { tuiViewOpening.remove(panelID) }
        let deadline = Date().addingTimeInterval(Self.tuiViewRetryWindow)
        var delay: TimeInterval = 0.5
        var attempt = 0
        var lastProblem: String?
        while true {
            guard let panel = session(withID: panelID), canShowTUIView(panel), tuiViewWanted(panelID) else {
                if tuiViewStatus[panelID]?.isFailed == false { tuiViewStatus[panelID] = nil }
                return
            }
            if liveTUIViewHelper(for: panel) != nil {
                tuiViewStatus[panelID] = nil
                return
            }
            let recent = (tuiViewAttachTimes[panelID] ?? []).filter { $0.timeIntervalSinceNow > -60 }
            tuiViewAttachTimes[panelID] = recent
            if recent.count >= 3 {
                tuiViewStatus[panelID] = .failed(L10n.tr("The terminal repeatedly disconnected. Click Terminal to retry or switch to Panel."))
                return
            }
            for dead in tuiViewHelpers(for: panel) { await closeTUIViewHelper(dead) }
            tuiViewStatus[panelID] = .connecting(attempt == 0 ? L10n.tr("Opening terminal…") : L10n.tr("Waiting for Claude to start. Retrying…"))
            attempt += 1
            do {
                let helper = try await createTUIViewHelper(for: panel)
                if await tuiViewHelperSettles(helper.id) {
                    tuiViewAttachTimes[panelID, default: []].append(Date())
                    tuiViewStatus[panelID] = nil
                    return
                }
                lastProblem = nil
            } catch {
                if case let BrokerClient.ClientError.failed(text) = error { lastProblem = text }
                else { lastProblem = String(describing: error) }
            }
            guard Date().addingTimeInterval(delay) < deadline else {
                let detail = lastProblem.map { "（\($0)）" } ?? L10n.tr(": the original Claude process is unavailable or has exited")
                tuiViewStatus[panelID] = .failed(L10n.tr("Could not attach the terminal%@. Click Terminal to retry or switch to Panel.", detail))
                return
            }
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            delay = min(delay * 2, 4)
        }
    }

    func retireTUIViews(of panel: Session) {
        tuiViewStatus[panel.id] = nil
        tuiViewAttachTimes[panel.id] = nil
        let helpers = tuiViewHelpers(for: panel)
        guard !helpers.isEmpty else { return }
        Task { @MainActor [weak self] in
            for helper in helpers { await self?.closeTUIViewHelper(helper) }
        }
    }


    private func createTUIViewHelper(for panel: Session) async throws -> Session {
        guard let command = panel.tuiViewCommand,
              case let .agentStream(_, streamCwd, _, _) = panel.kind
        else { throw BrokerClient.ClientError.failed(L10n.tr("This session has no terminal to attach")) }
        let cwd = streamCwd.isEmpty ? (SessionPlace.directory(of: panel) ?? "") : streamCwd
        let login = !command[0].contains("/")
        let response = try await requestOnRoute(of: panel.id) { raw in
            .createSession(
                command: command, cwd: cwd, title: L10n.tr("%@ · Terminal", panel.title), login: login,
                stream: false, tmux: false, env: [[Session.tuiViewEnvKey, raw]], parent: raw
            )
        }
        guard case let .session(raw) = response else {
            throw BrokerClient.ClientError.failed(L10n.tr("The broker did not create the terminal view"))
        }
        return storeHiddenSession(raw, origin: panel.origin)
    }

    private func tuiViewHelperSettles(_ id: String) async -> Bool {
        let deadline = Date().addingTimeInterval(Self.tuiViewSettle)
        while Date() < deadline {
            guard let helper = session(withID: id) else { return false }
            if helper.isDead { return false }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let helper = session(withID: id) else { return false }
        return !helper.isDead
    }

    private func closeTUIViewHelper(_ helper: Session) async {
        do {
            guard case .ok = try await requestOnRoute(of: helper.id, { .closeSession(session: $0) }) else { return }
            forgetHiddenSession(helper)
        } catch {
        }
    }
}
