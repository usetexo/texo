import AppKit
import Combine
import TexoCore
import SwiftUI

@MainActor
enum RecoveryCardExportService {
    @discardableResult
    static func saveCard(key: RecoveryKey, account: String?) -> URL? {
        let panel = NSSavePanel()
        panel.title = L10n.tr("Save recovery card")
        panel.message = L10n.tr("Keep the recovery card offline or in a password manager, separate from the master password.")
        panel.nameFieldStringValue = RecoveryCardDocument.suggestedFilename(account: account)
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        let content = RecoveryCardDocument.formatText(key: key, account: account)
        do {
            try RecoveryCardDocument.writeSafeCardFile(text: content, to: url)
            return url
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.tr("Could not save recovery card")
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return nil
        }
    }
}

@MainActor
final class DiagnosticSummaryService: ObservableObject {
    static let shared = DiagnosticSummaryService()

    @Published private(set) var copying = false
    @Published private(set) var copiedAt: Date?
    @Published private(set) var lastSummary: String?
    @Published private(set) var error: String?

    private let ctxURL: URL?

    init(ctxURL: URL? = nil) {
        self.ctxURL = ctxURL ?? Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("texo")
    }

    func copySanitizedSummary(syncSignedIn: Bool) async {
        guard !copying else { return }
        copying = true
        error = nil
        defer { copying = false }

        let doctorRaw = await DiagnosticSummary.collectDoctorOutput(ctxURL: ctxURL)
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let installedCLIs = OnboardingCLIRecommendation.detectedCLIs(from: AgentTools.shared.statuses)
        let summary = DiagnosticSummary.format(
            appBuild: Build.sha,
            coreBuild: Build.coreSHA,
            osVersion: ProcessInfo.processInfo.operatingSystemVersion,
            arch: arch,
            syncSignedIn: syncSignedIn,
            installedCLIs: installedCLIs,
            doctorOutput: doctorRaw
        )
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(summary, forType: .string) else {
            error = L10n.tr("Could not write to the clipboard. Try again.")
            return
        }
        lastSummary = summary
        copiedAt = Date()
    }
}

@MainActor
final class RecoveryCardPresenter {
    private var observation: AnyCancellable?
    private var presenting = false

    init(sync: SyncCoordinator) {
        observation = sync.$pendingCard.removeDuplicates().sink { [weak self, weak sync] card in
            guard card != nil else { return }
            DispatchQueue.main.async {
                guard let sync else { return }
                self?.showPendingCard(sync)
            }
        }
    }

    private func showPendingCard(_ sync: SyncCoordinator) {
        guard !presenting, let key = sync.pendingCard, let id = sync.settingsPendingCard?.id else { return }
        presenting = true
        defer { presenting = false }

        let card = RecoveryCardSheet(key: key, account: sync.recoveryCardAccount) {
            if sync.confirmSettingsCard(id) {
                NSApp.stopModal()
            }
        }
        let host = NSHostingController(rootView: card)
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Recovery Card"
        panel.contentViewController = host
        panel.setContentSize(host.view.fittingSize)
        panel.center()
        NSApp.runModal(for: panel)
        panel.orderOut(nil)
    }
}

