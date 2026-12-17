import AppKit
import TexoCore
import SwiftUI

/// The common path is one model menu. Endpoint details and tuning are optional.
struct CtxAgentAutoReviewSection: View {
    @Binding var defaults: CtxAgentReviewSettings
    @Binding var supplier: CtxAgentReviewSettings
    let groups: [CtxAgentReviewModelGroup]
    let currentProvider: String
    let currentModel: String
    var supportsGlobal = true
    var loading = false
    let refresh: () -> Void
    @State private var showingOverride = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Auto Review").font(.headline)
            if supportsGlobal {
                CtxAgentReviewFields(settings: $defaults, groups: groups, currentProvider: currentProvider,
                                     currentModel: currentModel, isGlobal: true, loading: loading, refresh: refresh)
                Divider()
                DisclosureGroup(isExpanded: $showingOverride) {
                    CtxAgentReviewFields(settings: $supplier, groups: groups, currentProvider: currentProvider,
                                         currentModel: currentModel, loading: loading, refresh: refresh)
                        .padding(.top, 8)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Set separately for the current provider")
                        Text(L10n.tr(supplier.modelLabel(currentProvider: currentProvider, groups: groups).map { "Overridden for:" + $0 }
                             ?? (supplier.hasModelOverride ? "Incomplete: choose a review model"
                                 : supplier.hasCustomParameters ? "Follow default model · custom parameters" : "Follow the Default Above")))
                            .font(.caption).foregroundStyle(AppTheme.mutedText)
                            .lineLimit(2).truncationMode(.middle)
                    }
                }
            } else {
                CtxAgentReviewFields(settings: $supplier, groups: groups, currentProvider: currentProvider,
                                     currentModel: currentModel, loading: loading, refresh: refresh)
            }
        }.disabled(loading)
    }
}

struct CtxAgentReviewFields: View {
    @Binding var settings: CtxAgentReviewSettings
    let groups: [CtxAgentReviewModelGroup]
    let currentProvider: String
    let currentModel: String
    var isGlobal = false
    var loading = false
    let refresh: () -> Void
    @State private var showingAdvanced = false
    @State private var anchor = MenuAnchor()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(L10n.tr(isGlobal ? "Default Review Model" : "Review Model"))
                Spacer(minLength: 12)
                Button {
                    anchor.popUp(SnapshotMenu(of: menu()))
                } label: {
                    Text(L10n.tr(settings.modelLabel(currentProvider: currentProvider, groups: groups)
                         ?? (settings.hasModelOverride ? "Choose a Review Model" : isGlobal ? "Automatic (Recommended)" : "Follow Default")))
                        .lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 310, alignment: .trailing)
                .background(MenuAnchorView(anchor: anchor))
            }
            Text(L10n.tr(isGlobal
                 ? (settings.hasModelOverride ? "All providers use this model by default, consuming quota from the chosen channel."
                    : "Prefers DeepSeek V4.1 Flash on Go; follows the main model when Go is not configured.")
                 : "Overrides the current provider only; choose \"Follow Default\" in the menu to clear it."))
                .font(.caption).foregroundStyle(AppTheme.mutedText).fixedSize(horizontal: false, vertical: true)
            DisclosureGroup(isExpanded: $showingAdvanced) {
                CtxAgentReviewAdvancedFields(settings: $settings, groups: groups, isGlobal: isGlobal,
                                            loading: loading, refresh: refresh).padding(.top, 8)
            } label: {
                Text(L10n.tr(settings.hasCustomParameters ? "Advanced · Customized" : "Advanced Parameters"))
                    .font(.caption).foregroundStyle(AppTheme.mutedText)
            }
            if let message = settings.validationMessage(global: isGlobal) {
                Text(message)
                    .font(.caption).foregroundStyle(AppTheme.stateFailed).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func menu() -> NSMenu {
        let menu = TexoMenu.make()
        menu.addSection("Review Model")
        menu.addActionItem(title: isGlobal ? "Automatic (restore default settings)" : "Follow Default (clear exception)") {
            settings = .init()
        }
        if !isGlobal && !currentModel.isEmpty {
            menu.addActionItem(title: "Current main model · " + currentModel) {
                settings.provider = nil; settings.baseURL = nil; settings.model = currentModel
            }
        }
        if !groups.isEmpty {
            menu.addSection("Models")
            for group in groups {
                menu.addSubmenu(group.title) { sub in
                    for model in group.models {
                        sub.addActionItem(title: model) {
                            var next = settings
                            group.select(model, in: &next)
                            settings = next
                        }
                    }
                }
            }
        }
        menu.addSection("Advanced")
        menu.addActionItem(title: "Specify…") { showingAdvanced = true }
        return menu
    }
}

