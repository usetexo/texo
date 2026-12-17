import AppKit
import Combine
import SwiftUI
import TexoCore

///
@MainActor
final class CtxAgentSettingsPart: SettingsPart {
    private let model: WorkspaceModel
    private let editor: CtxAgentSettingsEditor
    private let part: SettingsRebuildingPart
    private var changes: AnyCancellable?
    var view: NSView { part.view }

    private static let providers: [(value: String, title: String)] = [
        ("opencode-go", "OpenCode Go"), ("opencode-zen", "OpenCode Zen"), ("qianfan-token-plan", "Baidu Qianfan Token Plan"),
        ("kimi-code", "Kimi Coding Plan"), ("openai-responses", "Custom API · Responses"),
        ("openai", "Custom API · Chat Completions"), ("anthropic", "Custom API · Anthropic"),
    ]

    init(model: WorkspaceModel, editor: CtxAgentSettingsEditor = CtxAgentSettingsEditor()) {
        self.model = model
        self.editor = editor
        part = SettingsRebuildingPart(signature: { [editor] in
            [editor.provider, editor.baseURL.isEmpty ? "" : "url", "\(editor.usesGoPreset)", "\(editor.canKeepKey)",
             editor.models.joined(separator: ","), editor.model, "\(editor.manual)", "\(editor.busy)", "\(editor.loaded)",
             editor.status, editor.catalogStatus, "\(editor.canFetch)", "\(editor.canSave)",
             String(describing: editor.globalPermissionReview), String(describing: editor.permissionReview),
             editor.reviewGroups.map(\.id).joined(separator: ",")] as [String]
        }) { NSView() }
        part.rebuild = { [weak self] in self?.build() ?? NSView() }
        part.refresh(force: true)
        changes = editor.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.part.refresh() } }
        }
        Task { await editor.load() }
    }

    func refresh() { part.refresh() }
    func dispose() { editor.apiKey = "" }

    private func build() -> NSView {
        let editor = editor, model = model
        let locked = editor.busy || !editor.loaded
        var items: [NSView] = []

        let provider = ToolKit.choiceMenu(Self.providers.map { ($0.title, true) },
                                          selected: Self.providers.firstIndex { $0.value == editor.provider } ?? -1,
                                          width: 260) { index in editor.changeProvider(Self.providers[index].value) }
        provider.isEnabled = !locked
        items += [ToolKit.row("Provider", control: provider), ToolKit.divider()]
        if editor.provider.hasPrefix("opencode-") {
            items.append(SettingsKit.caption("Go and Zen can be used together; official endpoints reuse saved keys. The model menu lists all results grouped by channel; Zen paid models bill by usage, and free models may restrict the OpenCode client."))
        }
        if editor.provider == "kimi-code" {
            items.append(SettingsKit.caption("Enter your Kimi Coding Plan API key; after saving you can switch in the chat model menu. For overseas access use https://api.kimi.ai/coding/v1."))
        }
        if !editor.usesGoPreset {
            let (box, field) = SettingsKit.field(editor.baseURL, placeholder: "https://…/v1", width: 260, ascii: true, id: "ctx.baseURL")
            field.isEnabled = !locked
            field.onChange = { editor.baseURL = $0; editor.invalidateCatalog() }
            items += [ToolKit.row("Endpoint", detail: "Enter the API root URL without /responses, /messages, or /chat/completions.", control: box),
                      ToolKit.divider()]
        }
        let keyDetail = editor.canKeepKey ? "Credentials saved; leave empty to keep them."
            : editor.provider == "qianfan-token-plan" ? "Enter the Token Plan personal key. Each provider's settings are stored separately."
            : "Enter the API key for the selected service. Each provider's settings are stored separately."
        let (keyBox, key) = SettingsKit.secureField(editor.apiKey, placeholder: editor.canKeepKey ? "Saved · leave empty to keep" : "API Key",
                                                    width: 260, ascii: true, id: "ctx.apiKey")
        key.isEnabled = !locked
        key.onChange = { editor.apiKey = $0; editor.invalidateCatalog() }
        items += [ToolKit.row("API Key", detail: keyDetail, control: keyBox), ToolKit.divider()]

        if editor.usesGoPreset {
            items.append(SettingsKit.caption("Choose models in the chat UI; quotas are also visible in sessions.", vertical: 12))
        } else {
            var options: [(String, String)] = []
            if editor.model.isEmpty { options.append(("", "Fetch and choose a model")) }
            else if !editor.models.contains(editor.model) { options.append((editor.model, L10n.tr("%@ (current)", editor.model))) }
            options += editor.models.map { ($0, $0) }
            let models = ToolKit.choiceMenu(options.map { ($0.1, true) }, selected: options.firstIndex { $0.0 == editor.model } ?? -1,
                                            width: 260) { index in editor.model = options[index].0 }
            models.isEnabled = !(editor.busy || editor.models.isEmpty)
            let fetch = ToolKit.button(editor.models.isEmpty ? "Fetch Models" : "Refresh Models") { Task { await editor.fetch() } }
            fetch.isEnabled = editor.canFetch
            let manual = SettingsKit.checkbox("Enter Manually", on: editor.manual) { editor.manual = $0 }
            manual.isEnabled = !editor.busy
            var column: [NSView] = [models, ToolKit.hstack([ToolKit.spacer(), fetch, manual], spacing: 8)]
            if editor.manual {
                let (box, field) = SettingsKit.field(editor.model, placeholder: "Model ID", width: 260, ascii: true, id: "ctx.model")
                field.isEnabled = !editor.busy
                field.onChange = { editor.model = $0 }
                column.append(box)
            }
            let stack = ToolKit.vstack(column, spacing: 8, stretch: false)
            stack.alignment = .trailing
            stack.setHuggingPriority(.required, for: .horizontal)
            items.append(ToolKit.row("Available Models", detail: "Fetches the model list for the selected service without starting a model conversation.", control: stack))
            if !editor.catalogStatus.isEmpty {
                items.append(SettingsKit.caption(editor.catalogStatus, vertical: 0))
                items.append(SettingsKit.padded(NSView(), vertical: 6))
            }
        }
        items.append(ToolKit.divider())
        let review = CtxAgentReviewView(
            defaults: .init(get: { editor.globalPermissionReview }, set: { editor.globalPermissionReview = $0 }),
            supplier: .init(get: { editor.permissionReview }, set: { editor.permissionReview = $0 }),
            groups: editor.reviewGroups, currentProvider: editor.provider, currentModel: editor.draft.model,
            enabled: editor.loaded && !editor.busy) { Task { await editor.fetch() } }
        items += [SettingsKit.padded(review, vertical: 12), ToolKit.divider()]

        var bar: [NSView] = []
        if editor.busy { bar.append(SettingsSections.spinner()) }
        bar.append(ToolKit.label(editor.status, size: MacType.secondary, color: NativePanePalette.mutedText))
        bar.append(ToolKit.spacer())
        if !editor.loaded {
            let reload = ToolKit.button("Reload") { Task { await editor.load() } }
            reload.isEnabled = !editor.busy
            bar.append(reload)
        }
        let save = ToolKit.button("Save and Apply", .primary) {
            Task { if let path = await editor.save() { model.refreshCtxAgentConfiguration(path: path) } }
        }
        save.isEnabled = editor.canSave
        bar.append(save)
        items.append(SettingsKit.padded(ToolKit.hstack(bar, spacing: 8), vertical: SettingsKit.Metrics.rowVerticalPadding))
        return SettingsKit.card("Texo Agent", items: items,
                                footer: "Settings are stored locally and do not sync across devices. Reopen existing sessions after changing configuration.")
    }
}

