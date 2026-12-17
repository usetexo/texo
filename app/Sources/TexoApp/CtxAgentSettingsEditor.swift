import TexoCore
import Combine
import Foundation

@MainActor
final class CtxAgentSettingsEditor: ObservableObject {
    @Published var provider = "openai" { didSet { updateReviewGroups() } }
    @Published var baseURL = "https://api.openai.com/v1" { didSet { updateReviewGroups() } }
    @Published var model = "" { didSet { updateReviewGroups() } }
    @Published var apiKey = ""
    @Published var permissionReview = CtxAgentReviewSettings()
    @Published var globalPermissionReview = CtxAgentReviewSettings()
    @Published var models: [String] = [] { didSet { updateReviewGroups() } }
    @Published var manual = false
    @Published var busy = false
    @Published var loaded = false
    @Published var status = ""
    @Published var catalogStatus = ""
    @Published var saved: CtxAgentSettingsSnapshot? { didSet { updateReviewGroups() } }
    @Published private(set) var reviewGroups: [CtxAgentReviewModelGroup] = []
    let binary: URL
    typealias Caller = @Sendable (URL, CtxAgentSettingsClient.Command, CtxAgentSettingsDraft?) async throws -> CtxAgentSettingsReply
    private let call: Caller

    init(binary: URL? = nil, call: @escaping Caller = { binary, command, draft in
        try await CtxAgentSettingsClient.call(binary: binary, command: command, draft: draft)
    }) {
        self.binary = binary ?? Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("texo-agent")
        self.call = call
    }
    private func updateReviewGroups() {
        let next = CtxAgentReviewModelGroup.make(channels: saved?.providers ?? [], models: models,
            currentProvider: provider, currentBaseURL: baseURL, currentModel: model, suggestedReview: saved?.defaultPermissionReview)
        if next != reviewGroups { reviewGroups = next }
    }
    var draft: CtxAgentSettingsDraft {
        .init(provider: provider, baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
              model: model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && provider.hasPrefix("opencode-") ? (provider == "opencode-go" ? "kimi-k2.6" : "big-pickle") : model.trimmingCharacters(in: .whitespacesAndNewlines), apiKey: apiKey, permissionReview: permissionReview, globalPermissionReview: globalPermissionReview)
    }
    var selectedSavedProvider: CtxAgentProviderSettings? {
        saved?.providers?.first { $0.provider == provider && $0.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == draft.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
    }
    var canKeepKey: Bool {
        if let selected = selectedSavedProvider { return selected.hasKey }
        return saved?.provider == provider && saved?.hasKey == true && saved?.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            == draft.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
    var usesGoPreset: Bool { provider.hasPrefix("opencode-") && baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == CtxAgentConfigurationInfo.defaultURL(provider) }
    var validURL: Bool {
        guard let url = URLComponents(string: draft.baseURL) else { return false }
        return ["http", "https"].contains(url.scheme ?? "") && !(url.host ?? "").isEmpty
            && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil
    }
    var hasKey: Bool { !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || canKeepKey }
    var canFetch: Bool { loaded && !busy && validURL && (hasKey || provider.hasPrefix("opencode-")) }
    var canSave: Bool { loaded && !busy && validURL && (hasKey || provider == "opencode-zen") && !draft.model.isEmpty && permissionReview.valid && globalPermissionReview.validGlobal }

    func invalidateCatalog() { models = []; catalogStatus = ""; status = "" }
    func changeProvider(_ next: String) {
        guard provider != next else { return }
        provider = next
        let previous = saved?.providers?.first { $0.provider == next }
        baseURL = previous?.baseURL ?? CtxAgentConfigurationInfo.defaultURL(next)
        model = previous?.model ?? CtxAgentConfigurationInfo.defaultModel(next)
        apiKey = ""; permissionReview = previous?.permissionReview ?? .init(); manual = false; invalidateCatalog()
    }
    func load() async {
        guard !loaded && !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let reply = try await call(binary, .show, nil)
            guard let value = reply.configuration else { return }
            saved = value; provider = value.provider; baseURL = value.baseURL; model = value.model
            permissionReview = value.permissionReview ?? .init()
            globalPermissionReview = value.globalPermissionReview ?? .init()
            loaded = true
        } catch { status = error.localizedDescription }
    }
    @discardableResult func fetch() async -> Bool {
        guard canFetch else { return false }
        busy = true; catalogStatus = L10n.tr("Fetching model list…")
        defer { busy = false }
        do {
            let reply = try await call(binary, .models, draft)
            models = reply.models ?? []
            catalogStatus = L10n.tr("Models retrieved: %lld.", models.count)
            if provider == "qianfan-token-plan" { catalogStatus += L10n.tr(" Official Qianfan Token Plan catalog. New model IDs can be entered manually.") }
            else if reply.publicCatalog == true { catalogStatus += L10n.tr(" Public catalog. Availability depends on your quota, region, and client.") }
            else { catalogStatus += L10n.tr(" Select a model that supports chat and tool calls.") }
            if let count = reply.skipped, count > 0 { catalogStatus += L10n.tr(" Models shown without protocol support: %lld.", count) }
            if models.isEmpty { catalogStatus += L10n.tr(" You can enter a model ID manually."); manual = true }
            else if model.isEmpty, let first = models.first { model = first; manual = false }
            return true
        } catch { models = []; catalogStatus = error.localizedDescription; manual = true; return false }
    }
    func save() async -> String? {
        guard canSave else { return nil }
        busy = true; status = L10n.tr("Saving…")
        defer { busy = false }
        do {
            let reply = try await call(binary, .save, draft)
            guard let value = reply.configuration else { return nil }
            saved = value; model = value.model; baseURL = value.baseURL; apiKey = ""
            permissionReview = value.permissionReview ?? .init()
            globalPermissionReview = value.globalPermissionReview ?? .init()
            status = L10n.tr("Saved. New local sessions load this automatically. Supported connected sessions apply it when idle.")
            return value.path
        } catch { status = error.localizedDescription; return nil }
    }
}

