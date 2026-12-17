import AppKit
import Combine
import TexoCore

struct FleetPresentation: Equatable {
    struct Machine: Identifiable, Equatable {
        let id: String
        let name: String
        let online: Bool
        let sessions: Int
        let load: String?
    }
    struct Quota: Identifiable, Equatable {
        let id: String
        let title: String
        /// No measurement yet. Show only the agent heading and its status.
        let used: Double?
        let level: FleetQuotaLevel
        let help: String
        var machine: String = ""
        var agent: String = ""
        var agentNote: String?
        var detail: String?
    }
    struct Route: Identifiable, Equatable {
        let id: String
        let title: String
        let status: String
        let failed: Bool
        let time: Date
        let help: String
    }
    var machines: [Machine] = []
    var quotas: [Quota] = []
    var routes: [Route] = []
    var error: String?
    var refreshing: Bool = false
}

@MainActor
final class FleetQuotaViewController: NSViewController {
    private let quotaModel: SharedQuotaModel
    private let content = FleetQuotaContentView(frame: NSRect(x: 0, y: 0, width: 480, height: 600))
    private var renderTimer: Timer?
    private var changes: AnyCancellable?

    init(workspace: WorkspaceModel) {
        quotaModel = workspace.quotaModel
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() { view = content }

    override func viewDidAppear() {
        super.viewDidAppear()
        content.onRefresh = { [weak self] in
            Task { [weak self] in
                await self?.quotaModel.refreshAll(force: true)
            }
        }
        changes = quotaModel.changes.sink { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.render()
            }
        }
        quotaModel.beginObservingFleet()
        render()
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.render() }
        }
        RunLoop.main.add(timer, forMode: .common)
        renderTimer = timer
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        renderTimer?.invalidate()
        renderTimer = nil
        changes?.cancel()
        changes = nil
        content.onRefresh = nil
        quotaModel.endObservingFleet()
    }

    private func render() {
        content.apply(quotaModel.fleetPresentation(at: UInt64(Date().timeIntervalSince1970)))
    }
}

@MainActor
final class FleetQuotaContentView: NSView {
    private let page = ToolPageView()
    private var current: FleetPresentation?
    var onRefresh: (() -> Void)?
    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        ToolKit.windowContent(self, minimum: NSSize(width: 420, height: 420), preferred: NSSize(width: 480, height: 600))
        page.translatesAutoresizingMaskIntoConstraints = false
        addSubview(page)
        NSLayoutConstraint.activate([
            page.leadingAnchor.constraint(equalTo: leadingAnchor),
            page.trailingAnchor.constraint(equalTo: trailingAnchor),
            page.topAnchor.constraint(equalTo: topAnchor),
            page.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ presentation: FleetPresentation) {
        guard presentation != current else { return }
        current = presentation
        page.setContent(build(presentation))
    }

    private func build(_ p: FleetPresentation) -> [NSView] {
        var sections: [NSView] = [header(p)]
        if let error = p.error {
            let label = ToolKit.label(error, size: MacType.secondary, color: SidebarInk.stateFailed, wraps: true)
            label.maximumNumberOfLines = 2
            label.toolTip = error
            sections.append(label)
        }
        let known = Set(p.machines.map(\.id))
        sections += p.machines.map { machine in
            machineCard(machine, quotas: p.quotas.filter { $0.machine == machine.id })
        }
        let orphans = p.quotas.filter { !known.contains($0.machine) }
        if !orphans.isEmpty {
            sections.append(ToolKit.card(ToolKit.vstack(agentGroups(orphans), spacing: 16)))
        }
        if p.quotas.isEmpty {
            sections.append(ToolKit.note(L10n.tr("No quota snapshots yet. Usage appears after an agent runs on a machine.")))
        }
        if !p.routes.isEmpty {
            let rows = p.routes.map { route -> NSView in
                let status = ToolKit.label(route.status, size: MacType.secondary,
                                           color: route.failed ? SidebarInk.stateFailed : NativePanePalette.mutedText)
                let time = ToolKit.label(Self.time.string(from: route.time), size: MacType.caption, color: NativePanePalette.mutedText)
                let row = ToolKit.hstack([ToolKit.label(route.title), ToolKit.spacer(), status, time], spacing: 8)
                row.toolTip = route.help
                row.heightAnchor.constraint(greaterThanOrEqualToConstant: 30).isActive = true
                return row
            }
            sections.append(ToolKit.vstack([
                ToolKit.title(L10n.tr("Recent routing decisions")),
                ToolKit.card(ToolKit.vstack(rows, spacing: 0), insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)),
            ], spacing: 8))
        }
        return sections
    }

