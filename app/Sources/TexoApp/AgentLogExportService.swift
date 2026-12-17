import TexoCore
import Foundation

@MainActor
protocol AgentLogExporting {
    func export(sessionID: String) async throws -> URL
    func directoryExists(sessionID: String) async -> Bool
}

@MainActor
final class AgentLogExportService: AgentLogExporting {
    private var processes: [UUID: Process] = [:]
    private let root: URL
    init(root: URL = URL(fileURLWithPath: Paths.root())) { self.root = root }

    func directoryExists(sessionID: String) async -> Bool {
        guard BuildEdition.current.agentDiagnosticsEnabled else { return false }
        let path = root.appendingPathComponent("agents/\(sessionID)").path
        return await Task.detached(priority: .utility) { FileManager.default.fileExists(atPath: path) }.value
    }
    func export(sessionID: String) async throws -> URL {
        guard BuildEdition.current.agentDiagnosticsEnabled else { throw ExportError.diagnosticsDisabled }
        let home = root.appendingPathComponent("agents", isDirectory: true)
        let parent = root.appendingPathComponent("log-reports", isDirectory: true)
        let destination = parent.appendingPathComponent("\(sessionID)-\(UUID().uuidString)", isDirectory: true)
        try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }.value
        guard let binary = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("texo-agent") else {
            throw ExportError.unavailable
        }
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            do {
                processes[id] = try CtxCommand.run(ctx: binary,
                    arguments: ["--home", home.path, "--session", sessionID, "logs", "export", "--output", destination.path],
                    onLine: { _ in }, onExit: { [self] outcome in
                        Task { @MainActor in
                            processes[id] = nil
                            if outcome == .succeeded { continuation.resume(returning: destination) }
                            else { continuation.resume(throwing: ExportError.failed) }
                        }
                    })
            } catch { continuation.resume(throwing: error) }
        }
    }
    enum ExportError: LocalizedError {
        case unavailable, failed, diagnosticsDisabled
        var errorDescription: String? {
            switch self {
            case .diagnosticsDisabled: L10n.tr("Agent diagnostic logs are unavailable in the public edition.")
            case .unavailable: L10n.tr("Could not find the texo-agent executable.")
            case .failed: L10n.tr("Export failed. Check the log directory, available disk space, and permissions on the agent configuration.")
            }
        }
    }
}
