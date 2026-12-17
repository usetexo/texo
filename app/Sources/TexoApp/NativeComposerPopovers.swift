import AppKit
import TexoCore

// MARK: - 1. Pure AppKit Menus (Zero NSHostingMenu)

@MainActor
enum AgentNativeMenus {
    private struct Section {
        let title: String
        let menu: NativeActionHoldingMenu
    }

    ///
    ///
    private static func build(_ title: String, _ sections: [Section], leading: [NSMenuItem] = []) -> NSMenu {
        let menus: [NSMenu] = sections.map(\.menu)
        let combined = RetainingMenu(title: title, retaining: menus)
        combined.autoenablesItems = false
        for item in leading { combined.addItem(item) }
        let showsHeaders = sections.count > 1
        for section in sections {
            if showsHeaders { combined.addItem(.sectionHeader(title: section.title)) }
            for item in section.menu.items {
                section.menu.removeItem(item)
                combined.addItem(item)
            }
        }
        return combined
    }

    private static func pendingSection(for model: AgentStreamModel, anyOf controls: [AgentComposerControl]) -> Section? {
        guard controls.contains(where: { model.isSelectionPending($0) }),
              let summary = model.pendingSelectionsSummary else { return nil }
        let menu = TexoMenu.make("Pending")
        menu.addDisabledLabel(summary)
        if model.canApplyPendingSelectionsNow {
            menu.addActionItem(
                title: model.applyingPendingSelections ? L10n.tr("Stopping this turn…") : L10n.tr("Stop This Turn and Apply Settings"),
                enabled: !model.applyingPendingSelections,
                identifier: "agent-apply-pending-selections"
            ) { [weak model] in
                model?.applyPendingSelectionsNow()
            }
        }
        return Section(title: "Pending", menu: menu)
    }

    private static func providerSection(for model: AgentStreamModel) -> Section? {
        guard let configuration = model.ctxAgentConfiguration,
              let providers = configuration.providers, !providers.isEmpty else { return nil }
        let canConfigure = model.canConfigureCtxAgent
        let menu = TexoMenu.make("Provider")
        menu.addSubmenu(L10n.tr("Provider · ") + CtxAgentProviderSettings.name(configuration.provider)) { sub in
            for saved in providers {
                let isCurrent = saved.provider == configuration.provider && saved.baseURL == configuration.baseURL
                let enabled = (saved.hasKey || saved.provider == "opencode-zen") && canConfigure
                sub.addActionItem(
                    title: saved.name,
                    subtitle: saved.baseURL,
                    checked: isCurrent,
                    enabled: enabled,
                    toolTip: "Switches when idle and becomes the default provider for new sessions."
                ) { [weak model] in
                    model?.configureCtxAgent(provider: saved.provider, baseURL: saved.baseURL, model: saved.model, apiKey: "")
                }
            }
        }
        return Section(title: "Provider", menu: menu)
    }

    private static func refreshSection(for model: AgentStreamModel, scopeHint: Bool) -> Section? {
        guard model.supportsModelRefresh else { return nil }
        let menu = TexoMenu.make("Refresh")
        if scopeHint { menu.addDisabledLabel(L10n.tr("This session only · takes effect next turn")) }
        menu.addActionItem(
            title: model.modelCatalogLoading ? L10n.tr("Fetching models…") : L10n.tr("Refresh Available Models"),
            enabled: model.canRefreshModels
        ) { [weak model] in
            model?.refreshModels()
        }
        if !model.modelCatalogMessage.isEmpty {
            let summary = model.modelCatalogMessage.split(separator: "；", maxSplits: 1).first.map(String.init)
                ?? model.modelCatalogMessage
            let short = summary.count > 24 ? String(summary.prefix(24)) + "…" : summary
            menu.addDisabledLabel(short, toolTip: model.modelCatalogMessage)
        }
        return Section(title: "Refresh", menu: menu)
    }

    static func modelMenu(for model: AgentStreamModel) -> SnapshotMenu {
        var sections: [Section] = []
        if let section = pendingSection(for: model, anyOf: [.model]) { sections.append(section) }
        if let section = providerSection(for: model) { sections.append(section) }
        let hasModels = !model.models.isEmpty
        if hasModels {
            sections.append(modelRowsSection(for: model, scopeHint: model.supportsModelRefresh))
        }
        if let section = refreshSection(for: model, scopeHint: !hasModels) { sections.append(section) }
        return SnapshotMenu(of: build("Model", sections))
    }

    private static func modelRowsSection(for model: AgentStreamModel, scopeHint: Bool) -> Section {
        let menu = TexoMenu.make("Model")
        if scopeHint { menu.addDisabledLabel(L10n.tr("This session only · takes effect next turn")) }
        let selectedModel = model.selectedModel
        if let groups = PanelModelGroup.groups(model.models) {
            for group in groups {
                let item = menu.addSubmenu(group.name) { sub in
                    for option in group.models {
                        let optionID = option.id
                        sub.addActionItem(
                            title: group.shortName(of: option),
                            subtitle: option.description.isEmpty ? nil : option.description,
                            checked: option.id == selectedModel
                        ) { [weak model] in
                            model?.select(model: optionID)
                        }
                    }
                }
                item.state = group.models.contains(where: { $0.id == selectedModel }) ? .on : .off
            }
        } else {
            for option in model.models {
                let optionID = option.id
                menu.addActionItem(
                    title: option.name,
                    subtitle: option.description.isEmpty ? nil : option.description,
                    checked: option.id == selectedModel
                ) { [weak model] in
                    model?.select(model: optionID)
                }
            }
        }
        return Section(title: "Model", menu: menu)
    }

    ///
    static func modelAndEffortMenu(for model: AgentStreamModel) -> NSMenu {
        let canModel = model.canSelect(.model)
        let canEffort = model.canSelect(.effort)
        guard !model.models.isEmpty, PanelModelGroup.groups(model.models) == nil,
              !model.models.contains(where: { $0.thinkingOptions != nil }),
              let current = currentModelOption(in: model) else {
            return sectionedModelAndEffortMenu(for: model)
        }
        var sections: [Section] = []
        if let section = pendingSection(for: model, anyOf: [model.isSelectionPending(.effort) ? .effort : .model]) {
            sections.append(section)
        }
        if let section = providerSection(for: model) { sections.append(section) }
        sections.append(modelRowsWithEffortSection(
            for: model, current: current, canModel: canModel, canEffort: canEffort,
            scopeHint: model.supportsModelRefresh || model.panelCapabilities.timing(for: .effort) == .nextTurn))
        if let section = refreshSection(for: model, scopeHint: false) { sections.append(section) }
        return SnapshotMenu(of: build("Model and Thinking", sections))
    }

    private static func modelRowsWithEffortSection(for model: AgentStreamModel, current: PanelModelOption,
                                                    canModel: Bool, canEffort: Bool, scopeHint: Bool) -> Section {
        let menu = TexoMenu.make("Model")
        if scopeHint { menu.addDisabledLabel(L10n.tr("This session only · takes effect next turn")) }
        for option in model.models {
            let isCurrent = option.id == current.id
            let levels = effortLevels(of: option, in: model)
            let shown = shownEffort(of: option, isCurrent: isCurrent, levels: levels, in: model)
            let optionID = option.id
            let item: NSMenuItem
            if canEffort, !levels.isEmpty {
                let sub = TexoMenu.make(option.name)
                for effort in levels {
                    let title = AgentPresentation.effortMenuTitle(
                        effort, agent: model.agentName, costs: isCurrent ? model.effortCosts : [:], notes: model.effortNotes)
                    let choice = sub.addActionItem(title: title, checked: effort == shown,
                                                   enabled: isCurrent || canModel) { [weak model] in
                        model?.select(model: isCurrent ? nil : optionID, effort: effort)
                    }
                    choice.identifier = NSUserInterfaceItemIdentifier("agent-effort-\(optionID)-\(effort)")
                }
                menu.targets.append(contentsOf: sub.targets)
                item = NSMenuItem(title: option.name, action: nil, keyEquivalent: "")
                item.submenu = sub
                item.isEnabled = isCurrent || canModel
                menu.addItem(item)
            } else {
                item = menu.addActionItem(title: option.name, enabled: canModel && !isCurrent) { [weak model] in
                    model?.select(model: optionID)
                }
                if isCurrent { item.isEnabled = true; item.action = nil }
            }
            item.identifier = NSUserInterfaceItemIdentifier("agent-model-\(optionID)")
            item.attributedTitle = modelRowTitle(option.name, effort: shown.map(AgentPresentation.effortLabel))
            item.state = isCurrent ? .on : .off
            if !option.description.isEmpty { item.toolTip = option.description }
        }
        return Section(title: "Model", menu: menu)
    }

