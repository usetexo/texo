import Foundation

///
public struct AgentToolStatus: Decodable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let installed: Bool
    public let path: String?
    public let onPath: Bool
    public let version: String?
    public let methodLabel: String?
    public let latest: String?
    public let latestError: String?
    public let updateAvailable: Bool
    public let upgradeCommand: String?
    public let installCommand: String
    public let authMode: String?

    public init(
        id: String, name: String, installed: Bool, path: String? = nil, onPath: Bool = true,
        version: String? = nil, methodLabel: String? = nil, latest: String? = nil,
        latestError: String? = nil, updateAvailable: Bool = false, upgradeCommand: String? = nil,
        installCommand: String = "", authMode: String? = nil
    ) {
        self.id = id
        self.name = name
        self.installed = installed
        self.path = path
        self.onPath = onPath
        self.version = version
        self.methodLabel = methodLabel
        self.latest = latest
        self.latestError = latestError
        self.updateAvailable = updateAvailable
        self.upgradeCommand = upgradeCommand
        self.installCommand = installCommand
        self.authMode = authMode
    }

    public static let panelTools = ["claude", "codex", "opencode", "deepseek", "kimi", "grok", "antigravity", "minimax"]
    public static let order = panelTools + ["deepseek-tui"]

    public static func decodeReport(_ data: Data) throws -> [AgentToolStatus] {
        struct Report: Decodable { let tools: [AgentToolStatus] }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Report.self, from: data).tools
    }

    public enum Notice: Equatable, Sendable {
        case missing
        case update(from: String, to: String)
    }

    ///
    public func notice(dismissed: String?) -> Notice? {
        if !installed { return .missing }
        guard updateAvailable, let latest, latest != dismissed else { return nil }
        return .update(from: version ?? "?", to: latest)
    }
}

extension Session {
    public var agentTool: String? {
        guard let program = streamProgram,
              AgentToolStatus.panelTools.contains(program)
        else { return nil }
        return program
    }

    public var localAgentTool: String? { origin == nil ? agentTool : nil }
}

extension AgentToolStatus {
    public static func requiredForLaunch(command: [String], stream: Bool) -> String? {
        guard let first = command.first else { return nil }
        let binary = (first as NSString).lastPathComponent
        if stream {
            guard binary == "texo", command.count > 1 else { return nil }
            if command[1] == "claude-tmux-app" { return "claude" }
            return AgentToolStatus.panelTools.first { command[1] == "\($0)-app" }
        }
        if binary == "texo", let sub = command.dropFirst().first,
           ["grok-tui", "kimi-tui", "deepseek-tui"].contains(sub) { return sub == "deepseek-tui" ? sub : String(sub.dropLast(4)) }
        if binary == "dsh-tui" { return "deepseek-tui" }
        if binary == "texo" && command.dropFirst().first == "minimax-tui" { return "minimax" }
        if binary == "agy" { return "antigravity" }
        return AgentToolStatus.order.first { binary == ($0 == "minimax" ? "mcode" : $0) }
    }
}

extension BrokerRequest {
    public var agentToolToInstall: String? {
        guard case let .createSession(command, _, _, _, stream, _, _, _) = self else { return nil }
        return AgentToolStatus.requiredForLaunch(command: command, stream: stream)
    }
}

public enum ClaudeAuthMode: String, Equatable, Sendable {
    case oauth
    case apiKey = "api_key"
    case bedrock
    case vertex
    case foundry
    case unknown

    public var isConsumerOAuth: Bool { self == .oauth }

    public var isAPIOrCloud: Bool {
        self == .apiKey || self == .bedrock || self == .vertex || self == .foundry
    }

    public var displayLabel: String {
        switch self {
        case .oauth: L10n.tr("Personal OAuth subscription (Pro / Max)")
        case .apiKey: "Anthropic API Key"
        case .bedrock: "Amazon Bedrock"
        case .vertex: "Google Vertex AI"
        case .foundry: "Azure AI Foundry"
        case .unknown: L10n.tr("Not Detected")
        }
    }

    public var shortLabel: String {
        switch self {
        case .oauth: "Personal OAuth"
        case .apiKey: "API Key"
        case .bedrock: "Bedrock"
        case .vertex: "Vertex AI"
        case .foundry: "Azure Foundry"
        case .unknown: "Not Detected"
        }
    }

    public static func resolved(reported: String?, fallback: () -> ClaudeAuthMode = { detectLocal() }) -> ClaudeAuthMode {
        if let reported, let parsed = ClaudeAuthMode(rawValue: reported), parsed != .unknown {
            return parsed
        }
        let local = fallback()
        if local != .unknown { return local }
        if let reported, let parsed = ClaudeAuthMode(rawValue: reported) {
            return parsed
        }
        return .unknown
    }

    public static func detectLocal(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> ClaudeAuthMode {
        let customConfigDir = environment["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let configDir = (customConfigDir?.isEmpty == false)
            ? URL(fileURLWithPath: customConfigDir!, isDirectory: true)
            : home.appendingPathComponent(".claude", isDirectory: true)
        let metadataURL = (customConfigDir?.isEmpty == false)
            ? configDir.appendingPathComponent(".claude.json")
            : home.appendingPathComponent(".claude.json")
        return detectLocal(environment: environment, configDir: configDir, metadataURL: metadataURL)
    }

    public static func detectLocal(
        environment: [String: String],
        configDir: URL,
        metadataURL: URL
    ) -> ClaudeAuthMode {
        let settings = (try? Data(contentsOf: configDir.appendingPathComponent("settings.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let settingsEnv = settings?["env"] as? [String: Any]

        func isActive(_ key: String) -> Bool {
            if let val = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty, val != "0" {
                return true
            }
            if let val = (settingsEnv?[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty, val != "0" {
                return true
            }
            return false
        }

        if isActive("CLAUDE_CODE_USE_BEDROCK") { return .bedrock }
        if isActive("CLAUDE_CODE_USE_VERTEX") { return .vertex }
        if isActive("CLAUDE_CODE_USE_FOUNDRY") { return .foundry }
        if let helper = (settings?["apiKeyHelper"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !helper.isEmpty {
            return .apiKey
        }
        if isActive("ANTHROPIC_API_KEY") || isActive("ANTHROPIC_AUTH_TOKEN") {
            return .apiKey
        }
        if isActive("CLAUDE_CODE_OAUTH_TOKEN") { return .oauth }

        if let data = try? Data(contentsOf: metadataURL),
           let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let oauth = meta["oauthAccount"] as? [String: Any] {
            let uuid = (oauth["accountUuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let email = (oauth["emailAddress"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !uuid.isEmpty || !email.isEmpty {
                return .oauth
            }
        }
        return .unknown
    }
}
