import AppKit
import TexoCore
import SwiftUI

/// Export reuses texo-agent's redaction and offline viewer; the UI never reads model credentials.
struct CtxAgentLogsView: View {
    let sessionID: String
    let remote: String?
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: CtxAgentLogsViewModel

    init(sessionID: String, remote: String?) {
        self.sessionID = sessionID
        self.remote = remote
        _model = StateObject(wrappedValue: CtxAgentLogsViewModel(sessionID: sessionID, remote: remote))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text("Session Log").font(.title2.bold()); Spacer(); Button("Done") { dismiss() } }
            Text(L10n.tr("Session %@%@", sessionID, remote.map { L10n.tr(" · Remote %@", $0) } ?? L10n.tr(" · This Mac")))
                .font(.caption).foregroundStyle(AppTheme.mutedText).textSelection(.enabled)
            Text("By default keeps model requests and responses, tool output, approvals, and errors. Exports include the offline timeline and original files.")
                .fixedSize(horizontal: false, vertical: true)
            if remote == nil {
                Text(model.directory.path).font(.caption.monospaced()).foregroundStyle(AppTheme.mutedText).textSelection(.enabled)
                HStack {
                    Button("Show Log Folder") { NSWorkspace.shared.open(model.directory) }
                        .disabled(!model.directoryExists)
                    Button(model.exporting ? "Exporting…" : "Export and Open Visual Report") { export() }
                        .buttonStyle(.borderedProminent).disabled(model.exporting)
                }
                if let report = model.report {
                    Button("Show Report in Finder") { NSWorkspace.shared.activateFileViewerSelecting([report]) }
                }
            } else {
                Text("Full logs stay on the remote machine. Logs for same-named sessions are not shown locally.")
                    .foregroundStyle(AppTheme.mutedText)
                Button("Copy Remote Export Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.remoteCommand, forType: .string)
                    model.copiedRemoteCommand()
                }
            }
            if !model.status.isEmpty { Text(model.status).font(.caption).foregroundStyle(AppTheme.mutedText).textSelection(.enabled) }
            Text("The export is a snapshot at click time; running tasks keep recording. Share the entire report folder.")
                .font(.caption).foregroundStyle(AppTheme.mutedText)
        }.padding(24).frame(width: 560).background(AppTheme.canvas)
        .task { await model.refreshDirectory() }
    }
    private func export() {
        Task {
            if let report = await model.export(), !NSWorkspace.shared.open(report.appendingPathComponent("index.html")) {
                model.reportCouldNotOpen()
            }
        }
    }
}