    private func header(_ p: FleetPresentation) -> NSView {
        let online = p.machines.filter(\.online).count
        let sessions = p.machines.reduce(0) { $0 + $1.sessions }
        var summary = L10n.tr("%lld of %lld machines online", online, p.machines.count)
        if sessions > 0 { summary += " · " + Self.sessions(sessions) }
        var items: [NSView] = [ToolKit.label(summary, size: MacType.secondary, color: NativePanePalette.mutedText), ToolKit.spacer()]
        if onRefresh != nil {
            let button = ToolKit.button(p.refreshing ? "Refreshing…" : "Refresh") { [weak self] in self?.refreshClicked() }
            button.isEnabled = !p.refreshing
            items.append(button)
        }
        let row = ToolKit.hstack(items, spacing: DesignTokens.Space.small)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        return row
    }

    private static func sessions(_ count: Int) -> String {
        count == 1 ? L10n.tr("1 session") : L10n.tr("%lld sessions", count)
    }

    private func machineCard(_ machine: FleetPresentation.Machine, quotas: [FleetPresentation.Quota]) -> NSView {
        let status = !machine.online ? L10n.tr("Offline")
            : machine.sessions > 0 ? Self.sessions(machine.sessions) : L10n.tr("Online")
        let name = ToolKit.label(machine.name, weight: .semibold,
                                 color: machine.online ? NativePanePalette.text : NativePanePalette.mutedText)
        let head = ToolKit.hstack([
            ToolKit.Dot(machine.online ? SidebarInk.statePassed : SidebarInk.stateIdle),
            name,
            ToolKit.spacer(),
            ToolKit.label(status, size: MacType.secondary, color: NativePanePalette.mutedText),
        ], spacing: DesignTokens.Space.small)
        if let load = machine.load { head.toolTip = load }
        guard !quotas.isEmpty else { return ToolKit.card(head) }
        let divider = ToolKit.divider()
        let body = ToolKit.vstack([head, divider] + agentGroups(quotas), spacing: 20)
        body.setCustomSpacing(12, after: head)
        body.setCustomSpacing(16, after: divider)
        return ToolKit.card(body, insets: NSEdgeInsets(top: 12, left: 12, bottom: 14, right: 12))
    }

    private func agentGroups(_ quotas: [FleetPresentation.Quota]) -> [NSView] {
        var order: [String] = []
        var byAgent: [String: [FleetPresentation.Quota]] = [:]
        for quota in quotas {
            if byAgent[quota.agent] == nil { order.append(quota.agent) }
            byAgent[quota.agent, default: []].append(quota)
        }
        return order.map { agent in
            let items = byAgent[agent] ?? []
            var rows: [NSView] = []
            if !agent.isEmpty {
                var head: [NSView] = [ToolKit.label(agent, size: MacType.secondary, weight: .semibold), ToolKit.spacer()]
                if let note = items.first?.agentNote {
                    let label = ToolKit.label(note, size: MacType.caption, color: NativePanePalette.mutedText)
                    label.toolTip = note
                    head.append(label)
                }
                rows.append(ToolKit.hstack(head, spacing: DesignTokens.Space.small))
            }
            rows += items.compactMap(gauge)
            let group = ToolKit.vstack(rows, spacing: 12)
            if rows.count > 1 { group.setCustomSpacing(DesignTokens.Space.small, after: rows[0]) }
            return group
        }
    }

    private func gauge(_ quota: FleetPresentation.Quota) -> NSView? {
        guard let used = quota.used else { return nil }
        let color: NSColor = switch quota.level {
        case .normal: SidebarInk.accent
        case .near: SidebarInk.stateWaiting
        case .low: SidebarInk.stateFailed
        case .stale: SidebarInk.stateIdle
        }
        let percent = String(format: "%.0f%%", used)
        let text = switch quota.level {
        case .normal, .stale: L10n.tr("%@ used", percent)
        case .near: L10n.tr("%@ used · Near limit", percent)
        case .low: used >= 99.5 ? L10n.tr("Exhausted") : L10n.tr("%@ used · Almost exhausted", percent)
        }
        let font = MetricTypography.font(size: MacType.secondary)
        let title = ToolKit.label(quota.title, size: MacType.secondary)
        let value = ToolKit.label(text, color: quota.level == .normal || quota.level == .stale ? NativePanePalette.mutedText : color, font: font)
        value.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let head = ToolKit.hstack([title, ToolKit.spacer(), value], spacing: DesignTokens.Space.small)
        var parts: [NSView] = [head, ToolKit.Bar(fraction: used / 100, color: color)]
        if let detail = quota.detail {
            parts.append(ToolKit.label(detail, size: MacType.caption, color: NativePanePalette.mutedText))
        }
        let stack = ToolKit.vstack(parts, spacing: DesignTokens.Space.tight)
        stack.toolTip = quota.help.isEmpty ? nil : quota.help
        return stack
    }

    @objc private func refreshClicked() {
        onRefresh?()
    }
}