    static func currentModelOption(in model: AgentStreamModel) -> PanelModelOption? {
        if let selected = model.selectedModel {
            return model.models.first { $0.id == selected }
                ?? model.models.first { $0.id == AgentStreamModel.baseModel(selected) }
        }
        return model.models.first { $0.isDefault }
    }

    static func effortLevels(of option: PanelModelOption, in model: AgentStreamModel) -> [String] {
        model.agentName == "texo-agent" ? option.efforts.filter { $0 != "default" } : option.efforts
    }

    static func shownEffort(of option: PanelModelOption, isCurrent: Bool, levels: [String],
                            in model: AgentStreamModel) -> String? {
        let now = model.displayedEffort
        if isCurrent { return now }
        if let now, levels.contains(now) { return now }
        if let fallback = option.defaultEffort, levels.contains(fallback) { return fallback }
        return nil
    }

    static func modelRowTitle(_ name: String, effort: String?) -> NSAttributedString {
        let font = NSFont.menuFont(ofSize: 0)
        let title = NSMutableAttributedString(string: name, attributes: [.font: font])
        if let effort, !effort.isEmpty {
            title.append(NSAttributedString(string: "  " + effort,
                                            attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        }
        return title
    }

    static func sectionedModelAndEffortMenu(for model: AgentStreamModel) -> NSMenu {
        var sections: [Section] = []
        if let section = pendingSection(for: model, anyOf: [.model, .effort]) { sections.append(section) }
        if let section = providerSection(for: model) { sections.append(section) }
        let hasModels = !model.models.isEmpty
        if hasModels {
            sections.append(modelRowsSection(for: model, scopeHint: model.supportsModelRefresh))
        }
        let toggle = model.selectedThinkingOptions
        let control: AgentComposerControl = toggle == nil ? .effort : .model
        if toggle != nil || !model.effortMenuLevels.isEmpty {
            sections.append(effortRowsSection(
                for: model, scopeHint: model.panelCapabilities.timing(for: control) == .nextTurn))
        }
        if let section = refreshSection(for: model, scopeHint: !hasModels) { sections.append(section) }
        return build("Model and Thinking", sections)
    }

    static func effortMenu(for model: AgentStreamModel) -> SnapshotMenu {
        let toggle = model.selectedThinkingOptions
        let control: AgentComposerControl = toggle == nil ? .effort : .model
        var sections: [Section] = []
        if let section = pendingSection(for: model, anyOf: [control]) { sections.append(section) }
        sections.append(effortRowsSection(
            for: model, scopeHint: model.panelCapabilities.timing(for: control) == .nextTurn))
        return SnapshotMenu(of: build(toggle == nil ? "Reasoning Effort" : "Thinking", sections))
    }

    private static func effortRowsSection(for model: AgentStreamModel, scopeHint: Bool) -> Section {
        let toggle = model.selectedThinkingOptions
        let title = toggle == nil ? "Reasoning Effort" : "Thinking"
        let menu = TexoMenu.make(title)
        if scopeHint { menu.addDisabledLabel(L10n.tr("This session only · takes effect next turn")) }
        let selectedModel = model.selectedModel
        let canSelectModel = model.canSelect(.model)
        if let toggle {
            for (name, id) in [(L10n.tr("On"), toggle.on), (L10n.tr("Off"), toggle.off)] {
                menu.addActionItem(title: name, checked: selectedModel == id, enabled: canSelectModel) { [weak model] in
                    model?.select(model: id)
                }
            }
        }
        let levels = model.effortMenuLevels
        let displayed = model.displayedEffort
        let costs = model.effortCosts
        let notes = model.effortNotes
        let agentName = model.agentName
        for effort in levels {
            let title = AgentPresentation.effortMenuTitle(effort, agent: agentName, costs: costs, notes: notes)
            menu.addActionItem(title: title, checked: effort == displayed) { [weak model] in
                model?.select(effort: effort)
            }
        }
        return Section(title: title, menu: menu)
    }

    static func permissionMenu(for model: AgentStreamModel) -> NSMenu {
        var sections: [Section] = []
        if let section = pendingSection(for: model, anyOf: [.permission]) { sections.append(section) }
        sections.append(permissionRowsSection(
            for: model, scopeHint: model.panelCapabilities.timing(for: .permission) == .nextTurn))
        // Pull-down item 0 placeholder
        let placeholder = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        return build("Permissions", sections, leading: [placeholder])
    }

    private static func permissionRowsSection(for model: AgentStreamModel, scopeHint: Bool) -> Section {
        let menu = TexoMenu.make("Permissions")
        if scopeHint { menu.addDisabledLabel(L10n.tr("This session only · takes effect next turn")) }
        let selected = model.selectedPermissionMode
        for mode in model.permissionModes {
            let modeID = mode.id
            let display = model.displayMode(mode)
            menu.addActionItem(
                title: display.name,
                subtitle: display.description.isEmpty ? nil : display.description,
                checked: mode.id == selected
            ) { [weak model] in
                model?.select(permissionMode: modeID)
            }
        }
        return Section(title: "Permissions", menu: menu)
    }
}

// MARK: - 2. NativeUsagePopoverController

@MainActor
final class NativeUsagePopoverController: NSViewController {
    weak var card: AnchoredCard?
    private weak var streamModel: AgentStreamModel?
    private let style: AgentPaneStyle
    private var timer: Timer?

    init(model: AgentStreamModel, style: AgentPaneStyle) {
        self.streamModel = model
        self.style = style
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = AnchoredCard.Root(frame: .zero)
        rebuild()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if let streamModel, Self.shouldRefresh(streamModel.usage, now: Date()) { streamModel.refreshUsage() }
        rebuild()
        streamModel?.paneGate.observeDirectly(self) { [weak self] in
            self?.rebuild()
        }
        timer?.invalidate()
        let scheduled = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.view.window != nil else {
                    self?.timer?.invalidate()
                    self?.timer = nil
                    return
                }
                self.rebuild()
            }
        }
        RunLoop.main.add(scheduled, forMode: .common)
        timer = scheduled
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        timer?.invalidate()
        timer = nil
        streamModel?.paneGate.removeDirectObserver(self)
    }

