import Foundation
import TexoCore

protocol QuotaRefreshing: Sendable {
    func readSnapshot() async throws -> FleetSnapshot
    func triggerProbe(agent: String, smart: Bool) async -> String?
}

struct LiveQuotaRefreshService: QuotaRefreshing {
    private let rootProvider: @Sendable () -> String

    init(rootProvider: @escaping @Sendable () -> String = { Paths.root() }) {
        self.rootProvider = rootProvider
    }

    func readSnapshot() async throws -> FleetSnapshot {
        let root = rootProvider()
        return try await Task.detached(priority: .utility) {
            try FleetSnapshot.read(root: root)
        }.value
    }

    func triggerProbe(agent: String, smart: Bool) async -> String? {
        guard ProcessInfo.processInfo.environment["TEXO_PROBE"] == nil else { return nil }
        guard let binary = Self.resolveTexoBinary() else {
            return L10n.tr("Texo executable not found")
        }
        let root = rootProvider()
        let normalizedAgent = agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedAgent.isEmpty else { return nil }

        return await Task.detached(priority: .utility) {
            let cwd = FileManager.default.isWritableFile(atPath: root) ? root : NSTemporaryDirectory()
            var arguments = ["session", "resources", "refresh", "--cwd", cwd, "--agent", normalizedAgent]
            if smart {
                arguments.append("--smart")
            }
            let process = Process()
            process.executableURL = binary
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            let out = Pipe()
            process.standardOutput = out
            process.standardError = out
            do {
                try process.run()
            } catch {
                return L10n.tr("Could not start Texo: %@", error.localizedDescription)
            }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if process.terminationStatus == 0 {
                return nil
            }
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                return L10n.tr("Quota check failed (exit code %lld)", process.terminationStatus)
            }
            let lastLine = text.split(separator: "\n").last.map(String.init) ?? text
            return String(lastLine.prefix(200))
        }.value
    }

    private static func resolveTexoBinary() -> URL? {
        if let override = ProcessInfo.processInfo.environment["TEXO_BIN"],
           !override.isEmpty,
           FileManager.default.isExecutableFile(atPath: override) {
            return URL(fileURLWithPath: override)
        }
        if let bundled = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("texo"),
           FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        return nil
    }
}