@MainActor
final class CtxAgentReviewView: NSView {
    struct Value {
        let get: () -> CtxAgentReviewSettings
        let set: (CtxAgentReviewSettings) -> Void
    }
    private static var overrideOpen = false

    init(defaults: Value, supplier: Value, groups: [CtxAgentReviewModelGroup], currentProvider: String,
         currentModel: String, enabled: Bool, refresh: @escaping () -> Void) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        var parts: [NSView] = [ToolKit.label("Auto Review", size: MacType.list, weight: .semibold)]
        parts.append(CtxAgentReviewFieldsView(value: defaults, groups: groups, currentProvider: currentProvider,
                                          currentModel: currentModel, isGlobal: true, enabled: enabled, refresh: refresh))
        parts.append(ToolKit.divider())
        let current = supplier.get()
        let summary = current.modelLabel(currentProvider: currentProvider, groups: groups).map { L10n.tr("Overridden for:") + $0 }
            ?? (current.hasModelOverride ? "Incomplete: choose a review model"
                : current.hasCustomParameters ? "Follow default model · custom parameters" : "Follow Default")
        let header = StripTapView()
        let chevron = ToolKit.icon(Self.overrideOpen ? "chevron.down" : "chevron.right", size: MacIcon.small, color: NativePanePalette.text)
        let texts = ToolKit.vstack([ToolKit.label("Override for Current Provider", color: enabled ? NativePanePalette.text : NativePanePalette.mutedText),
                                    ToolKit.label(summary, size: MacType.secondary, color: NativePanePalette.mutedText)], spacing: MacSpace.x2, stretch: false)
        let headerRow = ToolKit.hstack([chevron, texts, ToolKit.spacer()], spacing: DesignTokens.Space.small)
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(headerRow)
        NSLayoutConstraint.activate([
            headerRow.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            headerRow.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            headerRow.topAnchor.constraint(equalTo: header.topAnchor),
            headerRow.bottomAnchor.constraint(equalTo: header.bottomAnchor),
        ])
        let body = CtxAgentReviewFieldsView(value: supplier, groups: groups, currentProvider: currentProvider,
                                        currentModel: currentModel, isGlobal: false, enabled: enabled, refresh: refresh)
        body.isHidden = !Self.overrideOpen
        header.onTap = { [weak body, weak chevron] in
            Self.overrideOpen.toggle()
            body?.isHidden = !Self.overrideOpen
            chevron?.image = NativePanePalette.symbol(Self.overrideOpen ? "chevron.down" : "chevron.right", size: MacIcon.small)
        }
        parts += [SettingsKit.padded(header, vertical: 4), body]
        let stack = ToolKit.vstack(parts, spacing: 12)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        if !enabled { descendants(NSControl.self).forEach { $0.isEnabled = false } }
    }
    required init?(coder: NSCoder) { fatalError() }
}

