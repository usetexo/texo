import Foundation

public struct CtxAgentReviewSettings: Codable, Equatable, Sendable {
    public var model: String? = nil
    public var provider: String? = nil
    public var baseURL: String? = nil
    public var filterEffort: String? = nil
    public var reviewEffort: String? = nil
    public var filterTokens: Int = 2048
    public var reviewTokens: Int = 8192
    public var timeoutSeconds: Int = 120
    public var temperature: Double? = nil
    public init() {}
    public var validGlobal: Bool { valid && (self == Self() || (provider != nil && baseURL != nil && model != nil)) }
    public var valid: Bool {
        (model == nil || !(model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
            && (provider == nil) == (baseURL == nil)
            && (provider == nil || !(model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
            && (baseURL == nil || URLComponents(string: baseURL!.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                guard ["http", "https"].contains($0.scheme ?? ""), !($0.host ?? "").isEmpty,
                      $0.user == nil, $0.password == nil, $0.query == nil, $0.fragment == nil else { return nil }
                return true
            } == true)
            && (1...8192).contains(filterTokens) && (64...32768).contains(reviewTokens)
            && (1...120).contains(timeoutSeconds)
            && (temperature == nil || (temperature!.isFinite && (0...1).contains(temperature!)))
    }
    enum CodingKeys: String, CodingKey {
        case model, provider, temperature
        case baseURL = "base_url"
        case filterEffort = "filter_effort", reviewEffort = "review_effort"
        case filterTokens = "filter_tokens", reviewTokens = "review_tokens", timeoutSeconds = "timeout_seconds"
    }
}

/// Safe endpoint metadata shared by settings and the model picker.
public struct CtxAgentProviderSettings: Codable, Equatable, Sendable, Identifiable {
    public var provider: String
    public var baseURL: String
    public var model: String
    public var hasKey: Bool
    public var permissionReview: CtxAgentReviewSettings?
    public var id: String { provider + ":" + baseURL }
    public var name: String { Self.name(provider) }
    public static func name(_ provider: String) -> String {
        switch provider {
        case "opencode-go": "OpenCode Go"
        case "opencode-zen": "OpenCode Zen"
        case "qianfan-token-plan": "Baidu Qianfan Token Plan"
        case "kimi-code": "Kimi Coding Plan"
        case "anthropic": "Anthropic"
        case "openai-responses": "OpenAI Responses"
        default: L10n.tr("OpenAI-compatible")
        }
    }
    enum CodingKeys: String, CodingKey {
        case provider, model
        case baseURL = "base_url", hasKey = "has_key", permissionReview = "permission_review"
    }
}

public struct CtxAgentSettingsSnapshot: Codable, Equatable, Sendable {
    public var provider: String
    public var baseURL: String
    public var model: String
    public var hasKey: Bool
    public var path: String?
    public var permissionReview: CtxAgentReviewSettings? = nil
    public var globalPermissionReview: CtxAgentReviewSettings? = nil
    public var defaultPermissionReview: CtxAgentReviewSettings? = nil
    public var providers: [CtxAgentProviderSettings]? = nil

    enum CodingKeys: String, CodingKey {
        case provider, model, providers
        case permissionReview = "permission_review", globalPermissionReview = "global_permission_review", defaultPermissionReview = "default_permission_review"
        case baseURL = "base_url", hasKey = "has_key", path = "config_path"
    }
}

public struct CtxAgentSettingsDraft: Encodable, Sendable {
    public var provider: String
    public var baseURL: String
    public var model: String
    public var apiKey: String
    public var permissionReview: CtxAgentReviewSettings?
    public var globalPermissionReview: CtxAgentReviewSettings?

    public init(provider: String, baseURL: String, model: String, apiKey: String, permissionReview: CtxAgentReviewSettings? = nil, globalPermissionReview: CtxAgentReviewSettings? = nil) {
        self.provider = provider; self.baseURL = baseURL; self.model = model; self.apiKey = apiKey; self.permissionReview = permissionReview; self.globalPermissionReview = globalPermissionReview
    }

    enum CodingKeys: String, CodingKey {
        case provider, model
        case baseURL = "base_url", apiKey = "api_key", permissionReview = "permission_review", globalPermissionReview = "global_permission_review"
    }
}

public struct CtxAgentSettingsReply: Decodable, Sendable {
    public var ok: Bool
    public var error: String?
    public var configuration: CtxAgentSettingsSnapshot?
    public var models: [String]?
    public var skipped: Int?
    public var publicCatalog: Bool?
    enum CodingKeys: String, CodingKey {
        case ok, error, configuration, models, skipped
        case publicCatalog = "public_catalog"
    }
}

public enum CtxAgentSettingsClient {
    public enum Command: String, Sendable { case show, models, save }
    public struct Failure: LocalizedError, Sendable {
        public var errorDescription: String?
    }

    /// The agent owns the private file and authentication. Swift only receives public metadata.
    /// No credentials in command arguments, app settings, sync state or subprocess diagnostics.
    public static func call(binary: URL, command: Command, draft: CtxAgentSettingsDraft? = nil,
                            configurationURL: URL? = nil) async throws -> CtxAgentSettingsReply {
        let input = try draft.map { try JSONEncoder().encode($0) + Data("\n".utf8) } ?? Data()
        return try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = binary
            process.arguments = (configurationURL.map { ["--config", $0.path] } ?? []) + ["settings", command.rawValue]
            let stdin = Pipe(), output = Pipe()
            process.standardInput = stdin
            process.standardOutput = output
            // Never forward process diagnostics, which could come from a credential helper.
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { throw Failure(errorDescription: L10n.tr("Could not start Texo Agent. Update or reinstall Texo.")) }
            let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            watchdog.schedule(deadline: .now() + 50)
            watchdog.setEventHandler { if process.isRunning { process.terminate() } }
            watchdog.resume()
            defer { watchdog.cancel() }
            do { try stdin.fileHandleForWriting.write(contentsOf: input) } catch {
                if process.isRunning { process.terminate() }
            }
            try? stdin.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0, let reply = try? JSONDecoder().decode(CtxAgentSettingsReply.self, from: data) else {
                throw Failure(errorDescription: L10n.tr("Texo Agent returned no valid configuration. Check the configuration file permissions or update the agent."))
            }
            guard reply.ok else { throw Failure(errorDescription: reply.error ?? L10n.tr("Could not apply configuration. Try again.")) }
            return reply
        }.value
    }
}
