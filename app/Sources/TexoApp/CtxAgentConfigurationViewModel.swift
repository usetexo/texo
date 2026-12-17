import TexoCore
import Combine
import Foundation

@MainActor
final class CtxAgentConfigurationViewModel: ObservableObject {
    @Published var provider: String { didSet { if oldValue != provider { selectProvider() }; updateReviewGroups() } }
    @Published var baseURL: String { didSet { updateReviewGroups() } }
    @Published var modelID: String { didSet { updateReviewGroups() } }
    @Published var apiKey = ""
    @Published var globalPermissionReview: CtxAgentReviewSettings
    @Published var permissionReview: CtxAgentReviewSettings
    @Published private(set) var reviewGroups: [CtxAgentReviewModelGroup] = []
    var availableModels: [String] { didSet { updateReviewGroups() } }
    @Published var configuration: CtxAgentConfigurationInfo? { didSet { updateReviewGroups() } }

    init(configuration: CtxAgentConfigurationInfo?, availableModels: [String] = []) {
        self.availableModels = availableModels
        self.configuration = configuration
        provider = configuration?.provider ?? "openai"
        baseURL = configuration?.baseURL ?? CtxAgentConfigurationInfo.defaultURL("openai")
        modelID = configuration?.model ?? ""
        permissionReview = configuration?.permissionReview ?? .init()
        globalPermissionReview = configuration?.globalPermissionReview ?? .init()
        updateReviewGroups()
    }
    private func updateReviewGroups() {
        let next = CtxAgentReviewModelGroup.make(channels: configuration?.providers ?? [], models: availableModels,
            currentProvider: configuration?.provider ?? provider, currentBaseURL: configuration?.baseURL ?? baseURL,
            currentModel: configuration?.model ?? modelID, suggestedReview: configuration?.defaultPermissionReview)
        if next != reviewGroups { reviewGroups = next }
    }
    var canKeepKey: Bool {
        let base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let saved = configuration?.providers?.first(where: {
            $0.provider == provider && $0.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == base
        }) { return saved.hasKey }
        return configuration?.provider == provider && configuration?.hasKey == true
            && configuration?.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == base
    }
    var valid: Bool {
        guard let url = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme ?? ""), !(url.host ?? "").isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return false }
        return (provider.hasPrefix("opencode-") || !modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            && (!apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || canKeepKey || provider == "opencode-zen") && permissionReview.valid && globalPermissionReview.validGlobal
    }
    private func selectProvider() {
        let saved = configuration?.providers?.first { $0.provider == provider }
        baseURL = saved?.baseURL ?? CtxAgentConfigurationInfo.defaultURL(provider)
        modelID = saved?.model ?? CtxAgentConfigurationInfo.defaultModel(provider)
        apiKey = ""; permissionReview = saved?.permissionReview ?? .init()
    }
    @discardableResult func apply(using model: AgentStreamModel, requestID: String? = nil, runtimeEpoch: String? = nil) -> Bool {
        guard valid, model.configureCtxAgent(provider: provider,
            baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            model: modelID.isEmpty && provider.hasPrefix("opencode-") ? (provider == "opencode-go" ? "kimi-k2.6" : "big-pickle") : modelID.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKey: apiKey, permissionReview: permissionReview, globalPermissionReview: configuration?.supportsGlobalPermissionReview == true ? globalPermissionReview : nil,
            requestID:requestID,runtimeEpoch:runtimeEpoch) else { return false }
        apiKey = ""
        return true
    }
}