@MainActor
final class CtxAgentReviewFieldsView: NSView {
    private static var advancedOpen: [Bool: Bool] = [:]
    private static let efforts = ["default", "none", "minimal", "low", "medium", "high", "xhigh", "max"]

    init(value: CtxAgentReviewView.Value, groups: [CtxAgentReviewModelGroup], currentProvider: String,
         currentModel: String, isGlobal: Bool, enabled: Bool, refresh: @escaping () -> Void) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let settings = value.get()
        let label = settings.modelLabel(currentProvider: currentProvider, groups: groups)
            ?? (settings.hasModelOverride ? "Choose a Review Model" : isGlobal ? "Automatic (Recommended)" : "Follow Default")
        let menuButton = NativeCustomButton(frame: .zero)
        menuButton.shapeStyle = .capsule
        menuButton.borderStroke = SidebarInk.hairline
        menuButton.borderWidth = 1
        menuButton.hoverFill = NativePanePalette.surfaceHover
        menuButton.horizontalPadding = 10
        menuButton.titleFont = .systemFont(ofSize: MacType.secondary)
        menuButton.titleColor = NativePanePalette.text
        menuButton.titleText = L10n.tr(label) + " ▾"
        menuButton.lineBreakMode = .byTruncatingMiddle
        menuButton.translatesAutoresizingMaskIntoConstraints = false
        menuButton.heightAnchor.constraint(equalToConstant: 26).isActive = true
        menuButton.widthAnchor.constraint(lessThanOrEqualToConstant: 310).isActive = true
        let natural = menuButton.widthAnchor.constraint(equalToConstant: ceil(menuButton.fittingWidth()))
        natural.priority = .defaultLow
        natural.isActive = true
        menuButton.onTap = { [weak menuButton] in
            guard let menuButton else { return }
            let menu = TexoMenu.make()
            menu.addSection(L10n.tr("Review Model"))
            menu.addActionItem(title: L10n.tr(isGlobal ? "Automatic (restore default settings)" : "Follow Default (clear exception)")) {
                value.set(.init())
            }
            if !isGlobal && !currentModel.isEmpty {
                menu.addActionItem(title: L10n.tr("Current main model · ") + currentModel) {
                    var next = value.get()
                    next.provider = nil; next.baseURL = nil; next.model = currentModel
                    value.set(next)
                }
            }
            if !groups.isEmpty {
                menu.addSection(L10n.tr("Models"))
                for group in groups {
                    menu.addSubmenu(group.title) { sub in
                        for name in group.models {
                            sub.addActionItem(title: name) {
                                var next = value.get()
                                group.select(name, in: &next)
                                value.set(next)
                            }
                        }
                    }
                }
            }
            menu.addSection(L10n.tr("Advanced"))
            menu.addActionItem(title: L10n.tr("Specify…")) {
                Self.advancedOpen[isGlobal] = true
                value.set(value.get())
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: menuButton.bounds.height + 4), in: menuButton)
        }
        let top = ToolKit.hstack([ToolKit.label(isGlobal ? "Default Review Model" : "Review Model"), ToolKit.spacer(), menuButton], spacing: 12)
        let note = ToolKit.label(isGlobal
            ? (settings.hasModelOverride ? "All providers use this model by default, consuming quota from the chosen channel." : "Prefers DeepSeek V4.1 Flash on Go; follows the main model when Go is not configured.")
            : "Overrides the current provider only; choose \"Follow Default\" in the menu to clear it.", size: 12, color: NativePanePalette.mutedText, wraps: true)
        var parts: [NSView] = [top, note]
        let open = Self.advancedOpen[isGlobal] ?? false
        let disclosure = StripTapView()
        let disclosureRow = ToolKit.hstack([
            ToolKit.icon(open ? "chevron.down" : "chevron.right", size: MacIcon.small, color: NativePanePalette.text),
            ToolKit.label(settings.hasCustomParameters ? "Advanced · Customized" : "Advanced Parameters", size: MacType.secondary, color: NativePanePalette.mutedText),
            ToolKit.spacer(),
        ], spacing: DesignTokens.Space.small)
        disclosureRow.translatesAutoresizingMaskIntoConstraints = false
        disclosure.addSubview(disclosureRow)
        NSLayoutConstraint.activate([
            disclosureRow.leadingAnchor.constraint(equalTo: disclosure.leadingAnchor),
            disclosureRow.trailingAnchor.constraint(equalTo: disclosure.trailingAnchor),
            disclosureRow.topAnchor.constraint(equalTo: disclosure.topAnchor),
            disclosureRow.bottomAnchor.constraint(equalTo: disclosure.bottomAnchor),
        ])
        disclosure.onTap = {
            Self.advancedOpen[isGlobal] = !(Self.advancedOpen[isGlobal] ?? false)
            value.set(value.get())
        }
        parts.append(SettingsKit.padded(disclosure, vertical: 2))
        if open { parts.append(Self.advanced(value, groups: groups, isGlobal: isGlobal, refresh: refresh)) }
        if let message = settings.validationMessage(global: isGlobal) {
            parts.append(ToolKit.label(message, size: MacType.secondary, color: SidebarInk.stateFailed, wraps: true))
        }
        let stack = ToolKit.vstack(parts, spacing: 8)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        if !enabled { descendants(NSControl.self).forEach { $0.isEnabled = false } }
    }
    required init?(coder: NSCoder) { fatalError() }

    private static func advanced(_ value: CtxAgentReviewView.Value, groups: [CtxAgentReviewModelGroup],
                                 isGlobal: Bool, refresh: @escaping () -> Void) -> NSView {
        let settings = value.get()
        func update(_ change: (inout CtxAgentReviewSettings) -> Void) {
            var next = value.get()
            change(&next)
            value.set(next)
        }
        var parts: [NSView] = []
        if !groups.isEmpty {
            var options: [(id: String, title: String)] = [("", isGlobal ? "Choose a Provider" : "Current main task provider")]
            if let provider = settings.provider, let base = settings.baseURL,
               !groups.contains(where: { $0.provider == provider && $0.baseURL == base }) {
                options.append((provider + "\n" + base, L10n.tr("Current setting · ") + (URLComponents(string: base)?.host ?? provider)))
            }
            options += groups.map { ($0.id, $0.title) }
            let current = settings.provider.flatMap { provider in settings.baseURL.map { provider + "\n" + $0 } } ?? ""
            let picker = ToolKit.choiceMenu(options.map { ($0.title, true) }, selected: options.firstIndex { $0.id == current } ?? 0) { index in
                let id = options[index].id
                guard let group = groups.first(where: { $0.id == id }) else {
                    update { $0.provider = nil; $0.baseURL = nil; $0.model = nil }
                    return
                }
                let now = value.get()
                if now.provider != group.provider || now.baseURL != group.baseURL {
                    var next = now
                    group.select(group.preferredModel, in: &next)
                    value.set(next)
                }
            }
            parts.append(line("Review Provider", picker))
        }
        let (modelBox, modelField) = SettingsKit.field(settings.model ?? "", placeholder: "Review Model ID", width: nil, ascii: true,
                                                       id: "review.model.\(isGlobal)")
        modelField.onCommit = { text in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            update { $0.model = trimmed.isEmpty ? nil : trimmed }
        }
        parts.append(modelBox)
        let reset = ToolKit.button("Restore Defaults") { update { $0.resetParameters() } }
        reset.isEnabled = settings.hasCustomParameters
        parts.append(ToolKit.hstack([ToolKit.button("Refresh Main Model List", action: refresh), ToolKit.spacer(), reset], spacing: 8))
        parts.append(line("Filter Output Limit", number(settings.filterTokens, id: "review.filter.\(isGlobal)") { value in update { $0.filterTokens = value } }))
        parts.append(line("Review Output Limit", number(settings.reviewTokens, id: "review.review.\(isGlobal)") { value in update { $0.reviewTokens = value } }))
        let filterOptions = ["auto"] + efforts
        parts.append(line("Filter Thinking", ToolKit.choiceMenu(filterOptions.map { ($0 == "auto" ? "Automatic Minimum Level" : $0, true) },
                                                       selected: filterOptions.firstIndex(of: settings.filterEffort ?? "auto") ?? 0) { index in
            update { $0.filterEffort = filterOptions[index] == "auto" ? nil : filterOptions[index] }
        }))
        parts.append(line("Review Thinking", ToolKit.choiceMenu(efforts.map { ($0, true) },
                                                       selected: efforts.firstIndex(of: settings.reviewEffort ?? "default") ?? 0) { index in
            update { $0.reviewEffort = efforts[index] == "default" ? nil : efforts[index] }
        }))
        parts.append(line("Per-Stage Timeout (s)", number(settings.timeoutSeconds, id: "review.timeout.\(isGlobal)") { value in update { $0.timeoutSeconds = value } }))
        var temperature: [NSView] = [SettingsKit.checkbox("Fixed Temperature", on: settings.temperature != nil) { on in
            update { $0.temperature = on ? 0 : nil }
        }]
        if let value = settings.temperature {
            let (box, field) = SettingsKit.field(String(value), placeholder: "0–1", width: 90, ascii: true, id: "review.temp.\(isGlobal)")
            field.onCommit = { text in if let parsed = Double(text) { update { $0.temperature = parsed } } }
            temperature.append(box)
        }
        parts.append(ToolKit.hstack(temperature + [ToolKit.spacer()], spacing: 8))
        parts.append(ToolKit.label("Falls back to manual approval when parameters are unsupported, time out, or cannot be determined.", size: MacType.secondary, color: NativePanePalette.mutedText, wraps: true))
        return ToolKit.vstack(parts, spacing: DesignTokens.Space.small)
    }

    private static func line(_ title: String, _ control: NSView) -> NSView {
        ToolKit.hstack([ToolKit.label(title), ToolKit.spacer(), control], spacing: 12)
    }

    private static func number(_ value: Int, id: String, commit: @escaping (Int) -> Void) -> NSView {
        let (box, field) = SettingsKit.field(String(value), placeholder: "", width: 90, ascii: true, id: id)
        field.onCommit = { text in if let parsed = Int(text.trimmingCharacters(in: .whitespaces)) { commit(parsed) } }
        return box
    }
}

