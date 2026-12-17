import AppKit
import Combine
import TexoCore
import SwiftUI

/// Local tab presentation exists independently of a broker session. It never
/// enters the broker inventory, sync layout, or a session command route.
@MainActor
final class PendingSessionTab: ObservableObject, Identifiable {
    let id="creation:"+UUID().uuidString
    var requestID:String {String(id.dropFirst("creation:".count)).lowercased()}
    let createdAt = Date()
    let workspace: String
    let folder: String?
    let title: String
    let acceptsDraft: Bool
    let composer = AgentComposerViewModel()
    private let directNotifier = DirectNotifier()
    func observeDirectly(_ owner: AnyObject, _ handler: @escaping @MainActor () -> Void) { directNotifier.observe(owner, handler) }
    func removeDirectObserver(_ owner: AnyObject) { directNotifier.remove(owner) }
    @Published private(set) var status = L10n.tr("Preparing session") { didSet { directNotifier.notify() } }
    private(set) var hasFailed = false
    private(set) var closed = false
    var cancelPreparation: (() -> Void)?

    init(workspace: String, folder: String?, title: String, acceptsDraft: Bool) {
        self.workspace = workspace; self.folder = folder
        self.title = title; self.acceptsDraft = acceptsDraft
    }
    func preparingIsolation() { status = L10n.tr("Preparing isolated workspace…") }
    func preparingSession() { status = L10n.tr("Preparing session") }
    func failed(message: String? = nil) {
        hasFailed = true
        status = message ?? L10n.tr("Creation isn't finished; check the workspace state. The draft is kept.")
    }
    func cancelled() { hasFailed = true; status = L10n.tr("Creation cancelled; draft kept") }
    func close() { closed = true; cancelPreparation?(); cancelPreparation = nil }
}

struct PendingSessionRow: View {
    let title: String
    let selected: Bool
    let depth: Int
    let select: () -> Void
    let close: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Button(action: select) {
                HStack(spacing: 8) {
                    Image(systemName: "square.dashed")
                    Text(title).lineLimit(1)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            NativeControlMount(make: { PendingTabCloseButton(frame: .zero) }) { $0.closeTab = close }
        }
        .padding(.leading, CGFloat(DesignTokens.Space.treeIndent) + CGFloat(depth) * SidebarRowMetrics.indent).padding(.trailing, DesignTokens.Space.treeIndent).frame(height: 31)
        .background(selected ? AppTheme.surfaceSelected : Color.clear)
    }
}

@MainActor
final class PendingSessionPaneNSView: NativeSurfaceView, NSTextViewDelegate {
    private var tab: PendingSessionTab
    private let titleLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.list, weight: .semibold), color: NativePanePalette.text, lines: 1)
    private let divider = NativeSurfaceView(frame: .zero)
    private let statusLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.caption), color: NSColor(AppTheme.mutedText), lines: 1)
    private var draftScroll: NSScrollView?
    private var draftTextView: NSTextView?
    private var suppressTextCallback = false

    init(tab: PendingSessionTab) {
        self.tab = tab
        super.init(frame: .zero)
        fillColor = NSColor(AppTheme.canvas)
        divider.fillColor = NSColor(AppTheme.hairline)
        addSubview(titleLabel)
        addSubview(divider)
        addSubview(statusLabel)
        configureForTab()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func rebind(tab nextTab: PendingSessionTab) {
        guard tab !== nextTab else { return }
        tab.removeDirectObserver(self)
        tab.composer.removeDirectObserver(self)
        tab = nextTab
        configureForTab()
    }

    private func configureForTab() {
        tab.removeDirectObserver(self)
        tab.composer.removeDirectObserver(self)
        titleLabel.stringValue = tab.title
        statusLabel.stringValue = tab.status

        if tab.acceptsDraft {
            if draftScroll == nil {
                let scroll = NSTextView.scrollableTextView()
                scroll.drawsBackground = false
                scroll.borderType = .noBorder
                scroll.hasVerticalScroller = true
                scroll.autohidesScrollers = true
                scroll.setAccessibilityLabel(L10n.tr("Message draft; send once the session is ready"))
                if let tv = scroll.documentView as? NSTextView {
                    tv.drawsBackground = false
                    tv.isRichText = false
                    tv.allowsUndo = true
                    tv.font = .systemFont(ofSize: MacType.body)
                    tv.textColor = NativePanePalette.text
                    tv.insertionPointColor = NativePanePalette.accent
                    tv.setAccessibilityLabel(L10n.tr("Message draft; send once the session is ready"))
                    tv.delegate = self
                    draftTextView = tv
                }
                addSubview(scroll)
                draftScroll = scroll
            }
            syncDraftText(tab.composer.draft)
            tab.composer.observeDirectly(self) { [weak self] in
                guard let self else { return }
                self.syncDraftText(self.tab.composer.draft)
            }
        } else {
            draftScroll?.removeFromSuperview()
            draftScroll = nil
            draftTextView = nil
        }

        tab.observeDirectly(self) { [weak self] in
            guard let self else { return }
            self.statusLabel.stringValue = self.tab.status
            self.needsLayout = true
        }

        needsLayout = true
    }

    private func syncDraftText(_ draft: String) {
        guard let tv = draftTextView, !tv.hasMarkedText(), tv.string != draft else { return }
        suppressTextCallback = true
        tv.string = draft
        suppressTextCallback = false
        needsLayout = true
    }

    func textDidChange(_ notification: Notification) {
        guard !suppressTextCallback, let tv = draftTextView, !tv.hasMarkedText() else { return }
        if tab.composer.draft != tv.string {
            tab.composer.draft = tv.string
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        titleLabel.sizeToFit()
        let titleH = ceil(titleLabel.frame.height)
        titleLabel.frame = NSRect(x: 16, y: 16, width: max(1, w - 32), height: titleH)
        let dividerY = 32 + titleH
        divider.frame = NSRect(x: 0, y: dividerY, width: w, height: 1)

        statusLabel.sizeToFit()
        let statusH = ceil(statusLabel.frame.height)
        let statusY = max(dividerY + 12, h - 12 - statusH)
        statusLabel.frame = NSRect(x: 12, y: statusY, width: max(1, w - 24), height: statusH)

        if let scroll = draftScroll {
            var desiredH: CGFloat = 80
            if let tv = draftTextView, let lm = tv.layoutManager, let tc = tv.textContainer {
                tc.containerSize = NSSize(width: max(40, w - 24), height: CGFloat.greatestFiniteMagnitude)
                lm.ensureLayout(for: tc)
                desiredH = min(160, max(80, ceil(lm.usedRect(for: tc).height) + 12))
            }
            let draftBottom = statusY - 12
            let draftY = max(dividerY + 13, draftBottom - desiredH)
            scroll.frame = NSRect(x: 12, y: draftY, width: max(1, w - 24), height: max(0, draftBottom - draftY))
        }
    }
}

@MainActor
private final class PendingTabCloseButton: NSButton {
    var closeTab: (() -> Void)?
    override var intrinsicContentSize: NSSize {
        NSSize(width: DesignTokens.minimumTarget, height: DesignTokens.minimumTarget)
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        title = ""
        isBordered = false
        image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: DesignTokens.TypeScale.footnote, weight: .regular))
        imagePosition = .imageOnly
        toolTip = "Close Pending Tab"
        setAccessibilityLabel(L10n.tr("Close Pending Tab"))
        setContentHuggingPriority(.required, for: .horizontal)
        target = self
        action = #selector(closePending)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func closePending() { closeTab?() }
}
