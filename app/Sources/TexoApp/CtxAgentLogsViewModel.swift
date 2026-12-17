import Combine
import TexoCore
import Foundation

@MainActor
final class CtxAgentLogsViewModel: ObservableObject {
    let sessionID: String
    let remote: String?
    let directory: URL
    @Published private(set) var directoryExists = false
    @Published private(set) var exporting = false
    @Published private(set) var status = ""
    @Published private(set) var report: URL?
    private let service: any AgentLogExporting
    init(sessionID: String, remote: String?, service: any AgentLogExporting = AgentLogExportService()) {
        self.sessionID = sessionID
        self.remote = remote
        self.service = service
        directory = URL(fileURLWithPath: Paths.root()).appendingPathComponent("agents/\(sessionID)", isDirectory: true)
    }
    func refreshDirectory() async {
        guard remote == nil else { return }
        directoryExists = await service.directoryExists(sessionID: sessionID)
    }
    func export() async -> URL? {
        guard !exporting, remote == nil else { return nil }
        exporting = true; status = "Generating report…"
        defer { exporting = false }
        do {
            let result = try await service.export(sessionID: sessionID)
            report = result; status = "Report exported."
            return result
        } catch { status = L10n.tr("Could not export logs: %@", error.localizedDescription); return nil }
    }
    func reportCouldNotOpen() { status = "Report exported; open index.html in Finder." }
    func copiedRemoteCommand() { status = "Copied. Run it in a remote terminal, then download the whole report folder and open it here." }
    var remoteCommand: String {
        let quoted = "'" + sessionID.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "texo-agent --home \"${TEXO_HOME:-$HOME/.texo}/agents\" --session \(quoted) logs export --output \"$HOME/texo-report-\(UUID().uuidString)\""
    }
}