@MainActor
final class CtxAgentRemoteSettingsPart: SettingsPart {
    private let model: WorkspaceModel
    private let part: SettingsRebuildingPart
    private var streams: [AnyCancellable] = []
    var view: NSView { part.view }

    init(model: WorkspaceModel) {
        self.model = model
        part = SettingsRebuildingPart(signature: { [model] in
            model.ctxAgentRemoteConfigurationTargets.map { "\($0.sessionID)|\($0.agentRemote ?? "")|\($0.cwd ?? "")|\($0.canConfigureCtxAgent)" }
        }) { NSView() }
        part.rebuild = { [weak self] in self?.build() ?? NSView() }
        part.refresh(force: true)
    }

    func refresh() { part.refresh() }

    private func build() -> NSView {
        let targets = model.ctxAgentRemoteConfigurationTargets
        streams = targets.map { stream in
            stream.objectWillChange.sink { [weak self] _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.part.refresh() } }
            }
        }
        var rows: [NSView] = []
        if targets.isEmpty {
            rows.append(SettingsKit.caption("No connected remote sessions", vertical: 12))
        }
        for stream in targets {
            let configure = ToolKit.button("Configure…") { [weak self] in self?.present(stream) }
            configure.isEnabled = stream.canConfigureCtxAgent
            rows.append(ToolKit.row(stream.agentRemote ?? "Remote", detail: L10n.tr("Session %@ · %@", stream.sessionID, stream.cwd ?? ""), control: configure))
        }
        return SettingsKit.group("Remote Texo Agent", rows: rows, footer: "Open a remote Texo Agent session first, then configure it here. Credentials are saved only on the executing machine.")
    }

    private func present(_ stream: AgentStreamModel) {
        guard let host = view.window?.contentViewController else { return }
        host.presentAsSheet(NSHostingController(rootView: CtxAgentConfigurationView(model: stream)))
    }
}

