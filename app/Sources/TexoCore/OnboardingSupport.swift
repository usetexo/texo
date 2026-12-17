import Darwin
import Foundation

public enum OnboardingCLIRecommendation {
    public struct DetectedCLI: Equatable, Sendable, Identifiable {
        public let id: String
        public let name: String
        public let version: String?
        public let onPath: Bool

        public init(id: String, name: String, version: String?, onPath: Bool) {
            self.id = id
            self.name = name
            self.version = version
            self.onPath = onPath
        }
    }

    public static func detectedCLIs(from statuses: [String: AgentToolStatus]) -> [DetectedCLI] {
        var result: [DetectedCLI] = []
        for id in AgentToolStatus.order {
            if let status = statuses[id], status.installed {
                result.append(DetectedCLI(
                    id: status.id,
                    name: status.name,
                    version: status.version,
                    onPath: status.onPath
                ))
            }
        }
        return result
    }

    public static func recommendedToolID(from statuses: [String: AgentToolStatus]) -> String? {
        for id in AgentToolStatus.panelTools {
            if statuses[id]?.installed == true {
                return id
            }
        }
        if let tool = statuses["deepseek-tui"], tool.installed, tool.onPath {
            return "deepseek-tui"
        }
        return nil
    }
}

public enum RecoveryCardDocument {
    public static func formatText(key: RecoveryKey, account: String?, createdAt: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let timestamp = formatter.string(from: createdAt)
        let accountLine = account
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? "Not specified"

        return """
        ============================================================
        Texo Zero-Knowledge Sync Recovery Card
        ============================================================

        Account: \(accountLine)
        Created (UTC): \(timestamp)

        Recovery Key:
        \(key.formatted)

        ------------------------------------------------------------
        Important Security Notice:
        1. This recovery key is shown only once when generated and is never uploaded in plaintext.
        2. Store this file offline in a safe location or password manager, separate from your master password.
        3. If you forget your master password and lose this recovery card, no one can recover your encrypted cloud data.
        4. This file does not contain your master password or login token.
        ============================================================
        """
    }

    public static func suggestedFilename(account: String?, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd"
        let stamp = formatter.string(from: date)
        if let account = account?.trimmingCharacters(in: .whitespacesAndNewlines), !account.isEmpty {
            let localPart = account.split(separator: "@", maxSplits: 1).first.map(String.init) ?? account
            let safe = localPart.map { ch -> Character in
                ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_") ? ch : "-"
            }
            let slug = String(safe).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            if !slug.isEmpty {
                return "texo-recovery-card-\(slug.prefix(24))-\(stamp).txt"
            }
        }
        return "texo-recovery-card-\(stamp).txt"
    }

    public static func writeSafeCardFile(text: String, to url: URL) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".texo-recovery-card-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: Data(text.utf8))
        try file.synchronize()
        try file.close()
        guard rename(temporary.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}

public struct RecoveryBackupState: Equatable, Sendable {
    public var hasCopied = false
    public var hasDownloaded = false
    public var understoodLossWarning = false
    public var secondaryConfirmed = false

    public init(
        hasCopied: Bool = false,
        hasDownloaded: Bool = false,
        understoodLossWarning: Bool = false,
        secondaryConfirmed: Bool = false
    ) {
        self.hasCopied = hasCopied
        self.hasDownloaded = hasDownloaded
        self.understoodLossWarning = understoodLossWarning
        self.secondaryConfirmed = secondaryConfirmed
    }

