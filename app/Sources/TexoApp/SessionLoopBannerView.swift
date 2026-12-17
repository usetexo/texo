import AppKit
import TexoCore

enum SessionLoopBannerMetrics {
    static let height: CGFloat = 30
}

/// Compact non-blocking status and control strip for a session bound to a `reuse_loop` schedule.
@MainActor
final class SessionLoopBannerNSView: NativeSurfaceView {
    private static let dotSize: CGFloat = 7
    private let statusDot = NativeSurfaceView(frame: .zero)
    private let summaryLabel = NSTextField(labelWithString: "")
    private let runButton = NSButton(title: L10n.tr("Run Now"), target: nil, action: nil)
    private let toggleButton = NSButton(title: L10n.tr("Pause"), target: nil, action: nil)
    private let settingsButton = NSButton(title: L10n.tr("Settings"), target: nil, action: nil)

    private var task: ScheduledTaskRow?
    private weak var model: WorkspaceModel?
    private weak var windowState: WindowState?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        fillColor = NSColor(AppTheme.surface)

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = Self.dotSize / 2

        summaryLabel.font = .systemFont(ofSize: DesignTokens.TypeScale.secondary, weight: .medium)
        summaryLabel.textColor = NSColor(AppTheme.text)
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.maximumNumberOfLines = 1
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for button in [runButton, toggleButton, settingsButton] {
            button.bezelStyle = .accessoryBarAction
            button.controlSize = .small
            button.font = .systemFont(ofSize: DesignTokens.TypeScale.caption, weight: .medium)
            button.target = self
        }
        runButton.action = #selector(runNowClicked)
        toggleButton.action = #selector(toggleClicked)
        settingsButton.action = #selector(settingsClicked)

        addSubview(statusDot)
        addSubview(summaryLabel)
        addSubview(runButton)
        addSubview(toggleButton)
        addSubview(settingsButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(task: ScheduledTaskRow, model: WorkspaceModel, windowState: WindowState?) {
        self.model = model
        self.windowState = windowState
        guard self.task != task else { return }
        self.task = task

        let dotColor: NSColor
        if !task.enabled {
            dotColor = NSColor.secondaryLabelColor
        } else {
            switch task.loopState {
            case .needs_attention, .quota_paused:
                dotColor = SidebarInk.stateWaiting
            case .error:
                dotColor = SidebarInk.stateFailed
            case .running, .watching, nil:
                dotColor = SidebarInk.stateBusy
            }
        }
        statusDot.fillColor = dotColor

        var parts: [String] = []
        if !task.enabled {
            parts.append("Loop paused")
        } else if let state = task.loopState {
            parts.append(state.label)
        } else {
            parts.append("Looping")
        }
        parts.append(task.schedule)
        if task.enabled && task.next != "—" {
            parts.append(L10n.tr("Next: %@", task.next))
        }
        if !task.loopSummary.isEmpty {
            parts.append(task.loopSummary)
        }
        summaryLabel.stringValue = parts.joined(separator: " · ")
        summaryLabel.toolTip = task.title + "\n" + task.prompt

        toggleButton.title = task.enabled ? "Pause" : "Restore"
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        let padX = DesignTokens.Space.treeIndent
        let gap = DesignTokens.Space.tight

        settingsButton.sizeToFit()
        toggleButton.sizeToFit()
        runButton.sizeToFit()

        var rightX = w - padX
        for button in [settingsButton, toggleButton, runButton] {
            let bw = ceil(button.frame.width)
            let bh = DesignTokens.minimumTarget
            rightX -= bw
            button.frame = NSRect(x: rightX, y: floor((h - bh) * 0.5), width: bw, height: bh)
            rightX -= gap
        }

        let dotSize = Self.dotSize
        statusDot.frame = NSRect(x: padX, y: floor((h - dotSize) * 0.5), width: dotSize, height: dotSize)

        let labelX = padX + dotSize + 8
        let labelW = max(0, rightX - labelX)
        let lh: CGFloat = 16
        summaryLabel.frame = NSRect(x: labelX, y: floor((h - lh) * 0.5), width: labelW, height: lh)
    }

    @objc private func runNowClicked() {
        guard let task, let model else { return }
        Task { await model.scheduledTasksPresentation.run(task.id) }
    }

    @objc private func toggleClicked() {
        guard let task, let model else { return }
        Task { await model.scheduledTasksPresentation.setEnabled(task, !task.enabled) }
    }

    @objc private func settingsClicked() {
        guard let model else { return }
        model.openScheduledTasks(from: windowState)
    }
}