@MainActor
final class AgentToolsSettingsPart: SettingsPart {
    private let tools: AgentTools
    private let part: SettingsRebuildingPart
    var view: NSView { part.view }

    init(tools: AgentTools = .shared) {
        self.tools = tools
        part = SettingsRebuildingPart(signature: { [tools] in
            [String(describing: AgentToolStatus.order.map { tools.statuses[$0] }),
             String(describing: AgentToolStatus.order.map { tools.jobs[$0] }),
             "\(tools.checking)", "\(tools.checkedAt?.timeIntervalSince1970 ?? 0)", tools.checkFailure ?? ""] as [String]
        }) { NSView() }
        part.rebuild = { [weak self] in self?.build() ?? NSView() }
        part.refresh(force: true)
        tools.start()
    }

    func refresh() { part.refresh() }

    private func build() -> NSView {
        var items: [NSView] = []
        for (index, id) in AgentToolStatus.order.enumerated() {
            if index > 0 { items.append(ToolKit.divider()) }
            items.append(SettingsKit.padded(AgentToolRowView(id: id, tools: tools), vertical: SettingsKit.Metrics.rowVerticalPadding))
        }
        items.append(ToolKit.divider())
        let checked: String
        if let failure = tools.checkFailure { checked = L10n.tr("Check failed: %@", failure) }
        else if tools.checking, tools.checkedAt == nil { checked = "Checking…" }
        else if let at = tools.checkedAt { checked = L10n.tr("Last checked %@", at.formatted(date: .omitted, time: .shortened)) }
        else { checked = "Not checked yet" }
        let line = ToolKit.label(checked, size: MacType.secondary, color: tools.checkFailure == nil ? NativePanePalette.mutedText : SidebarInk.stateFailed,
                                 wraps: true)
        line.isSelectable = true
        let tools = tools
        let trailing: NSView = tools.checking ? SettingsSections.spinner() : ToolKit.button("Check for Updates") { tools.refresh(offline: false) }
        items.append(SettingsKit.padded(ToolKit.hstack([line, ToolKit.spacer(), trailing], spacing: 8), vertical: SettingsKit.Metrics.rowVerticalPadding))
        return SettingsKit.card("Agent CLIs", items: items, footer: [
            "These CLIs power panels and TUI sessions. Texo scans locally installed CLIs offline at launch and every 6 hours. Click Check for Updates to check online for newer versions.",
            "Upgrades follow the original install method (such as brew upgrade). Reopen active sessions to use the new version.",
        ].joined(separator: "\n"))
    }
}