    public var hasSavedCard: Bool { hasCopied || hasDownloaded }
    public var canRequestFinalConfirmation: Bool { hasSavedCard && understoodLossWarning }
    public var canComplete: Bool { canRequestFinalConfirmation && secondaryConfirmed }
}

public enum DiagnosticSummary {
    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) != nil
    }

    private static func build(_ value: String) -> String {
        matches(value, #"\A[0-9a-f]{7,40}\z"#) ? value : "unknown"
    }

    private static func doctorFacts(_ output: String) -> String {
        var facts: [String] = []
        for entry in output.prefix(24_000).split(whereSeparator: \.isNewline) {
            let line = entry.trimmingCharacters(in: .whitespaces)
            switch line {
            case _ where matches(line, #"\Atexo +[0-9a-f]{7,40}\z"#),
                 _ where matches(line, #"\Abroker +[0-9a-f]{7,40} +pid +[0-9]{1,10}\z"#),
                 _ where matches(line, #"\ASessions +[0-9]+ active, [0-9]+ still running an older Core\z"#),
                 "broker    Not running (no listener on socket)":
                facts.append(line)
            case _ where matches(line, #"\A会话 +[0-9]+ 个活着，[0-9]+ 个还跑在旧版 core 上\z"#):
                let numbers = line.split { !$0.isNumber }.map(String.init)
                if numbers.count == 2 {
                    facts.append("Sessions  \(numbers[0]) active, \(numbers[1]) still running an older Core")
                }
            case "broker    没在跑（socket 上没人）":
                facts.append("broker    Not running (no listener on socket)")
            case _ where line.hasPrefix("hook      "):
                facts.append(line.hasPrefix("hook      ✗ ") ? "hook     missing or broken" : "hook     found")
            case _ where line.hasPrefix("Claude  "), _ where line.hasPrefix("Codex   "),
                 _ where line.hasPrefix("OpenCode "):
                let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                let name = fields[0]
                let detail = fields.count == 2 ? String(fields[1].drop(while: \.isWhitespace)) : ""
                let ready = matches(detail, #"\A[0-9]+ 个 hook 都在\z"#)
                    || detail == "状态插件在（V1 / V2）"
                    || matches(detail, #"\A[0-9]+ hooks? (present|installed)\z"#)
                    || detail.hasPrefix("status plugin present")
                facts.append("\(name)     \(ready ? "ready" : "needs check")")
            default:
                break
            }
        }
        return facts.isEmpty ? "No shareable status available" : facts.joined(separator: "\n")
    }

    public static func format(
        appBuild: String,
        coreBuild: String,
        osVersion: OperatingSystemVersion,
        arch: String,
        syncSignedIn: Bool,
        installedCLIs: [OnboardingCLIRecommendation.DetectedCLI],
        doctorOutput: String
    ) -> String {
        let clis = installedCLIs.compactMap { cli -> String? in
            guard AgentToolStatus.order.contains(cli.id) else { return nil }
            let version = cli.version.flatMap {
                matches($0, #"\A[vV]?[0-9]{1,5}(?:\.[0-9]{1,5}){1,3}\z"#) ? $0 : nil
            } ?? "unknown"
            let pathNote = cli.onPath ? "" : " (off-PATH)"
            return "\(cli.id)@\(version)\(pathNote)"
        }
        let mode = syncSignedIn ? "Cloud zero-knowledge sync signed in" : "Local mode (signed out)"
        let architecture = ["arm64", "x86_64"].contains(arch) ? arch : "unknown"
        let version = "\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)"
        return """
        ### Texo Diagnostic Summary (Redacted)
        - App Build: \(build(appBuild))
        - Core Build: \(build(coreBuild))
        - OS / Arch: macOS \(version) (\(architecture))
        - Mode: \(mode)
        - Detected CLIs: \(clis.isEmpty ? "none" : clis.joined(separator: ", "))

        #### texo doctor
        ```
        \(doctorFacts(doctorOutput))
        ```
        """
    }

    public static func collectDoctorOutput(ctxURL: URL?) async -> String {
        guard let ctxURL else {
            return "texo binary not found"
        }
        return await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = ctxURL
            process.arguments = ["doctor"]
            process.standardInput = FileHandle.nullDevice
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
            } catch {
                return "failed to run texo doctor: \(error.localizedDescription)"
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if output.isEmpty {
                return "texo doctor exited with code \(process.terminationStatus)"
            }
            return output
        }.value
    }

}
