import AppKit
import TexoCore

/// Finish ordered saves asynchronously before normal termination. A failed save
/// keeps the app and its recoverable in-memory edits alive, with existing feedback.
@MainActor
final class WorkspaceApplicationDelegate: NSObject, NSApplicationDelegate {
    static weak var workspace: WorkspaceModel?
    private var waiting = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let documentsSaved = MarkdownDocumentModel.flushAll()
        guard let model = Self.workspace else { return .terminateNow }
        let updater = model.appUpdate
        if updater.phase == .installing, !documentsSaved {
            updater.quitBlocked(L10n.tr("A document could not be saved. Retry installation."))
            return .terminateCancel
        }
        let recoveryMessage = L10n.tr("Finish backing up your recovery card, then retry installation.")
        guard model.sync.pendingCard == nil else {
            updater.quitBlocked(recoveryMessage)
            return .terminateCancel
        }
        guard !waiting else { return .terminateLater }
        waiting = true
        Task {
            if updater.phase == .installing { model.sync.cancelTransfersForUpdate() }
            let runtime = NativeBusinessHost.current
            let saved: Bool
            if let runtime { saved = await runtime.prepareGUIShutdown(model: model) }
            else { saved = await model.flushWorkspaceWrites() }
            let reply: @MainActor (Bool) -> Void = { allowed in
                self.waiting = false
                sender.reply(toApplicationShouldTerminate: allowed)
            }
            guard saved, model.sync.pendingCard == nil else {
                let reason = model.sync.pendingCard != nil ? recoveryMessage :
                    (runtime?.quitFailureMessage ?? L10n.tr("Workspace changes could not be saved. Retry installation."))
                updater.quitBlocked(reason)
                reply(false)
                return
            }
            updater.installBeforeQuit(reply: reply)
        }
        return .terminateLater
    }
}