@MainActor
final class AgentToolRowView: NSView {
    init(id: String, tools: AgentTools) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let status = tools.statuses[id]
        let job = tools.jobs[id]

        let color: NSColor
        if status == nil { color = NativePanePalette.mutedText }
        else if job?.phase == .failed || status?.installed == false { color = SidebarInk.stateFailed }
        else { color = status?.updateAvailable == true ? SidebarInk.stateWaiting : SidebarInk.statePassed }
        let dot = ToolKit.Dot(color)

        var lines: [NSView] = [ToolKit.label(status?.name ?? AgentToolRow.fallbackName(id))]
        var details = Self.details(status, checking: tools.checking)
        if id == "claude" {
            let mode = ClaudeAuthMode.resolved(reported: status?.authMode)
            details.append(L10n.tr("Local Authentication: %@", mode.displayLabel))
        }
        for text in details {
            let line = ToolKit.label(text, size: MacType.secondary, color: NativePanePalette.mutedText, wraps: true)
            line.isSelectable = true
            lines.append(line)
        }
        if let job { lines.append(Self.jobLines(job)) }
        let texts = ToolKit.vstack(lines, spacing: 4)
        texts.setContentHuggingPriority(.defaultLow, for: .horizontal)

        var trailing: NSView?
        if job?.phase == .running {
            trailing = SettingsSections.spinner()
        } else if let status, let action = Self.action(status, job: job) {
            let button = ToolKit.button(action.title) { tools.run(action.kind, id) }
            button.toolTip = L10n.tr("Runs: %@", action.command)
            trailing = button
        }
        for view in [dot, texts] as [NSView] { addSubview(view) }
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: leadingAnchor),
            dot.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            texts.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 12),
            texts.topAnchor.constraint(equalTo: topAnchor),
            texts.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        if let trailing {
            trailing.translatesAutoresizingMaskIntoConstraints = false
            addSubview(trailing)
            NSLayoutConstraint.activate([
                trailing.leadingAnchor.constraint(equalTo: texts.trailingAnchor, constant: 12),
                trailing.trailingAnchor.constraint(equalTo: trailingAnchor),
                trailing.topAnchor.constraint(equalTo: topAnchor, constant: trailing is NSProgressIndicator ? 0 : -6),
            ])
            trailing.setContentHuggingPriority(.required, for: .horizontal)
            trailing.setContentCompressionResistancePriority(.required, for: .horizontal)
        } else {
            texts.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    static func details(_ status: AgentToolStatus?, checking: Bool) -> [String] {
        guard let status else { return [checking ? "Checking…" : L10n.tr("Unknown")] }
        guard status.installed else { return ["Not installed. Panel and TUI sessions are unavailable."] }
        var lines = [[status.version ?? "Version unavailable", status.methodLabel].compactMap { $0 }.joined(separator: " · ")]
        if let path = status.path, !status.onPath {
            lines.append(L10n.tr("Installed at %@, outside the login shell’s PATH. Available in the panel only.", path))
        }
        if status.updateAvailable, let latest = status.latest { lines.append(L10n.tr("Version %@ available", latest)) }
        else if let error = status.latestError { lines.append(L10n.tr("Could not check the latest version: %@", error)) }
        else if status.latest != nil { lines.append("Up to date") }
        return lines
    }

    static func action(_ status: AgentToolStatus, job: AgentTools.Job?) -> (title: String, kind: AgentTools.Job.Kind, command: String)? {
        if job?.phase == .failed, let job {
            return ("Retry", job.kind, job.kind == .install ? status.installCommand : status.upgradeCommand ?? "")
        }
        if !status.installed { return ("Install", .install, status.installCommand) }
        if status.updateAvailable, let command = status.upgradeCommand {
            return (L10n.tr("Upgrade to %@", status.latest ?? L10n.tr("Latest version")), .upgrade, command)
        }
        return nil
    }

    static func jobLines(_ job: AgentTools.Job) -> NSView {
        switch job.phase {
        case .running:
            let line = ToolKit.label(job.latest, size: MacType.secondary, color: NativePanePalette.mutedText)
            line.lineBreakMode = .byTruncatingMiddle
            return line
        case .succeeded:
            let line = ToolKit.label(job.latest, size: MacType.secondary, color: SidebarInk.statePassed, wraps: true)
            line.isSelectable = true
            return line
        case .failed:
            let line = ToolKit.label(job.tail.joined(separator: "\n"), color: SidebarInk.stateFailed, wraps: true,
                                     font: .monospacedSystemFont(ofSize: MacType.secondary, weight: .regular))
            line.isSelectable = true
            return line
        }
    }
}