struct CtxAgentReviewAdvancedFields: View {
    @Binding var settings: CtxAgentReviewSettings
    let groups: [CtxAgentReviewModelGroup]
    var isGlobal = false
    var loading = false
    let refresh: () -> Void

    private static let effortOptions: [SettingsChoiceMenu<String>.Option] = [
        "default", "none", "minimal", "low", "medium", "high", "xhigh", "max",
    ].map { .init(value: $0, title: $0) }

    private static let filterEffortOptions: [SettingsChoiceMenu<String>.Option] = [
        .init(value: "auto", title: "Automatic Minimum Level"),
    ] + effortOptions

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            providerPickerSection
            TextField("Review Model ID", text: reviewModelBinding)
            HStack {
                Button("Refresh Main Model List", action: refresh).disabled(loading)
                Spacer()
                Button("Restore Defaults") { settings.resetParameters() }
                    .disabled(!settings.hasCustomParameters)
            }.font(.caption)
            tokenLimitsSection
            thinkingSection
            HStack {
                Text("Per-Stage Timeout (s)")
                TextField("", value: $settings.timeoutSeconds, format: .number).frame(width: 90)
            }
            temperatureSection
            Text("Falls back to manual approval when parameters are unsupported, time out, or cannot be determined.")
                .font(.caption).foregroundStyle(AppTheme.mutedText)
        }.textFieldStyle(.roundedBorder)
    }

    private var reviewProviderBinding: Binding<String> {
        Binding(get: {
            guard let provider = settings.provider, let base = settings.baseURL else { return "" }
            return "\(provider)\n\(base)"
        }, set: { value in
            guard let group = groups.first(where: { $0.id == value }) else {
                settings.provider = nil; settings.baseURL = nil; settings.model = nil
                return
            }
            if settings.provider != group.provider || settings.baseURL != group.baseURL {
                group.select(group.preferredModel, in: &settings)
            }
        })
    }

    private var reviewModelBinding: Binding<String> {
        Binding(get: { settings.model ?? "" }, set: {
            let value = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            settings.model = value.isEmpty ? nil : value
        })
    }

    @ViewBuilder
    private var providerPickerSection: some View {
        if !groups.isEmpty {
            Picker("Review Provider", selection: reviewProviderBinding) {
                Text(L10n.tr(isGlobal ? "Choose a Provider" : "Current main task provider")).tag("")
                if let provider = settings.provider, let base = settings.baseURL,
                   !groups.contains(where: { $0.provider == provider && $0.baseURL == base }) {
                    let host = URLComponents(string: base)?.host ?? provider
                    Text("Current setting · \(host)").tag("\(provider)\n\(base)")
                }
                ForEach(groups) { Text($0.title).tag($0.id) }
            }
        }
    }

    @ViewBuilder
    private var tokenLimitsSection: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
            GridRow {
                Text("Filter Output Limit")
                TextField("", value: $settings.filterTokens, format: .number).frame(width: 90)
            }
            GridRow {
                Text("Review Output Limit")
                TextField("", value: $settings.reviewTokens, format: .number).frame(width: 90)
            }
        }
    }

    @ViewBuilder
    private var thinkingSection: some View {
        HStack {
            Text("Filter Thinking")
            Spacer()
            SettingsChoiceMenu(selection: Binding<String>(
                get: { settings.filterEffort ?? "auto" },
                set: { settings.filterEffort = $0 == "auto" ? nil : $0 }
            ), options: Self.filterEffortOptions)
        }
        HStack {
            Text("Review Thinking")
            Spacer()
            SettingsChoiceMenu(selection: Binding<String>(
                get: { settings.reviewEffort ?? "default" },
                set: { settings.reviewEffort = $0 == "default" ? nil : $0 }
            ), options: Self.effortOptions)
        }
    }

    @ViewBuilder
    private var temperatureSection: some View {
        HStack {
            Toggle("Fixed Temperature", isOn: Binding<Bool>(
                get: { settings.temperature != nil },
                set: { settings.temperature = $0 ? 0 : nil }
            )).toggleStyle(.checkbox)
            if settings.temperature != nil {
                TextField("0–1", value: Binding<Double>(
                    get: { settings.temperature ?? 0 },
                    set: { settings.temperature = $0 }
                ), format: .number)
                    .frame(width: 90)
            }
        }
    }
}
