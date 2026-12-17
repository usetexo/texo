import TexoCore
import SwiftUI

struct CtxAgentConfigurationView: View {
    @ObservedObject var model: AgentStreamModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var form: CtxAgentConfigurationViewModel

    @State private var draftProfile: String?

    init(model: AgentStreamModel) {
        _model = ObservedObject(wrappedValue: model)
        _form = StateObject(wrappedValue: CtxAgentConfigurationViewModel(configuration: model.ctxAgentConfiguration, availableModels: model.models.map(\.id)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Texo Agent Configuration").font(.title2.weight(.semibold))
            Text(saveTargetHint)
                .font(.callout).foregroundStyle(AppTheme.mutedText)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    providerForm
                    goPoolSection
                    CtxAgentAutoReviewSection(defaults: $form.globalPermissionReview, supplier: $form.permissionReview,
                                              groups: form.reviewGroups, currentProvider: form.provider, currentModel: form.modelID,
                                              supportsGlobal: form.configuration?.supportsGlobalPermissionReview == true) {
                        model.refreshModels()
                    }
                    footerHints
                }
            }.frame(maxHeight: 560)
            actionRow
        }
        .padding(24).frame(width: 530)
        .background(AppTheme.canvas)
        .onChange(of: model.ctxAgentConfiguration) { _, value in form.configuration = value }
        .onChange(of: model.models) { _, value in form.availableModels = value.map(\.id) }
        .task(id: goPoolTaskID) {
            draftProfile = nil
            model.queryGoPool()
        }
        .onDisappear { form.apiKey = "" }
    }

    private var saveTargetHint: String {
        let target = model.agentRemote.map { L10n.tr("Remote %@", $0) } ?? L10n.tr("This Mac")
        return L10n.tr("Save on %@. Changes apply to this session immediately and load automatically for new sessions.", target)
    }

    private var goPoolTaskID: String? {
        model.connected && model.supportsGoPool ? (model.remoteConfigurationRuntimeEpoch ?? "") : nil
    }

    @ViewBuilder
    private var providerForm: some View {
        Form {
            Picker("Provider", selection: $form.provider) {
                Text("OpenCode Go").tag("opencode-go")
                Text("OpenCode Zen").tag("opencode-zen")
                Text("Baidu Qianfan Token Plan").tag("qianfan-token-plan")
                Text("Kimi Coding Plan").tag("kimi-code")
                Text("OpenAI Responses").tag("openai-responses")
                Text("OpenAI Compatible · Chat Completions").tag("openai")
                Text("Anthropic Messages").tag("anthropic")
            }
            if !form.provider.hasPrefix("opencode-") || form.baseURL != CtxAgentConfigurationInfo.defaultURL(form.provider) {
                TextField("Endpoint", text: $form.baseURL)
                TextField("Model ID", text: $form.modelID)
            }
            LabeledContent("API Key") {
                SecureField(form.canKeepKey ? "Leave empty to keep current credentials" : "Enter API Key", text: $form.apiKey)
            }
        }
        .formStyle(.columns)
        .fixedSize(horizontal: false, vertical: true)
        .textFieldStyle(.roundedBorder)
    }

    @ViewBuilder
    private var goPoolSection: some View {
        if model.supportsGoPool && form.provider == "opencode-go" && model.ctxAgentConfiguration?.provider == form.provider {
            Text("OpenCode Go Account Pool").font(.headline)
            if let pool = model.goPool {
                Text(L10n.tr("Machine default · %@\nCurrent session · %@\nLast attempted · %@",
                             pool.machine, pool.fixed ?? L10n.tr("Automatic Pool"), pool.last ?? L10n.tr("None")))
                TimelineView(.periodic(from: .now, by: 1)) { time in
                    VStack(alignment: .leading) {
                        ForEach(pool.members) { member in
                            Text(poolMemberLine(member, elapsed: Int(time.date.timeIntervalSince(pool.received))))
                        }
                    }.monospacedDigit()
                }
                if model.canChooseProfile {
                    let selection = Binding<String>(
                        get: { draftProfile ?? pool.fixed ?? "" },
                        set: { draftProfile = $0 }
                    )
                    Picker("Account", selection: selection) {
                        Text("Automatic Pool").tag("")
                        ForEach(pool.members) { member in
                            Text(member.id).tag(member.id).disabled(!member.enabled)
                        }
                    }
                    HStack {
                        Button("Apply to Current Session Only") { submitProfile(pool, save: false) }
                        Button("Save as Machine Default") { submitProfile(pool, save: true) }
                    }.disabled(!model.canConfigureCtxAgent || !pool.accepts(draftProfile ?? pool.fixed ?? ""))
                }
            }
            Button("Refresh Pool") { model.queryGoPool() }
        }
    }

    @ViewBuilder
    private var footerHints: some View {
        if form.provider == "kimi-code" {
            Text("Enter your Kimi Coding Plan API key; after saving, choose from the models available to the account. For overseas access use https://api.kimi.ai/coding/v1. The previous provider configuration is preserved.")
                .font(.caption).foregroundStyle(AppTheme.mutedText)
        }
        if form.provider == "qianfan-token-plan" {
            Text("Enter the Qianfan Token Plan personal key; after saving, switch provider and model in the model menu. The previous provider configuration is preserved.")
                .font(.caption).foregroundStyle(AppTheme.mutedText)
        }
        if form.provider.hasPrefix("opencode-") {
            Text("Official Go and Zen endpoints reuse saved keys. Choose models in the chat submenu; free, paid, and not-yet-supported models are all listed. Zen free models may restrict the OpenCode client; paid models use your balance.")
                .font(.caption).foregroundStyle(AppTheme.mutedText)
        }
        Text("Keys are stored only in the executing machine's private configuration, never in session logs or panel caches. Saving makes no paid model calls.")
            .font(.caption).foregroundStyle(AppTheme.mutedText)
        if let path = model.ctxAgentConfiguration?.path {
            Text(path).font(.caption.monospaced()).foregroundStyle(AppTheme.mutedText).textSelection(.enabled)
        }
        if !model.ctxConfigurationStatus.isEmpty {
            Text(model.ctxConfigurationStatus).font(.callout).textSelection(.enabled)
        }
    }

    @ViewBuilder
    private var actionRow: some View {
        HStack {
            Spacer()
            Button("Close") { form.apiKey = ""; dismiss() }.keyboardShortcut(.cancelAction)
            Button("Save and Apply") {
                form.apply(using: model)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!form.valid || !model.canConfigureCtxAgent)
        }
    }

    private func poolMemberLine(_ member: GoPoolSnapshot.Member, elapsed: Int) -> String {
        let base = "\(member.id) · \(member.status(elapsed: elapsed))"
        if let status = member.limitStatus {
            return base + L10n.tr(" · Rate limit status: %lld", status)
        }
        return base
    }
    private func submitProfile(_ pool: GoPoolSnapshot, save: Bool) {
        model.chooseGoProfile(draftProfile ?? pool.fixed ?? "", save: save)
        draftProfile = nil
    }
}