///
@MainActor
final class AgentOrderSettingsPart: SettingsPart {
    private let model: WorkspaceModel
    private let part: SettingsRebuildingPart
    var view: NSView { part.view }

    init(model: WorkspaceModel) {
        self.model = model
        part = SettingsRebuildingPart(signature: { [model] in AnyHashable(model.settings.agentOrder) }) { NSView() }
        part.rebuild = { [weak self] in self?.build() ?? NSView() }
        part.refresh(force: true)
    }

    func refresh() { part.refresh() }

    private var order: [WorkspaceModel.NewSessionProgram] {
        WorkspaceModel.NewSessionProgram.agentOrder(model.settings.agentOrder)
    }

    private func move(_ index: Int, by delta: Int) {
        var next = order
        let target = index + delta
        guard next.indices.contains(index), next.indices.contains(target) else { return }
        next.swapAt(index, target)
        let saved = next == WorkspaceModel.NewSessionProgram.defaultAgentOrder ? [] : next.map(\.rawValue)
        model.settings.agentOrder = saved
        part.refresh()
    }

    private func arrow(_ symbol: String, label: String, enabled: Bool, action: @escaping () -> Void) -> NativeCustomButton {
        let button = ToolKit.button("", .text, action: action)
        button.iconImage = NativePanePalette.symbol(symbol, size: MacType.secondary)
        button.horizontalPadding = MacSpace.x6
        button.accessibilityCustomLabel = L10n.tr(label)
        button.toolTip = L10n.tr(label)
        button.isEnabled = enabled
        return button
    }