    static func planName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "max": "Max"
        case "pro": "Pro"
        case "plus": "Plus"
        case "team": "Team"
        case "enterprise": "Enterprise"
        case "free": "Free"
        default: raw
        }
    }

    static func resetLabel(_ date: Date?, now: Date) -> String {
        guard let date else { return "Reset time unknown" }
        if date <= now { return "Reset; refresh pending" }
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.locale = L10n.locale
        formatter.setLocalizedDateFormatFromTemplate("jm")
        let time = formatter.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return L10n.tr("Resets today at %@", time) }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) {
            return L10n.tr("Resets tomorrow at %@", time)
        }
        formatter.setLocalizedDateFormatFromTemplate(date.timeIntervalSince(now) < 6 * 86400 ? "EEEjm" : "MMMdjm")
        return L10n.tr("Resets %@", formatter.string(from: date))
    }

    static func tokens(_ value: Double) -> String {
        func short(_ x: Double) -> String {
            if x >= 100 { return String(Int(x.rounded())) }
            let tenth = (x * 10).rounded() / 10
            return tenth == tenth.rounded() ? String(Int(tenth)) : String(format: "%.1f", tenth)
        }
        if value >= 1_000_000 { return short(value / 1_000_000) + "M" }
        if value >= 1000 { return short(value / 1000) + "k" }
        return String(Int(value))
    }

    static func barColor(_ fraction: Double) -> NSColor {
        fraction >= 0.95 ? NSColor(AppTheme.stateFailed) : fraction >= 0.8 ? NSColor(AppTheme.stateWaiting) : NSColor(AppTheme.accent)
    }

    static func ring(fraction: Double?) -> NSImage {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            let lineWidth: CGFloat = 2.25
            let circle = rect.insetBy(dx: 1 + lineWidth / 2, dy: 1 + lineWidth / 2)
            let track = NSBezierPath(ovalIn: circle)
            track.lineWidth = lineWidth
            NativePanePalette.mutedText.withAlphaComponent(0.35).setStroke()
            track.stroke()
            if let fraction, fraction > 0 {
                let arc = NSBezierPath()
                let center = NSPoint(x: circle.midX, y: circle.midY)
                arc.appendArc(withCenter: center, radius: circle.width / 2, startAngle: 90,
                              endAngle: 90 - 360 * CGFloat(min(1, fraction)), clockwise: true)
                arc.lineWidth = lineWidth
                arc.lineCapStyle = .round
                barColor(fraction).setStroke()
                arc.stroke()
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    static func openFleetQuota() {
        func find(_ menu: NSMenu?) -> NSMenuItem? {
            for item in menu?.items ?? [] {
                if item.title == L10n.tr("Machines and Quotas") { return item }
                if let hit = find(item.submenu) { return hit }
            }
            return nil
        }
        guard let item = find(NSApp.mainMenu), let menu = item.menu else { return }
        menu.performActionForItem(at: menu.index(of: item))
    }

    static func shouldRefresh(_ usage: AgentUsage, now: Date) -> Bool {
        guard usage.supported == true, usage.loading != true else { return false }
        guard let checked = usage.checkedAt else { return true }
        return now.timeIntervalSince(checked) > 30
    }

    func rebuild() {
        guard let streamModel, let root = view as? AnchoredCard.Root else { return }
        let content = Self.makeContent(
            usage: streamModel.usage, style: style, now: Date(),
            onOpenAll: { [weak self] in
                self?.card?.close()
                Self.openFleetQuota()
            })
        root.setContent(content)
        let size = content.frame.size
        root.frame.size = size
        if preferredContentSize != size { preferredContentSize = size }
        card?.resize(to: size)
    }

    ///
    ///
    static func makeContent(usage: AgentUsage, style: AgentPaneStyle, now: Date,
                            onOpenAll: @escaping () -> Void) -> NSView {
        let palette = NativePanePalette.resolve(style)
        let pad: CGFloat = 16
        let font = style.typeface.nsFont(size: 13)
        let digits = NSFont.monospacedDigitSystemFont(ofSize: MacType.list, weight: .regular)
        let small = style.typeface.nsFont(size: 12)
        func measure(_ text: String, font: NSFont) -> CGFloat {
            let field = NativeLabel.make(font: font, color: palette.foreground, lines: 1)
            field.stringValue = text
            return ceil(field.sizeThatFits(NSSize(width: 480, height: 18)).width)
        }
        let maxRowInnerW: CGFloat = usage.windows.reduce(0) { best, window in
            let rowW = measure(window.localizedLabel, font: font) + 10
                + measure(resetLabel(window.resetsAt, now: now), font: font) + 8
                + measure(window.percent, font: digits)
            return max(best, rowW)
        }
        let width: CGFloat = min(400, max(340, maxRowInnerW + pad * 2))
        let innerW = width - pad * 2
        let bg = FlippedStackContainer(frame: .zero)
        var y: CGFloat = 15

        let all = NativeCustomButton(frame: .zero)
        all.titleText = L10n.tr("View All")
        all.titleFont = font
        all.titleColor = palette.foreground
        all.trailingIconImage = NativePanePalette.symbol("arrow.right", size: MacType.caption, weight: .regular)
        all.spacing = 4
        all.horizontalPadding = 6
        all.shapeStyle = .rounded(MacRadius.medium)
        all.hoverFill = palette.hover
        all.toolTip = "Open Machines and Quotas: quotas for all machines and accounts"
        all.setAccessibilityIdentifier("usage-open-all")
        all.onTap = onOpenAll
        let allWidth = all.fittingWidth()
        all.frame = NSRect(x: width - pad + 6 - allWidth, y: y - 3, width: allWidth, height: 24)
        bg.addSubview(all)
        let title = NativeLabel.make(font: font, color: palette.muted, lines: 1, breakMode: .byTruncatingTail)
        title.stringValue = L10n.tr("Usage Limits") + (usage.plan.map { " · \(planName($0))" } ?? "")
        title.frame = NSRect(x: pad, y: y, width: max(0, all.frame.minX - 8 - pad), height: 18)
        bg.addSubview(title)
        y += 18 + 14

        func row(_ label: String, detail: String?, value: String?, fraction: Double, tint: NSColor) {
            var right = width - pad
            if let value {
                let v = NativeLabel.make(font: digits, color: palette.muted, lines: 1)
                v.stringValue = value
                v.alignment = .right
                let vw = ceil(v.sizeThatFits(NSSize(width: 80, height: 18)).width)
                v.frame = NSRect(x: right - vw, y: y, width: vw, height: 18)
                bg.addSubview(v)
                right = v.frame.minX - 8
            }
            let name = NativeLabel.make(font: font, color: palette.foreground, lines: 1, breakMode: .byTruncatingTail)
            name.stringValue = label
            let nameNatural = ceil(name.sizeThatFits(NSSize(width: innerW, height: 18)).width)
            if let detail {
                let d = NativeLabel.make(font: font, color: palette.muted, lines: 1, breakMode: .byTruncatingHead)
                d.stringValue = detail
                d.alignment = .right
                let dw = min(ceil(d.sizeThatFits(NSSize(width: innerW, height: 18)).width), max(0, right - pad - min(nameNatural, 96) - 10))
                d.frame = NSRect(x: right - dw, y: y, width: dw, height: 18)
                bg.addSubview(d)
                right = d.frame.minX - 10
            }
            name.frame = NSRect(x: pad, y: y, width: max(0, min(nameNatural, right - pad)), height: 18)
            bg.addSubview(name)
            y += 18 + 5
            let barHeight: CGFloat = 4
            let track = NativeSurfaceView(frame: NSRect(x: pad, y: y, width: innerW, height: barHeight))
            track.cornerRadius = barHeight / 2
            track.fillColor = palette.foreground.withAlphaComponent(0.13)
            let fill = max(0, min(innerW, innerW * CGFloat(fraction)))
            if fill > 0 {
                let bar = NativeSurfaceView(frame: NSRect(x: 0, y: 0, width: max(4, fill), height: barHeight))
                bar.cornerRadius = barHeight / 2
                bar.fillColor = tint
                track.addSubview(bar)
            }
            bg.addSubview(track)
            y += barHeight
        }

        if usage.windows.isEmpty {
            let empty = NativeLabel.make(font: font, color: palette.muted, lines: 0, breakMode: .byWordWrapping)
            empty.stringValue = usage.supported == false ? "This service provides no usage limits."
                : usage.loading == true ? "Checking usage limits…" : "No usage limits received yet."
            let height = ceil(empty.sizeThatFits(NSSize(width: innerW, height: 80)).height)
            empty.frame = NSRect(x: pad, y: y, width: innerW, height: height)
            bg.addSubview(empty)
            y += height
        } else {
            for (index, window) in usage.windows.enumerated() {
                if index > 0 { y += 13 }
                row(window.localizedLabel, detail: resetLabel(window.resetsAt, now: now), value: window.percent,
                    fraction: window.fraction, tint: barColor(window.fraction))
            }
        }

        if let message = usage.message, !message.isEmpty {
            y += 12
            let note = NativeLabel.make(font: small, color: NSColor(AppTheme.stateWaiting), lines: 0, breakMode: .byWordWrapping)
            note.stringValue = message
            let height = ceil(note.sizeThatFits(NSSize(width: innerW, height: 160)).height)
            note.frame = NSRect(x: pad, y: y, width: innerW, height: height)
            bg.addSubview(note)
            y += height
        }

        if let line = contextLine(usage.context) {
            y += 12
            let label = NativeLabel.make(font: small, color: palette.muted, lines: 1, breakMode: .byTruncatingTail)
            label.stringValue = line
            label.setAccessibilityIdentifier("usage-context")
            label.frame = NSRect(x: pad, y: y, width: innerW, height: 16)
            bg.addSubview(label)
            y += 16
        }

        y += 14
        bg.frame = NSRect(x: 0, y: 0, width: width, height: y)
        return bg
    }

    static func contextValue(_ context: AgentUsage.Context?) -> String? {
        guard let context else { return nil }
        guard let capacity = context.capacity else { return L10n.tr("%@ tokens", tokens(context.used)) }
        let percent = context.fraction.map { " · \(Int(($0 * 100).rounded()))%" } ?? ""
        return "\(tokens(context.used)) / \(tokens(capacity))\(percent)"
    }

    static func contextLine(_ context: AgentUsage.Context?) -> String? {
        contextValue(context).map { L10n.tr("Context %@", $0) }
    }
}

// MARK: - 3. NativeBackgroundTasksPopoverController

@MainActor
final class NativeBackgroundTasksPopoverController: NSViewController, NSTextFieldDelegate {
    weak var popover: NSPopover?
    private weak var streamModel: AgentStreamModel?
    private let style: AgentPaneStyle
    private var showsUnresolved = false
    private var showsRecovery = false
    private var showsRawPrompt = false
    private var replyField: NSTextField?

    init(streamModel: AgentStreamModel, style: AgentPaneStyle = .current) {
        self.streamModel = streamModel
        self.style = style
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = FlippedStackContainer(frame: .zero)
        rebuild()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if let streamModel {
            streamModel.backgroundTaskControls.reconcile(streamModel.backgroundTasks)
            streamModel.paneGate.observeDirectly(self) { [weak self] in self?.rebuild() }
            streamModel.backgroundTaskControls.observeDirectly(self) { [weak self] in self?.rebuild() }
        }
        rebuild()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        streamModel?.paneGate.removeDirectObserver(self)
        streamModel?.backgroundTaskControls.removeDirectObserver(self)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let streamModel,
              let field = obj.object as? NSTextField, field === replyField,
              let selID = streamModel.backgroundTaskControls.selectedTaskID,
              let target = streamModel.backgroundTaskControls.targets[selID] else { return }
        streamModel.backgroundTaskControls.setDraft(field.stringValue, target: target)
    }

    private static func statusIcon(_ task: AgentBackgroundTask) -> String {
        if task.needsReply || task.isInterrupted { return "exclamationmark.circle" }
        if task.isFailed { return "xmark.circle" }
        if task.isPartial { return "clock" }
        switch task.state {
        case "running", "starting": return "arrow.triangle.2.circlepath"
        case "waiting": return "clock"
        case "idle": return "pause.circle"
        case "stopped": return "stop.circle"
        case "completed": return "checkmark.circle"
        case "failed": return "xmark.circle"
        default: return "questionmark.circle"
        }
    }

    private func statusBadge(_ task: AgentBackgroundTask, palette: NativePanePalette.Resolved) -> NSView {
        let color: NSColor = (task.needsReply || task.state == "waiting" || task.isInterrupted || task.isFailed || task.isPartial)
            ? NativePanePalette.stateWaiting
            : (task.state == "running" || task.state == "starting" ? NSColor(AppTheme.stateBusy) : palette.muted)
        let box = FlippedStackContainer(frame: .zero)
        let iv = NSImageView(frame: NSRect(x: 0, y: 2, width: 12, height: 12))
        iv.image = NativePanePalette.symbol(Self.statusIcon(task), size: MacType.caption, color: color)
        let lbl = NativeLabel.make(font: style.typeface.nsFont(size: style.tinySize), color: color, lines: 1)
        lbl.stringValue = task.statusLabel
        lbl.sizeToFit()
        lbl.frame = NSRect(x: 16, y: 0, width: ceil(lbl.frame.width), height: 15)
        box.frame = NSRect(x: 0, y: 0, width: 16 + ceil(lbl.frame.width), height: 16)
        box.addSubview(iv)
        box.addSubview(lbl)
        return box
    }

    func rebuild() {
        guard let streamModel else { return }
        let controls = streamModel.backgroundTaskControls
        let tasks = streamModel.backgroundTasks
        controls.reconcile(tasks)
        let focused = view.window?.firstResponder
        let keepReply = replyField != nil && replyField?.currentEditor() === focused
        for sub in view.subviews {
            if keepReply, let rf = replyField, rf.isDescendant(of: sub) { continue }
            sub.removeFromSuperview()
        }

        if let selID = controls.selectedTaskID, let task = tasks.first(where: { $0.id == selID }) {
            buildDetail(task: task, streamModel: streamModel)
        } else {
            replyField = nil
            buildOverview(tasks: tasks, streamModel: streamModel)
        }
    }

    private func buildOverview(tasks: [AgentBackgroundTask], streamModel: AgentStreamModel) {
        let palette = NativePanePalette.resolve(style)
        let width: CGFloat = 440
        let tinyFont = style.typeface.nsFont(size: style.tinySize)
        var y: CGFloat = 16

        let title = NativeLabel.make(font: style.typeface.nsFont(size: 14, weight: .semibold), color: palette.foreground, lines: 1)
        title.stringValue = L10n.tr("Subsession")
        title.sizeToFit()
        title.frame = NSRect(x: 16, y: y, width: ceil(title.frame.width), height: 18)
        view.addSubview(title)

        let countLbl = NativeLabel.make(font: MetricTypography.font(size: style.smallSize), color: palette.muted, lines: 1)
        countLbl.stringValue = "\(tasks.count)"
        countLbl.sizeToFit()
        countLbl.frame = NSRect(x: title.frame.maxX + 6, y: y + 2, width: ceil(countLbl.frame.width), height: 16)
        view.addSubview(countLbl)

        if let attn = AgentBackgroundTask.attentionSummary(tasks) {
            let al = NativeLabel.make(font: tinyFont, color: NativePanePalette.stateWaiting, lines: 1)
            al.stringValue = "⚠ " + attn
            al.sizeToFit()
            al.frame = NSRect(x: width - 16 - ceil(al.frame.width), y: y + 2, width: ceil(al.frame.width), height: 15)
            view.addSubview(al)
        }
        y += 22

        if let cwd = streamModel.cwd, !cwd.isEmpty {
            let cl = NativeLabel.make(font: MetricTypography.font(size: style.tinySize), color: palette.muted, lines: 1, breakMode: .byTruncatingMiddle)
            cl.stringValue = (cwd as NSString).lastPathComponent
            cl.toolTip = cwd
            cl.frame = NSRect(x: 16, y: y, width: width - 32, height: 15)
            view.addSubview(cl)
            y += 18
        }
        y += 10

        let sep1 = NativeSurfaceView(frame: NSRect(x: 0, y: y, width: width, height: 1))
        sep1.fillColor = palette.border
        view.addSubview(sep1)
        y += 1

        let ordered = AgentBackgroundTask.ordered(tasks)
        if ordered.isEmpty {
            let empty = NativeLabel.make(font: style.typeface.nsFont(size: style.smallSize), color: palette.muted, lines: 1)
            empty.stringValue = L10n.tr("No subsessions")
            empty.alignment = .center
            empty.frame = NSRect(x: 0, y: y + 28, width: width, height: 18)
            view.addSubview(empty)
            y += 74
        } else {
            let listContent = FlippedStackContainer(frame: .zero)
            var ly: CGFloat = 0
            for (idx, task) in ordered.enumerated() {
                let rowBtn = NativeCustomButton(frame: NSRect(x: 0, y: ly, width: width, height: 65))
                rowBtn.shapeStyle = .rounded(MacRadius.medium)
                rowBtn.hoverFill = palette.hover
                rowBtn.identifier = NSUserInterfaceItemIdentifier("background-task-\(task.id)")
                rowBtn.setAccessibilityIdentifier("background-task-\(task.id)")
                let tid = task.id
                rowBtn.onTap = { [weak streamModel] in streamModel?.backgroundTaskControls.selectedTaskID = tid }
                listContent.addSubview(rowBtn)

                let badge = statusBadge(task, palette: palette)
                badge.frame.origin = NSPoint(x: width - 34 - badge.frame.width, y: ly + 13)
                listContent.addSubview(badge)

                let tLbl = NativeLabel.make(font: style.typeface.nsFont(size: 13, weight: .medium), color: palette.foreground, lines: 1, breakMode: .byTruncatingTail)
                tLbl.stringValue = task.displayTitle
                tLbl.toolTip = task.displayTitle
                tLbl.frame = NSRect(x: 16, y: ly + 12, width: max(40, badge.frame.minX - 24), height: 18)
                listContent.addSubview(tLbl)

                let sLbl = NativeLabel.make(font: tinyFont, color: palette.muted, lines: 1, breakMode: .byTruncatingTail)
                sLbl.stringValue = task.activitySummary
                sLbl.toolTip = task.activitySummary
                sLbl.frame = NSRect(x: 16, y: ly + 35, width: width - 52, height: 15)
                listContent.addSubview(sLbl)

                let chev = NSImageView(frame: NSRect(x: width - 24, y: ly + 27, width: 10, height: 11))
                chev.image = NativePanePalette.symbol("chevron.right", size: MacType.footnote, color: palette.muted)
                listContent.addSubview(chev)

                ly += 65
                if idx + 1 < ordered.count {
                    let d = NativeSurfaceView(frame: NSRect(x: 16, y: ly, width: width - 32, height: 1))
                    d.fillColor = palette.border
                    listContent.addSubview(d)
                    ly += 1
                }
            }
            listContent.frame = NSRect(x: 0, y: 0, width: width, height: ly)
            let scrollH = min(ly, 330)
            let sc = NSScrollView(frame: NSRect(x: 0, y: y, width: width, height: scrollH))
            sc.drawsBackground = false
            sc.borderType = .noBorder
            sc.hasVerticalScroller = true
            sc.autohidesScrollers = true
            sc.documentView = listContent
            view.addSubview(sc)
            y += scrollH
        }

        let sep2 = NativeSurfaceView(frame: NSRect(x: 0, y: y, width: width, height: 1))
        sep2.fillColor = palette.border
        view.addSubview(sep2)
        y += 9

        let controls = streamModel.backgroundTaskControls
        if !controls.unresolved.isEmpty {
            let btn = NativeCustomButton(frame: .zero)
            btn.horizontalPadding = 0
            btn.iconImage = NativePanePalette.symbol(showsUnresolved ? "chevron.down" : "chevron.right", size: MacIcon.small, weight: .semibold, color: palette.muted)
            btn.titleText = L10n.tr("Pending controls: %lld", controls.unresolved.count)
            btn.titleFont = tinyFont
            btn.titleColor = palette.muted
            btn.onTap = { [weak self] in self?.showsUnresolved.toggle(); self?.rebuild() }
            btn.frame = NSRect(x: 16, y: y, width: btn.fittingWidth() + 8, height: 18)
            view.addSubview(btn)
            y += 22
            if showsUnresolved {
                for rec in controls.unresolved {
                    let qb = NSButton(title: L10n.tr("Check %@", rec.id), target: nil, action: nil)
                    qb.bezelStyle = .rounded
                    qb.controlSize = .small
                    qb.isEnabled = streamModel.canControlBackgroundTasks
                    let req = rec.request
                    let actTarget = NativeMenuActionTarget { [weak streamModel] in
                        _ = streamModel?.controlBackgroundTask(.query(req))
                    }
                    qb.target = actTarget
                    qb.action = #selector(NativeMenuActionTarget.invoke(_:))
                    objcRetainTarget(actTarget, on: qb)
                    qb.sizeToFit()
                    qb.frame.origin = NSPoint(x: 28, y: y)
                    view.addSubview(qb)
                    y += qb.frame.height + 6
                }
            }
        }

        let foot = NativeLabel.make(font: tinyFont, color: palette.muted, lines: 1)
        foot.stringValue = L10n.tr("ⓘ Select a subsession for details")
        foot.frame = NSRect(x: 16, y: y, width: width - 32, height: 16)
        view.addSubview(foot)
        y += 26

        applyPopoverContentSize(NSSize(width: width, height: y), in: popover)
    }

    private var retainedTargets: [NativeMenuActionTarget] = []
    private func objcRetainTarget(_ target: NativeMenuActionTarget, on _: AnyObject) {
        retainedTargets.append(target)
    }

    private func buildDetail(task: AgentBackgroundTask, streamModel: AgentStreamModel) {
        retainedTargets.removeAll()
        let controls = streamModel.backgroundTaskControls
        let palette = NativePanePalette.resolve(style)
        let width: CGFloat = 440
        let smallFont = style.typeface.nsFont(size: style.smallSize)
        let tinyFont = style.typeface.nsFont(size: style.tinySize)
        let canControl = streamModel.canControlBackgroundTasks
        let target = controls.targets[task.id]
        var y: CGFloat = 16

        let backBtn = NativeCustomButton(frame: .zero)
        backBtn.horizontalPadding = 0
        backBtn.iconImage = NativePanePalette.symbol("chevron.left", size: MacType.footnote, weight: .semibold, color: palette.muted)
        backBtn.titleText = L10n.tr("All Subsessions")
        backBtn.titleFont = smallFont
        backBtn.titleColor = palette.muted
        backBtn.identifier = NSUserInterfaceItemIdentifier("background-tasks-back")
        backBtn.setAccessibilityIdentifier("background-tasks-back")
        backBtn.onTap = { [weak streamModel] in streamModel?.backgroundTaskControls.selectedTaskID = nil }
        backBtn.frame = NSRect(x: 16, y: y, width: backBtn.fittingWidth() + 8, height: 18)
        view.addSubview(backBtn)
        y += 28

        let badge = statusBadge(task, palette: palette)
        badge.frame.origin = NSPoint(x: width - 16 - badge.frame.width, y: y + 2)
        view.addSubview(badge)

        let title = NativeLabel.make(font: style.typeface.nsFont(size: 14, weight: .medium), color: palette.foreground, lines: 2, breakMode: .byTruncatingTail)
        title.stringValue = task.displayTitle
        let tw = max(60, badge.frame.minX - 28)
        let th = ceil(title.sizeThatFits(NSSize(width: tw, height: 42)).height)
        title.frame = NSRect(x: 16, y: y, width: tw, height: th)
        view.addSubview(title)
        y += max(th, 20) + 14

        let sep1 = NativeSurfaceView(frame: NSRect(x: 0, y: y, width: width, height: 1))
        sep1.fillColor = palette.border
        view.addSubview(sep1)
        y += 1

        let doc = FlippedStackContainer(frame: .zero)
        let innerW = width - 32
        var dy: CGFloat = 16

        if task.needsReply {
            let rl = NativeLabel.make(font: smallFont, color: NativePanePalette.stateWaiting, lines: 1)
            rl.stringValue = "⚠ " + task.statusLabel
            rl.frame = NSRect(x: 16, y: dy, width: innerW, height: 16)
            doc.addSubview(rl)
            dy += 22

            let sumV = NativeSelectableTextView()
            let rsz = sumV.configure(text: task.displayRequestSummary ?? "Waiting for Input", typeface: style.typeface, size: style.smallSize, color: palette.foreground, width: innerW)
            sumV.frame = NSRect(x: 16, y: dy, width: innerW, height: ceil(rsz.height))
            doc.addSubview(sumV)
            dy += ceil(rsz.height) + 8

            if task.showsApprovalControls, let target {
                let enabled = canControl && !controls.blocked(task)
                let allowT = NativeMenuActionTarget { [weak streamModel] in _ = streamModel?.controlBackgroundTask(.approve(target)) }
                retainedTargets.append(allowT)
                let allowB = NSButton(title: L10n.tr("Approve Once"), target: allowT, action: #selector(NativeMenuActionTarget.invoke(_:)))
                allowB.bezelStyle = .rounded
                allowB.isEnabled = enabled
                allowB.sizeToFit()
                allowB.frame.origin = NSPoint(x: 16, y: dy)
                doc.addSubview(allowB)

                let denyT = NativeMenuActionTarget { [weak streamModel] in _ = streamModel?.controlBackgroundTask(.deny(target)) }
                retainedTargets.append(denyT)
                let denyB = NSButton(title: L10n.tr("Decline"), target: denyT, action: #selector(NativeMenuActionTarget.invoke(_:)))
                denyB.bezelStyle = .rounded
                denyB.isEnabled = enabled
                denyB.sizeToFit()
                denyB.frame.origin = NSPoint(x: allowB.frame.maxX + 8, y: dy)
                doc.addSubview(denyB)
                dy += allowB.frame.height + 12
            }
        }

        let dynHdr = NativeLabel.make(font: tinyFont, color: palette.muted, lines: 1)
        dynHdr.stringValue = L10n.tr("Recent Activity")
        dynHdr.frame = NSRect(x: 16, y: dy, width: innerW, height: 15)
        doc.addSubview(dynHdr)
        dy += 20

        let dynV = NativeSelectableTextView()
        let dsz = dynV.configure(text: task.detailMessage.isEmpty ? "No activity yet" : task.detailMessage, typeface: style.typeface, size: style.smallSize, color: palette.foreground, width: innerW)
        dynV.frame = NSRect(x: 16, y: dy, width: innerW, height: ceil(dsz.height))
        doc.addSubview(dynV)
        dy += ceil(dsz.height) + 14

        let promptDisc = NativeCustomButton(frame: .zero)
        promptDisc.horizontalPadding = 0
        promptDisc.iconImage = NativePanePalette.symbol(showsRawPrompt ? "chevron.down" : "chevron.right", size: MacIcon.small, weight: .semibold, color: palette.muted)
        promptDisc.titleText = L10n.tr("Original Prompt and Identifiers")
        promptDisc.titleFont = tinyFont
        promptDisc.titleColor = palette.muted
        promptDisc.onTap = { [weak self] in self?.showsRawPrompt.toggle(); self?.rebuild() }
        promptDisc.frame = NSRect(x: 16, y: dy, width: promptDisc.fittingWidth() + 8, height: 18)
        doc.addSubview(promptDisc)
        dy += 24

        if showsRawPrompt {
            let pv = NativeSelectableTextView()
            let psz = pv.configure(text: (task.prompt.isEmpty ? "No prompt provided" : task.prompt) + "\n\n\(task.statusLabel) · \(task.id)", typeface: style.typeface, size: 11, mono: true, color: palette.muted, width: innerW)
            pv.frame = NSRect(x: 16, y: dy, width: innerW, height: ceil(psz.height))
            doc.addSubview(pv)
            dy += ceil(psz.height) + 8
        }
        dy += 8
        doc.frame = NSRect(x: 0, y: 0, width: width, height: max(240, dy))

        let sc = NSScrollView(frame: NSRect(x: 0, y: y, width: width, height: 240))
        sc.drawsBackground = false
        sc.borderType = .noBorder
        sc.hasVerticalScroller = true
        sc.autohidesScrollers = true
        sc.documentView = doc
        view.addSubview(sc)
        y += 240

        if !task.supportsControl || target == nil {
            let sep = NativeSurfaceView(frame: NSRect(x: 0, y: y, width: width, height: 1))
            sep.fillColor = palette.border
            view.addSubview(sep)
            let canStopOnly = task.supportsStopOnly && streamModel.connected && !streamModel.readOnlyHistory
            var textMaxW = innerW
            if task.supportsStopOnly {
                let stopT = NativeMenuActionTarget { [weak streamModel] in
                    guard EditConfirmation.ask("Stop the Background Task?", detail: "The operation this background task is running will be interrupted.", action: "Stop") else { return }
                    _ = streamModel?.stopReadOnlyBackgroundTask(task.id)
                }
                retainedTargets.append(stopT)
                let stopBtn = NSButton(title: L10n.tr("Stop"), target: stopT, action: #selector(NativeMenuActionTarget.invoke(_:)))
                stopBtn.bezelStyle = .rounded
                stopBtn.isEnabled = canStopOnly
                stopBtn.sizeToFit()
                stopBtn.frame.origin = NSPoint(x: width - 16 - stopBtn.frame.width, y: y + 10)
                view.addSubview(stopBtn)
                textMaxW = max(80, stopBtn.frame.minX - 24)
            }
            let note = NativeLabel.make(font: tinyFont, color: palette.muted, lines: 1)
            note.stringValue = L10n.tr("Status syncs from the provider; send further instructions in the main conversation")
            note.frame = NSRect(x: 16, y: y + 14, width: textMaxW, height: 16)
            view.addSubview(note)
            y += 44
        } else if task.isLive, let target {
            let sep = NativeSurfaceView(frame: NSRect(x: 0, y: y, width: width, height: 1))
            sep.fillColor = palette.border
            view.addSubview(sep)
            y += 14

            if !canControl {
                let offline = NativeLabel.make(font: tinyFont, color: palette.muted, lines: 1)
                offline.stringValue = L10n.tr("Reply to or stop the subsession once the connection returns")
                offline.frame = NSRect(x: 16, y: y, width: innerW, height: 15)
                view.addSubview(offline)
                y += 21
            }

            let controlsEnabled = canControl && !controls.blocked(task)
            let stopT = NativeMenuActionTarget { [weak streamModel] in
                guard EditConfirmation.ask("Stop the Background Task?", detail: "The operation this background task is running will be interrupted.", action: "Stop") else { return }
                _ = streamModel?.controlBackgroundTask(.stop(target))
            }
            retainedTargets.append(stopT)
            let stopBtn = NSButton(title: L10n.tr("Stop"), target: stopT, action: #selector(NativeMenuActionTarget.invoke(_:)))
            stopBtn.bezelStyle = .rounded
            stopBtn.isEnabled = controlsEnabled
            stopBtn.sizeToFit()
            stopBtn.frame.origin = NSPoint(x: width - 16 - stopBtn.frame.width, y: y)
            view.addSubview(stopBtn)

            let draftVal = controls.drafts[task.id] ?? ""
            let sendAllowed = controlsEnabled
                && !draftVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !(task.requestID != nil && (!["approval_required", "user_input_required"].contains(task.requestKind ?? "") || (task.requestSequence ?? 0) == 0))
            let sendT = NativeMenuActionTarget { [weak streamModel] in
                guard let streamModel else { return }
                _ = streamModel.controlBackgroundTask(.send(target, streamModel.backgroundTaskControls.drafts[task.id] ?? ""))
            }
            retainedTargets.append(sendT)
            let sendBtn = NSButton(title: L10n.tr("Send"), target: sendT, action: #selector(NativeMenuActionTarget.invoke(_:)))
            sendBtn.bezelStyle = .rounded
            sendBtn.isEnabled = sendAllowed
            sendBtn.sizeToFit()
            sendBtn.frame.origin = NSPoint(x: stopBtn.frame.minX - 8 - sendBtn.frame.width, y: y)
            view.addSubview(sendBtn)

            let rf = replyField ?? {
                let f = NSTextField(string: "")
                f.bezelStyle = .roundedBezel
                f.delegate = self
                return f
            }()
            replyField = rf
            rf.placeholderString = task.replyPlaceholder
            if rf.stringValue != draftVal { rf.stringValue = draftVal }
            rf.isEnabled = controlsEnabled
            rf.frame = NSRect(x: 16, y: y, width: max(80, sendBtn.frame.minX - 24), height: 24)
            if rf.superview !== view { view.addSubview(rf) }
            y += 32

            if let record = controls.latest[task.id] {
                let statusText = record.phase == "confirmed" ? "Original input confirmed"
                    : record.phase == "admitted" ? "Accepted; waiting for original input confirmation"
                    : record.phase == "rejected" ? "Control didn't take effect; draft kept"
                    : record.phase == "unknown" ? "Result unconfirmed; verify the original request only" : "Waiting for the runtime to accept"
                let sl = NativeLabel.make(font: tinyFont, color: palette.muted, lines: 1)
                sl.stringValue = statusText
                sl.frame = NSRect(x: 16, y: y, width: innerW - 90, height: 16)
                view.addSubview(sl)
                if record.unresolved {
                    let req = record.request
                    let qt = NativeMenuActionTarget { [weak streamModel] in _ = streamModel?.controlBackgroundTask(.query(req)) }
                    retainedTargets.append(qt)
                    let qb = NSButton(title: L10n.tr("Verify Original Request"), target: qt, action: #selector(NativeMenuActionTarget.invoke(_:)))
                    qb.bezelStyle = .rounded
                    qb.controlSize = .small
                    qb.isEnabled = canControl
                    qb.sizeToFit()
                    qb.frame.origin = NSPoint(x: width - 16 - qb.frame.width, y: y - 2)
                    view.addSubview(qb)
                }
                y += 22
            }
            y += 8
        }

        applyPopoverContentSize(NSSize(width: width, height: y), in: popover)
    }
}

// MARK: - 4. NativeSavedPromptsPopoverController (Direct SavedPromptLibrary MVC, Zero ViewModel)

@MainActor
final class NativeSavedPromptsPopoverController: NSViewController, NSTextFieldDelegate, NSTextViewDelegate {
    weak var popover: NSPopover?
    private let library: SavedPromptLibrary
    private let style: AgentPaneStyle
    private let getDraft: () -> String
    private let setDraft: (String) -> Void
    private let canEdit: () -> Bool
    private let onClose: () -> Void

    private var query = ""
    private var editing = false
    private var editingID: UUID?
    private var titleText = ""
    private var bodyText = ""
    private var showsName = false
    private var failures: [String: String] = [:]

    private var searchField: NSTextField?
    private var nameField: NSTextField?
    private var editorTextView: NSTextView?
    private var retainedTargets: [NativeMenuActionTarget] = []

    init(
        library: SavedPromptLibrary = .shared,
        style: AgentPaneStyle,
        getDraft: @escaping () -> String,
        setDraft: @escaping (String) -> Void,
        canEdit: @escaping () -> Bool,
        onClose: @escaping () -> Void
    ) {
        self.library = library
        self.style = style
        self.getDraft = getDraft
        self.setDraft = setDraft
        self.canEdit = canEdit
        self.onClose = onClose
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = FlippedStackContainer(frame: .zero)
        rebuild()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        library.observeDirectly(self) { [weak self] in
            self?.rebuild()
        }
        rebuild()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        library.removeDirectObserver(self)
    }

    private var canSavePrompt: Bool {
        !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var currentFeedbackError: String? {
        var combined: [String] = []
        if let loadErr = library.loadError {
            combined.append(L10n.tr("Could not load saved prompts. Reload and try again.\n%@", loadErr.localizedDescription))
        }
        for key in failures.keys.sorted() {
            if let msg = failures[key] { combined.append(msg) }
        }
        return combined.isEmpty ? nil : combined.joined(separator: "\n\n")
    }

    private var filteredRows: [SavedPromptRow] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return library.prompts.filter {
            search.isEmpty || $0.title.localizedStandardContains(search) || $0.text.localizedStandardContains(search)
        }.map { prompt in
            SavedPromptRow(
                id: prompt.id,
                title: prompt.title,
                preview: String(prompt.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(180)),
                heading: prompt.title == SavedPrompt.automaticTitle(for: prompt.text) ? nil : prompt.title
            )
        }
    }

    private func beginCreate(from draft: String) {
        editingID = nil
        bodyText = draft
        titleText = ""
        showsName = false
        editing = true
        rebuild()
    }

    private func beginEdit(_ id: UUID) {
        guard let prompt = library.prompts.first(where: { $0.id == id }) else { return }
        editingID = id
        titleText = prompt.title
        showsName = prompt.title != SavedPrompt.automaticTitle(for: prompt.text)
        bodyText = prompt.text
        editing = true
        rebuild()
    }

    private func cancelEditing() {
        editing = false
        rebuild()
    }

    private func saveCurrentPrompt() {
        guard canSavePrompt else { return }
        do {
            try library.save(id: editingID, title: titleText, text: bodyText)
            failures.removeValue(forKey: "save")
            editing = false
            query = ""
            rebuild()
        } catch {
            failures["save"] = L10n.tr("Prompt was not saved. Keep the text and try again.\n%@", String(describing: error))
            rebuild()
        }
    }

    private func deletePrompt(_ id: UUID) {
        do {
            try library.delete(id)
            failures.removeValue(forKey: "delete")
            rebuild()
        } catch {
            failures["delete"] = L10n.tr("Prompt was not deleted. Try again.\n%@", String(describing: error))
            rebuild()
        }
    }

    private func reloadLibrary() {
        try? library.reload()
        rebuild()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let tf = obj.object as? NSTextField else { return }
        if tf === searchField {
            query = tf.stringValue
            rebuild()
        } else if tf === nameField {
            titleText = tf.stringValue
        }
    }

    func textDidChange(_ notification: Notification) {
        if let tv = notification.object as? NSTextView, tv === editorTextView {
            let wasSaveable = canSavePrompt
            bodyText = tv.string
            if canSavePrompt != wasSaveable {
                rebuild()
            }
        }
    }

    func rebuild() {
        retainedTargets.removeAll()
        let focused = view.window?.firstResponder
        let keepSearch = !editing && searchField != nil && searchField?.currentEditor() === focused
        let keepName = editing && nameField != nil && nameField?.currentEditor() === focused
        let keepEditor = editing && editorTextView != nil && editorTextView === focused

        for sub in view.subviews {
            if keepSearch, let sf = searchField, sf.isDescendant(of: sub) { continue }
            if keepName, let nf = nameField, nf.isDescendant(of: sub) { continue }
            if keepEditor, let ev = editorTextView, ev.isDescendant(of: sub) { continue }
            sub.removeFromSuperview()
        }

        let palette = NativePanePalette.resolve(style)
        let width: CGFloat = 360
        var y: CGFloat = 10

        // Header
        var hx: CGFloat = 12
        if editing {
            let back = makeIconBtn("chevron.left", label: "Back to Saved Prompts") { [weak self] in self?.cancelEditing() }
            back.frame = NSRect(x: hx, y: y, width: 24, height: 24)
            view.addSubview(back)
            hx += 28
        }
        let hTitle = NativeLabel.make(font: .systemFont(ofSize: MacType.list, weight: .medium), color: palette.foreground, lines: 1)
        hTitle.stringValue = editing ? "Save Prompt" : "Saved Prompt"
        hTitle.toolTip = "Stored on this Mac and shared across sessions"
        hTitle.sizeToFit()
        hTitle.frame = NSRect(x: hx, y: y + 3, width: ceil(hTitle.frame.width), height: 18)
        view.addSubview(hTitle)

        var rx: CGFloat = width - 12
        let closeBtn = makeIconBtn("xmark", label: "Close Saved Prompts") { [weak self] in self?.onClose() }
        rx -= 24
        closeBtn.frame = NSRect(x: rx, y: y, width: 24, height: 24)
        view.addSubview(closeBtn)

        if !editing {
            let addBtn = makeIconBtn("plus", label: "New Prompt") { [weak self] in self?.beginCreate(from: "") }
            rx -= 28
            addBtn.frame = NSRect(x: rx, y: y, width: 24, height: 24)
            view.addSubview(addBtn)
        }

        if let err = currentFeedbackError {
            let fb = NativeLocalFeedbackButton(frame: .zero)
            fb.configure(title: "Saved prompt needs attention", error: err, recoveryTitle: "Reload") { [weak self] in
                self?.reloadLibrary()
            }
            rx -= 28
            fb.frame = NSRect(x: rx, y: y, width: 24, height: 24)
            view.addSubview(fb)
        }
        y += 34

        if editing {
            buildEditor(y: y, width: width, palette: palette, keepEditor: keepEditor, keepName: keepName)
        } else {
            buildLibrary(y: y, width: width, palette: palette, keepSearch: keepSearch)
        }
    }

    private func makeIconBtn(_ sym: String, label: String, action: @escaping () -> Void) -> NativeCustomButton {
        let palette = NativePanePalette.resolve(style)
        let b = NativeCustomButton(frame: .zero)
        b.shapeStyle = .rounded(MacRadius.medium)
        b.hoverFill = palette.hover
        b.iconImage = NativePanePalette.symbol(sym, size: MacType.caption, weight: .medium, color: palette.muted)
        b.accessibilityCustomLabel = label
        b.toolTip = label
        b.onTap = action
        return b
    }

    private func buildLibrary(y startY: CGFloat, width: CGFloat, palette: NativePanePalette.Resolved, keepSearch: Bool) {
        var y = startY
        let sfBox: NativeSurfaceView
        let sf: NSTextField
        if let existing = searchField, let box = existing.superview as? NativeSurfaceView {
            sf = existing
            sfBox = box
        } else {
            let box = NativeSurfaceView(frame: .zero)
            box.cornerRadius = MacRadius.medium
            box.fillColor = NativePanePalette.text.withAlphaComponent(0.04)
            let icon = NSImageView(frame: NSRect(x: 10, y: 10, width: 12, height: 12))
            icon.image = NativePanePalette.symbol("magnifyingglass", size: MacType.caption, color: palette.muted)
            box.addSubview(icon)
            let f = NSTextField(string: "")
            f.placeholderString = L10n.tr("Search Prompts")
            f.font = .systemFont(ofSize: MacType.secondary)
            f.textColor = palette.foreground
            f.isBezeled = false
            f.drawsBackground = false
            f.focusRingType = .none
            f.setAccessibilityLabel(L10n.tr("Search Saved Prompts"))
            f.delegate = self
            box.addSubview(f)
            searchField = f
            sf = f
            sfBox = box
        }
        if !keepSearch, sf.stringValue != query { sf.stringValue = query }
        sfBox.frame = NSRect(x: 12, y: y, width: width - 24, height: 32)
        sf.frame = NSRect(x: 28, y: 7, width: width - 24 - 36, height: 18)
        if sfBox.superview !== view { view.addSubview(sfBox) }
        y += 38

        let rows = filteredRows
        if rows.isEmpty {
            let emptyLbl = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary, weight: .medium), color: palette.muted, lines: 2, breakMode: .byWordWrapping)
            emptyLbl.alignment = .center
            emptyLbl.stringValue = query.isEmpty ? L10n.tr("No saved prompts yet\nSave a frequently used instruction to select it here.") : "No matches"
            emptyLbl.frame = NSRect(x: 20, y: y + 18, width: width - 40, height: 38)
            view.addSubview(emptyLbl)
            y += 74
        } else {
            let doc = FlippedStackContainer(frame: .zero)
            var ly: CGFloat = 0
            let editable = canEdit()
            for row in rows {
                let card = NativeSurfaceView(frame: .zero)
                card.cornerRadius = MacRadius.medium
                let textW = width - 12 - 44
                var cy: CGFloat = 8
                if let heading = row.heading {
                    let hl = NativeLabel.make(font: .systemFont(ofSize: MacType.caption, weight: .medium), color: palette.muted, lines: 1, breakMode: .byTruncatingTail)
                    hl.stringValue = heading
                    hl.frame = NSRect(x: 10, y: cy, width: textW, height: 15)
                    card.addSubview(hl)
                    cy += 19
                }
                let pl = NativeLabel.make(font: .systemFont(ofSize: MacType.list), color: palette.foreground, lines: 2, breakMode: .byTruncatingTail)
                pl.stringValue = row.preview
                let ph = max(18, min(38, ceil(pl.sizeThatFits(NSSize(width: textW, height: 42)).height)))
                pl.frame = NSRect(x: 10, y: cy, width: textW, height: ph)
                card.addSubview(pl)
                cy += ph + 8
                let rowH = max(40, cy)

                let pickBtn = NativeCustomButton(frame: NSRect(x: 0, y: 0, width: width - 12 - 32, height: rowH))
                pickBtn.shapeStyle = .rounded(MacRadius.medium)
                pickBtn.hoverFill = NativePanePalette.text.withAlphaComponent(0.05)
                pickBtn.isEnabled = editable
                pickBtn.accessibilityCustomLabel = L10n.tr("Use %@", row.title)
                pickBtn.toolTip = "Inserts into the composer; edit before sending"
                let rowID = row.id
                pickBtn.onTap = { [weak self] in
                    guard let self else { return }
                    if let next = self.library.prompts.first(where: { $0.id == rowID })?.appending(to: self.getDraft()) {
                        self.setDraft(next)
                        self.onClose()
                    }
                }
                card.addSubview(pickBtn)

                let moreBtn = NativeCustomButton(frame: NSRect(x: width - 12 - 29, y: floor((rowH - 28) * 0.5), width: 24, height: 28))
                moreBtn.shapeStyle = .rounded(MacRadius.medium)
                moreBtn.hoverFill = palette.hover
                moreBtn.iconImage = NativePanePalette.symbol("ellipsis", size: MacType.secondary, weight: .medium, color: palette.muted)
                moreBtn.accessibilityCustomLabel = L10n.tr("Manage %@", row.title)
                let anchor = moreBtn.attachMenuAnchor()
                let rowCopy = row
                moreBtn.onTap = { [weak self] in
                    guard let self else { return }
                    let m = TexoMenu.make()
                    m.addActionItem(title: L10n.tr("Edit")) { [weak self] in
                        self?.beginEdit(rowCopy.id)
                    }
                    m.addActionItem(title: L10n.tr("Delete")) { [weak self] in
                        self?.confirmDelete(rowCopy)
                    }
                    anchor.popUp(SnapshotMenu(of: m))
                }
                card.addSubview(moreBtn)

                card.frame = NSRect(x: 6, y: ly, width: width - 12, height: rowH)
                doc.addSubview(card)
                ly += rowH + 2
            }
            doc.frame = NSRect(x: 0, y: 0, width: width, height: ly)
            let scrollH = min(max(ly, 44), 280)
            let sc = NSScrollView(frame: NSRect(x: 0, y: y, width: width, height: scrollH))
            sc.drawsBackground = false
            sc.borderType = .noBorder
            sc.hasVerticalScroller = true
            sc.autohidesScrollers = true
            sc.documentView = doc
            view.addSubview(sc)
            y += scrollH + 6
        }

        let sep = NativeSurfaceView(frame: NSRect(x: 0, y: y, width: width, height: 1))
        sep.fillColor = palette.border
        view.addSubview(sep)
        y += 4

        let draft = getDraft()
        let saveDraftBtn = NativeCustomButton(frame: .zero)
        saveDraftBtn.horizontalPadding = 4
        saveDraftBtn.titleText = L10n.tr("Save Current Input")
        saveDraftBtn.titleFont = .systemFont(ofSize: MacType.caption, weight: .medium)
        saveDraftBtn.titleColor = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? palette.muted.withAlphaComponent(0.45) : palette.foreground
        saveDraftBtn.isEnabled = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        saveDraftBtn.identifier = NSUserInterfaceItemIdentifier("save-prompt-draft")
        saveDraftBtn.setAccessibilityIdentifier("save-prompt-draft")
        saveDraftBtn.onTap = { [weak self] in
            guard let self else { return }
            self.beginCreate(from: self.getDraft())
        }
        saveDraftBtn.frame = NSRect(x: 10, y: y, width: saveDraftBtn.fittingWidth() + 4, height: 28)
        view.addSubview(saveDraftBtn)

        let hint = NativeLabel.make(font: .systemFont(ofSize: MacType.footnote), color: palette.muted, lines: 1)
        hint.stringValue = L10n.tr("Fills the composer when chosen")
        hint.sizeToFit()
        hint.frame = NSRect(x: width - 14 - ceil(hint.frame.width), y: y + 7, width: ceil(hint.frame.width), height: 14)
        view.addSubview(hint)
        y += 36

        applyPopoverContentSize(NSSize(width: width, height: y), in: popover)
    }

    private func confirmDelete(_ row: SavedPromptRow) {
        if ConfirmSheet.ask(L10n.tr("Delete saved prompt “%@”?", row.title), detail: "This cannot be undone.", action: "Delete") {
            deletePrompt(row.id)
        }
    }

    private func buildEditor(y startY: CGFloat, width: CGFloat, palette: NativePanePalette.Resolved, keepEditor: Bool, keepName: Bool) {
        var y = startY
        let innerW = width - 24

        let editorBox: NativeSurfaceView
        let tv: NSTextView
        if let existing = editorTextView, let sc = existing.enclosingScrollView, let box = sc.superview as? NativeSurfaceView {
            tv = existing
            editorBox = box
        } else {
            let box = NativeSurfaceView(frame: .zero)
            box.cornerRadius = MacRadius.large
            box.fillColor = NativePanePalette.text.withAlphaComponent(0.035)
            box.borderColor = palette.border
            box.borderWidth = 1

            let sc = NSScrollView(frame: NSRect(x: 8, y: 8, width: innerW - 16, height: 164))
            sc.drawsBackground = false
            sc.borderType = .noBorder
            sc.hasVerticalScroller = true
            sc.autohidesScrollers = true

            let textV = NSTextView(frame: NSRect(x: 0, y: 0, width: innerW - 16, height: 164))
            textV.isRichText = false
            textV.allowsUndo = true
            textV.drawsBackground = false
            textV.font = .systemFont(ofSize: MacType.list)
            textV.textColor = palette.foreground
            textV.insertionPointColor = palette.foreground
            textV.setAccessibilityLabel(L10n.tr("Prompt Content"))
            textV.delegate = self
            sc.documentView = textV
            box.addSubview(sc)
            editorTextView = textV
            tv = textV
            editorBox = box
        }
        if !keepEditor, tv.string != bodyText { tv.string = bodyText }
        editorBox.frame = NSRect(x: 12, y: y, width: innerW, height: 180)
        if editorBox.superview !== view { view.addSubview(editorBox) }
        if !keepEditor { view.window?.makeFirstResponder(tv) }
        y += 190

        if showsName {
            let nfBox: NativeSurfaceView
            let nf: NSTextField
            if let existing = nameField, let box = existing.superview as? NativeSurfaceView {
                nf = existing
                nfBox = box
            } else {
                let box = NativeSurfaceView(frame: .zero)
                box.cornerRadius = MacRadius.medium
                box.fillColor = NativePanePalette.text.withAlphaComponent(0.035)
                let icon = NSImageView(frame: NSRect(x: 9, y: 9, width: 12, height: 12))
                icon.image = NativePanePalette.symbol("tag", size: MacType.caption, color: palette.muted)
                box.addSubview(icon)
                let f = NSTextField(string: "")
                f.placeholderString = L10n.tr("Name (optional)")
                f.font = .systemFont(ofSize: MacType.secondary)
                f.textColor = palette.foreground
                f.isBezeled = false
                f.drawsBackground = false
                f.focusRingType = .none
                f.setAccessibilityLabel(L10n.tr("Prompt Name (optional)"))
                f.delegate = self
                box.addSubview(f)
                nameField = f
                nf = f
                nfBox = box
            }
            if !keepName, nf.stringValue != titleText { nf.stringValue = titleText }
            nfBox.frame = NSRect(x: 12, y: y, width: innerW, height: 30)
            nf.frame = NSRect(x: 27, y: 6, width: innerW - 36, height: 18)
            if nfBox.superview !== view { view.addSubview(nfBox) }
            y += 40
        }

        if !showsName {
            let tagBtn = NativeCustomButton(frame: .zero)
            tagBtn.horizontalPadding = 4
            tagBtn.iconImage = NativePanePalette.symbol("tag", size: MacType.caption, color: palette.muted)
            tagBtn.titleText = L10n.tr("Add Name")
            tagBtn.titleFont = .systemFont(ofSize: MacType.caption)
            tagBtn.titleColor = palette.muted
            tagBtn.onTap = { [weak self] in self?.showsName = true; self?.rebuild() }
            tagBtn.frame = NSRect(x: 12, y: y, width: tagBtn.fittingWidth() + 4, height: 28)
            view.addSubview(tagBtn)
        }

        let saveBtn = NativeCustomButton(frame: .zero)
        saveBtn.shapeStyle = .rounded(MacRadius.medium)
        saveBtn.horizontalPadding = 15
        saveBtn.titleText = L10n.tr("Save")
        saveBtn.titleFont = .systemFont(ofSize: MacType.secondary, weight: .medium)
        saveBtn.titleColor = NSColor(AppTheme.onControlPrimary)
        saveBtn.normalFill = canSavePrompt ? palette.primary : palette.primary.withAlphaComponent(0.4)
        saveBtn.isEnabled = canSavePrompt
        saveBtn.identifier = NSUserInterfaceItemIdentifier("save-prompt-confirm")
        saveBtn.setAccessibilityIdentifier("save-prompt-confirm")
        saveBtn.onTap = { [weak self] in self?.saveCurrentPrompt() }
        let sw = saveBtn.fittingWidth()
        saveBtn.frame = NSRect(x: width - 12 - sw, y: y, width: sw, height: 28)
        view.addSubview(saveBtn)

        let cancelBtn = NativeCustomButton(frame: .zero)
        cancelBtn.horizontalPadding = 8
        cancelBtn.titleText = L10n.tr("Cancel")
        cancelBtn.titleFont = .systemFont(ofSize: MacType.secondary)
        cancelBtn.titleColor = palette.muted
        cancelBtn.onTap = { [weak self] in self?.cancelEditing() }
        let cw = cancelBtn.fittingWidth()
        cancelBtn.frame = NSRect(x: saveBtn.frame.minX - 6 - cw, y: y, width: cw, height: 28)
        view.addSubview(cancelBtn)

        y += 40
        applyPopoverContentSize(NSSize(width: width, height: y), in: popover)
    }
}

final class RetainingMenu: NSMenu {
    private let retained: [NSMenu]

    init(title: String, retaining menus: [NSMenu]) {
        retained = menus
        super.init(title: title)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("不走 nib") }
}