    private func build() -> NSView {
        let programs = order
        var items: [NSView] = []
        for (index, program) in programs.enumerated() {
            if index > 0 { items.append(ToolKit.divider()) }
            var leading: [NSView] = []
            if let image = program.icon.image {
                let icon = NSImageView(image: image)
                icon.translatesAutoresizingMaskIntoConstraints = false
                icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
                icon.heightAnchor.constraint(equalToConstant: 16).isActive = true
                leading.append(icon)
            }
            leading.append(ToolKit.label(L10n.tr(program.creationLabel)))
            let row = ToolKit.hstack(leading + [
                ToolKit.spacer(),
                arrow("chevron.up", label: "Move Up", enabled: index > 0) { [weak self] in self?.move(index, by: -1) },
                arrow("chevron.down", label: "Move Down", enabled: index < programs.count - 1) { [weak self] in self?.move(index, by: 1) },
            ], spacing: 8)
            items.append(SettingsKit.padded(row, vertical: SettingsKit.Metrics.rowVerticalPadding))
        }
        if !model.settings.agentOrder.isEmpty {
            items.append(ToolKit.divider())
            let reset = ToolKit.button("Restore Default Order") { [weak self] in
                self?.model.settings.agentOrder = []
                self?.part.refresh()
            }
            items.append(SettingsKit.padded(ToolKit.hstack([ToolKit.spacer(), reset], spacing: 8),
                                            vertical: SettingsKit.Metrics.rowVerticalPadding))
        }
        return SettingsKit.card("New Session Order", items: items, footer: [
            "Order of Agents in the New panel (⌘K or +). The default follows market share.",
            "Agents not installed on the selected machine move to the end of the list there.",
        ].joined(separator: "\n"))
    }
}
