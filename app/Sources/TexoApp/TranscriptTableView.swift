import SwiftUI
import AppKit
import TexoCore
import os

/// Data and presentation identity are committed together by the native list.
/// Pure AppKit rows never own a scroll view or write its content offset.
struct TranscriptListEntry: Equatable, Identifiable {
    enum ID: Hashable { case top, history, empty, message(UInt64), tail }
    enum Content: Equatable {
        case top, empty
        case history(loading: Bool, error: String?)
        case message(TranscriptRowSnapshot)
        case tail(live: Bool, activity: String, started: Date?)
    }
    let id: ID
    let content: Content

    var estimatedHeight: CGFloat {
        switch content {
        case .top: 16
        case .history: 38
        case .empty: 112
        case .message(let snapshot):
            Self.estimateMessageHeight(snapshot)
        case .tail(let live, _, _): live ? 53 : 13
        }
    }

    private static func estimateMessageHeight(_ snapshot: TranscriptRowSnapshot) -> CGFloat {
        switch snapshot.kind {
        case .tools(let group):
            return (!group.expanded && !group.active) ? 42 : 120
        case .reasoning(let think):
            return think.expanded ? max(80, estimateTextHeight(think.text, charsPerLine: 98, linePitch: 19, base: 36)) : 29
        case .user(let message):
            var h = max(80, estimateTextHeight(message.text, charsPerLine: 76, linePitch: 21, base: 40))
            if !message.images.isEmpty { h += 136 }
            if !message.files.isEmpty { h += CGFloat(message.files.count) * 66 }
            return h
        case .assistant(let message):
            return max(80, estimateTextHeight(message.text, charsPerLine: 98, linePitch: 21.5, base: 16))
        case .notice(let text), .error(let text):
            return max(56, estimateTextHeight(text, charsPerLine: 96, linePitch: 20, base: 28))
        case .notification:
            return 64
        case .browserActivity:
            return 28
        case .teamMessage(let team):
            return max(80, estimateTextHeight(team.body, charsPerLine: 92, linePitch: 20, base: 36))
        case .plan:
            return 96
        case .subtasks:
            return 84
        }
    }

    private static func estimateTextHeight(_ text: String, charsPerLine: Int, linePitch: CGFloat, base: CGFloat) -> CGFloat {
        let utf8 = text.utf8
        let totalBytes = utf8.count
        guard totalBytes > 0 else { return base }
        let sampleLimit = 4096
        var lines = 1
        var col = 0
        var sampled = 0
        for byte in utf8 {
            if sampled >= sampleLimit { break }
            sampled += 1
            if byte == 0x0A {
                lines += 1
                col = 0
            } else if (byte & 0xC0) != 0x80 {
                col += byte < 0x80 ? 1 : 2
                if col >= charsPerLine {
                    lines += 1
                    col = 0
                }
            }
        }
        if totalBytes > sampled, sampled > 0 {
            let scale = CGFloat(totalBytes) / CGFloat(sampled)
            lines = max(lines, Int((CGFloat(lines) * scale).rounded(.up)))
        }
        return ceil(base + CGFloat(lines) * linePitch)
    }
}

struct TranscriptProseStyle: Equatable {
    let prose: AgentProseStyle
    let columnWidth: CGFloat
    let margin: CGFloat
    let inset: CGFloat
    let gap: CGFloat
    var userBubble: TranscriptUserBubbleStyle? = nil
}

@MainActor
final class TranscriptMemoryPressureMonitor {
    static let shared = TranscriptMemoryPressureMonitor()
    private let coordinators = NSHashTable<TranscriptTableCoordinator>.weakObjects()
    private var source: DispatchSourceMemoryPressure?

    private init() {
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        src.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.purgeNow()
            }
        }
        src.resume()
        source = src
    }

    func register(_ coordinator: TranscriptTableCoordinator) {
        coordinators.add(coordinator)
    }

    func purgeNow() {
        AgentMarkdown.purgeCaches()
        AgentProse.purgeCaches()
        AgentTextMeasure.purgeCaches()
        NativePlainTextMeasure.purgeCache()
        NativePanePalette.purgeCaches()
        for coordinator in coordinators.allObjects {
            coordinator.shedMemoryPressure()
        }
    }
}

final class TranscriptTableScrollView: NSScrollView {
    weak var transcript: TranscriptTableCoordinator?
    var windowChanged: (() -> Void)?
    var viewportChanged: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowChanged?()
    }

    override func tile() {
        super.tile()
        viewportChanged?()
    }
}

/// The coordinator supplies cached integral heights. Custom row geometry opts
/// this table out of AppKit's additional variable-height extrapolation (see the
/// macOS 13 AppKit release notes), while keeping native responsive scrolling.
private final class TranscriptNativeTableView: NSTableView {
    weak var coordinator: TranscriptTableCoordinator?
    override var isOpaque: Bool { backgroundColor.alphaComponent >= 1 }
    override func rect(ofRow row: Int) -> NSRect { super.rect(ofRow: row).integral }

    override func prepareContent(in rect: NSRect) {
        super.prepareContent(in: expandedPreparedRect(from: rect))
    }

    private func expandedPreparedRect(from rect: NSRect) -> NSRect {
        guard let coordinator, coordinator.cachePaneVisible,
              window != nil, !isHiddenOrHasHiddenAncestor else {
            return rect
        }
        let total = numberOfRows
        guard total > 0, bounds.height > 0 else { return rect }
        let clamped = rect.intersection(bounds)
        guard !clamped.isEmpty else { return rect }
        let visible = rows(in: clamped)
        guard visible.location != NSNotFound, visible.length > 0 else { return rect }
        let clipHeight = max(1, enclosingScrollView?.contentView.bounds.height ?? clamped.height)
        let activelyScrolling = AgentProseTextView.isActivelyScrolling
        let overdraw = min(2400, max(600, clipHeight * 4.0))
        let coldOverdraw = activelyScrolling ? 0 : min(360, max(160, clipHeight * 0.5))
        let maxHeight = max(clamped.height, coordinator.cachedContentHeightBudget * 0.65)
        let maxMounted = max(visible.length, 36)
        let minLimitY = max(bounds.minY, clamped.minY - overdraw)
        let maxLimitY = min(bounds.maxY, clamped.maxY + overdraw)
        let coldMinLimitY = max(bounds.minY, clamped.minY - coldOverdraw)
        let coldMaxLimitY = min(bounds.maxY, clamped.maxY + coldOverdraw)
        var low = visible.location
        var high = min(total - 1, NSMaxRange(visible) - 1)
        var topY = self.rect(ofRow: low).minY
        var bottomY = self.rect(ofRow: high).maxY
        var mounted = high - low + 1
        var coldUsed = 0
        let coldLimit = activelyScrolling ? 0 : 4
        var stepUp = true
        var stepDown = true
        while mounted < maxMounted && (bottomY - topY) < maxHeight && (stepUp || stepDown) {
            if stepUp {
                let candidate = low - 1
                if candidate >= 0 {
                    let warm = coordinator.isPureNativeCachedAndMeasured(row: candidate)
                    let cold = !warm && coldUsed < coldLimit && coordinator.isPureNativeColdPredicted(row: candidate)
                    if warm || cold {
                        let r = self.rect(ofRow: candidate)
                        let limitY = warm ? minLimitY : coldMinLimitY
                        if r.maxY >= limitY, (bottomY - r.minY) <= maxHeight {
                            low = candidate
                            topY = r.minY
                            mounted += 1
                            if cold { coldUsed += 1 }
                        } else {
                            stepUp = false
                        }
                    } else {
                        stepUp = false
                    }
                } else {
                    stepUp = false
                }
            }
            if mounted < maxMounted, (bottomY - topY) < maxHeight, stepDown {
                let candidate = high + 1
                if candidate < total {
                    let warm = coordinator.isPureNativeCachedAndMeasured(row: candidate)
                    let cold = !warm && coldUsed < coldLimit && coordinator.isPureNativeColdPredicted(row: candidate)
                    if warm || cold {
                        let r = self.rect(ofRow: candidate)
                        let limitY = warm ? maxLimitY : coldMaxLimitY
                        if r.minY <= limitY, (r.maxY - topY) <= maxHeight {
                            high = candidate
                            bottomY = r.maxY
                            mounted += 1
                            if cold { coldUsed += 1 }
                        } else {
                            stepDown = false
                        }
                    } else {
                        stepDown = false
                    }
                } else {
                    stepDown = false
                }
            }
        }
        return clamped.union(NSRect(x: clamped.minX, y: topY,
                                    width: clamped.width,
                                    height: max(clamped.height, bottomY - topY)))
            .intersection(bounds)
    }
}

private final class TranscriptTailView: NSView {
    private static let horizontalPad: CGFloat = 2
    private static let slotSize: CGFloat = 24
    private static let spacing: CGFloat = 6
    @MainActor private static let measurementField = makeLabelField()

    private let ring = BusyRingLayerView()
    private let labelField = makeLabelField()
    private var baseLabel = ""
    private var started: Date?
    private var lastSeconds: Int?
    private var textFont = NSFont.systemFont(ofSize: MacType.body)
    private var digitFont = NSFont.monospacedDigitSystemFont(ofSize: MacType.body, weight: .regular)
    private var textColor = NSColor(AppTheme.mutedText)
    private var timer: Timer?

    override var isFlipped: Bool { true }

    private static func makeLabelField() -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.isEditable = false
        field.isSelectable = false
        field.drawsBackground = false
        field.isBezeled = false
        field.usesSingleLineMode = false
        field.lineBreakMode = .byWordWrapping
        field.maximumNumberOfLines = 0
        if let cell = field.cell as? NSTextFieldCell {
            cell.wraps = true
            cell.isScrollable = false
        }
        return field
    }

    private static func textFonts(for style: TranscriptProseStyle) -> (text: NSFont, digit: NSFont) {
        let bodySize = style.prose.bodySize
        let text = style.prose.typeface.nsFont(size: bodySize)
        let digit = style.prose.typeface == .system
            ? NSFont.monospacedDigitSystemFont(ofSize: bodySize, weight: .regular)
            : text
        return (text, digit)
    }

    private static func applyText(_ field: NSTextField, baseLabel: String, seconds: Int?,
                                  textFont: NSFont, digitFont: NSFont, textColor: NSColor) {
        if let seconds {
            let suffix = L10n.tr(" · Elapsed %d:%02d", seconds / 60, seconds % 60)
            let attributed = NSMutableAttributedString(string: baseLabel, attributes: [
                .font: textFont,
                .foregroundColor: textColor,
            ])
            attributed.append(NSAttributedString(string: suffix, attributes: [
                .font: digitFont,
                .foregroundColor: textColor,
            ]))
            field.attributedStringValue = attributed
        } else {
            field.font = textFont
            field.textColor = textColor
            field.stringValue = baseLabel
        }
    }

    static func rowCellHeight(rowHeight: CGFloat, style: TranscriptProseStyle) -> CGFloat {
        max(1, ceil(rowHeight + style.gap + 13))
    }

    static func cellHeight(live: Bool, label: String, started: Date?, width: CGFloat, style: TranscriptProseStyle) -> CGFloat {
        guard live else { return 13 }
        let column = max(1, min(style.columnWidth, width - 2 * style.margin))
        let textX = horizontalPad + slotSize + spacing
        let labelWidth = max(1, column - textX - horizontalPad)
        let fonts = textFonts(for: style)
        let seconds = started.map { max(0, Int(Date().timeIntervalSince($0))) }
        applyText(measurementField, baseLabel: label, seconds: seconds,
                  textFont: fonts.text, digitFont: fonts.digit,
                  textColor: NSColor(AgentPaneStyle.current.muted))
        let labelHeight = ceil(measurementField.sizeThatFits(NSSize(width: labelWidth, height: .greatestFiniteMagnitude)).height)
        return rowCellHeight(rowHeight: max(slotSize, labelHeight), style: style)
    }

    init() {
        super.init(frame: .zero)
        addSubview(ring)
        addSubview(labelField)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(label: String, started: Date?, width: CGFloat, style: TranscriptProseStyle) -> CGFloat {
        let fonts = Self.textFonts(for: style)
        self.textFont = fonts.text
        self.digitFont = fonts.digit
        self.textColor = NSColor(AppTheme.stateBusy)
        self.baseLabel = label
        self.started = started
        self.lastSeconds = nil
        ring.configure(color: self.textColor.withAlphaComponent(0.75),
                       spinning: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        updateDisplayedText(force: true)

        let textX = Self.horizontalPad + Self.slotSize + Self.spacing
        let labelWidth = max(1, width - textX - Self.horizontalPad)
        let labelHeight = ceil(labelField.sizeThatFits(NSSize(width: labelWidth, height: .greatestFiniteMagnitude)).height)
        let rowHeight = max(Self.slotSize, labelHeight)
        ring.frame = NSRect(x: Self.horizontalPad + (Self.slotSize - 16) / 2,
                            y: floor((rowHeight - 16) / 2),
                            width: 16, height: 16)
        labelField.frame = NSRect(x: textX,
                                  y: floor((rowHeight - labelHeight) / 2),
                                  width: labelWidth, height: labelHeight)
        syncTimer()
        return rowHeight
    }

    func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncTimer()
        if window != nil { tick() }
    }

    override func removeFromSuperview() {
        stopTimer()
        super.removeFromSuperview()
    }

    private func syncTimer() {
        guard started != nil, window != nil else {
            stopTimer()
            return
        }
        guard timer == nil else { return }
        let scheduled = Timer(timeInterval: 1.0, repeats: true) { [weak self] timer in
            let alive = MainActor.assumeIsolated {
                guard let self else { return false }
                self.tick()
                return true
            }
            if !alive { timer.invalidate() }
        }
        RunLoop.main.add(scheduled, forMode: .common)
        timer = scheduled
    }

    private func tick() {
        guard started != nil, window != nil, !isHiddenOrHasHiddenAncestor else { return }
        updateDisplayedText(force: false)
    }

    private func updateDisplayedText(force: Bool) {
        let seconds = started.map { max(0, Int(Date().timeIntervalSince($0))) }
        if !force, seconds == lastSeconds { return }
        lastSeconds = seconds
        Self.applyText(labelField, baseLabel: baseLabel, seconds: seconds,
                       textFont: textFont, digitFont: digitFont, textColor: textColor)
    }
}

/// Width-independent, immutable render data only. An edit replaces the previous
/// revision in the same slot. No views, callbacks or interaction state survive here.
@MainActor
final class TranscriptBodyCache {
    enum Body {
        case prose(AgentProse.Built)
        case mixed([NativeMarkdownSegment])

        static func build(_ source: String, style: AgentProseStyle) -> Body {
            let segments = NativeMarkdownSegment.buildSegments(from: AgentMarkdown.parse(source), style: style)
            if segments.count == 1, case .prose(let built) = segments[0] { return .prose(built) }
            return .mixed(segments)
        }
    }

    private struct Slot {
        let id: UInt64
        let source: String
        let style: AgentProseStyle
        let dark: Bool
        let body: Body
    }

    // A prime avoids systematic collisions between alternating user/agent IDs.
    // Limit both slot count and source bytes. Long answers keep the row-local cache.
    private var slots: [UInt64: Slot] = [:]
    private static let capacity: UInt64 = 127
    private(set) var hits = 0
    var count: Int { slots.count }

    func resolve(_ id: UInt64, source: String, style: AgentProseStyle, dark: Bool) -> Body {
        let key = id % Self.capacity
        if let slot = slots[key], slot.id == id, slot.dark == dark, slot.style == style,
           slot.source.utf8.elementsEqual(source.utf8) {
            hits += 1
            return slot.body
        }
        let body = Body.build(source, style: style)
        if source.utf8.count <= 4096 {
            slots[key] = Slot(id: id, source: source, style: style, dark: dark, body: body)
        } else if slots[key]?.id == id {
            slots.removeValue(forKey: key)
        }
        return body
    }

    func removeAll() { slots.removeAll(keepingCapacity: false) }
}

/// 100% Pure AppKit transcript row container (zero NSHostingView, zero SwiftUI).
@MainActor
private final class TranscriptTableRowContent: NSView {
    var entry: TranscriptListEntry?
    var measuredWidth: CGFloat = 0
    var sizeChanged: (() -> Void)?
    var lastUse: UInt64 = 0

    private var reportedHeight: CGFloat?
    private var isDark: Bool?
    private var isEnabledState: Bool = true
    private var proseStyle: TranscriptProseStyle?
    private var callbacks = TranscriptRowCallbacks()
    private weak var componentPool: NativeMarkdownComponentPool?

    fileprivate static let nativeUsers = ProcessInfo.processInfo.environment["TEXO_TRANSCRIPT_NATIVE_USER"] != "0"

    private var activeSubview: NSView?
    private var activeSubviewFrame: NSRect = .zero

    private var userBubble: TranscriptUserBubble?
    private var richUserView: TranscriptUserRichRowView?
    private var prose: AgentProseTextView?
    private var markdownContainer: NativeMarkdownContainerView?
    private var toolHeader: TranscriptCollapsedToolHeader?
    private var toolGroupView: TranscriptToolGroupView?
    private var reasoningHeader: TranscriptCollapsedReasoningHeader?
    private var expandedReasoningView: TranscriptExpandedReasoningView?
    private var historyRowView: TranscriptHistoryRowView?
    private var emptyRowView: TranscriptEmptyRowView?
    private var noticeRowView: TranscriptNoticeRowView?
    private var errorBannerView: TranscriptErrorBannerView?
    private var notificationCardView: TranscriptNotificationCardView?
    private var teamMessageCardView: TranscriptTeamMessageCardView?
    private var browserActivityRowView: TranscriptBrowserActivityRowView?
    private var planCardView: TranscriptTaskPlanCardView?
    private var subtasksCardView: TranscriptSubtasksCardView?
    private var tailView: TranscriptTailView?

    private var proseCache: (source: String, style: AgentProseStyle, isDark: Bool,
                             body: TranscriptBodyCache.Body)?
    private var pendingSelection: (prefix: String, range: NSRange, affinity: NSSelectionAffinity, focused: Bool)?

    var usesNativeProse: Bool { prose?.superview === self || markdownContainer?.superview === self }
    var usesNativeUserBubble: Bool { userBubble?.superview === self }
    var usesHosting: Bool { false }
    var hasWarmProse: Bool { prose != nil || markdownContainer != nil }
    var hasWarmUserBubble: Bool { userBubble != nil || richUserView != nil }
    var hasWarmToolHeader: Bool { toolHeader != nil || toolGroupView != nil }
    var hasWarmReasoningHeader: Bool { reasoningHeader != nil || expandedReasoningView != nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        if let activeSubview, activeSubview.superview === self {
            let target = activeSubview === userBubble ? bounds : activeSubviewFrame
            if activeSubview.frame != target {
                activeSubview.frame = target
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { restoreSelection(in: prose ?? markdownContainer) }
    }

    private func mountOnly(_ target: NSView?, frame: NSRect) {
        if activeSubview !== target {
            if activeSubview === tailView { tailView?.stopTimer() }
            for sub in subviews where sub !== target {
                sub.removeFromSuperview()
            }
        }
        activeSubview = target
        activeSubviewFrame = frame
        if let target {
            if target.frame != frame { target.frame = frame }
            if target.superview !== self { addSubview(target) }
        }
    }

    func resetForPool() {
        entry = nil
        measuredWidth = 0
        sizeChanged = nil
        lastUse = 0
        reportedHeight = nil
        isDark = nil
        proseStyle = nil
        proseCache = nil
        pendingSelection = nil
        tailView?.stopTimer()
        markdownContainer?.reset()
        richUserView?.reset()
        toolGroupView?.reset()
        teamMessageCardView?.reset()
        subtasksCardView?.reset()
        for sub in subviews {
            sub.removeFromSuperview()
        }
        activeSubview = nil
        activeSubviewFrame = .zero
    }

    private func firstProse(in view: NSView) -> AgentProseTextView? {
        if let text = view as? AgentProseTextView { return text }
        return view.subviews.lazy.compactMap { self.firstProse(in: $0) }.first
    }

    private func rememberSelection(in view: NSView?) {
        guard let view, let text = firstProse(in: view) else { return }
        let range = text.selectedRange()
        let focused = text.window?.firstResponder === text
        guard (range.length > 0 || focused), range.location != NSNotFound,
              range.location <= text.built.text.length, range.length <= text.built.text.length - range.location else { return }
        pendingSelection = ((text.built.text.string as NSString).substring(to: NSMaxRange(range)),
                            range, text.selectionAffinity, focused)
    }

    private func restoreSelection(in view: NSView?) {
        guard let selection = pendingSelection else { return }
        guard let view, let text = firstProse(in: view), text.window != nil else { return }
        pendingSelection = nil
        guard NSMaxRange(selection.range) <= text.built.text.length,
              (text.built.text.string as NSString).substring(to: NSMaxRange(selection.range)) == selection.prefix else { return }
        if selection.focused { text.window?.makeFirstResponder(text) }
        text.setSelectedRange(selection.range, affinity: selection.affinity, stillSelecting: false)
    }

    private func notifyHeight(_ height: CGFloat) {
        let clamped = max(1, ceil(height))
        if reportedHeight != clamped {
            reportedHeight = clamped
            sizeChanged?()
        }
    }

    private func handleDynamicIntrinsicHeightChange() {
        guard let entry, let proseStyle, let isDark else { return }
        _ = configure(
            entry,
            width: measuredWidth,
            isDark: isDark,
            isEnabled: isEnabledState,
            proseStyle: proseStyle,
            pool: componentPool ?? NativeMarkdownComponentPool(),
            callbacks: callbacks,
            force: true
        )
    }

    static func hasToolImages(_ group: TranscriptRowSnapshot.ToolGroup) -> Bool {
        group.entries.contains { entry in
            guard case .call(let call) = entry else { return false }
            return (call.images ?? []).contains { $0.markdownImage != nil }
        }
    }

    @discardableResult
    func configure(
        _ entry: TranscriptListEntry,
        width: CGFloat,
        isDark: Bool,
        isEnabled: Bool,
        proseStyle: TranscriptProseStyle,
        pool: NativeMarkdownComponentPool,
        callbacks: TranscriptRowCallbacks,
        force: Bool = false
    ) -> Bool {
        self.callbacks = callbacks
        self.componentPool = pool
        guard force || self.entry != entry || measuredWidth != width || self.isDark != isDark
                || self.isEnabledState != isEnabled || self.proseStyle != proseStyle else {
            return false
        }
        let sameIdentity = self.entry?.id == entry.id
        if !sameIdentity || measuredWidth != width { reportedHeight = nil }
        if !sameIdentity { pendingSelection = nil }

        self.entry = entry
        self.measuredWidth = width
        self.isDark = isDark
        self.isEnabledState = isEnabled
        self.proseStyle = proseStyle

        let column = max(1, min(proseStyle.columnWidth, width - 2 * proseStyle.margin))
        let columnX = max(0, floor((width - column) * 0.5))

        switch entry.content {
        case .top:
            proseCache = nil
            mountOnly(nil, frame: .zero)
            notifyHeight(16)
            return true

        case .tail(let live, let activity, let started):
            proseCache = nil
            if live {
                let tail = tailView ?? TranscriptTailView()
                tailView = tail
                let rowHeight = tail.configure(label: activity, started: started, width: column, style: proseStyle)
                mountOnly(tail, frame: NSRect(x: columnX, y: 0, width: column, height: rowHeight))
                notifyHeight(TranscriptTailView.rowCellHeight(rowHeight: rowHeight, style: proseStyle))
            } else {
                mountOnly(nil, frame: .zero)
                notifyHeight(13)
            }
            return true

        case .history(let loading, let error):
            proseCache = nil
            let view = historyRowView ?? TranscriptHistoryRowView(frame: .zero)
            historyRowView = view
            let rowH = view.configure(loading: loading, error: error, enabled: isEnabled, style: proseStyle, width: column) {
                callbacks.loadEarlier()
            }
            mountOnly(view, frame: NSRect(x: columnX, y: 0, width: column, height: rowH))
            notifyHeight(rowH + proseStyle.gap)
            return true

        case .empty:
            proseCache = nil
            let view = emptyRowView ?? TranscriptEmptyRowView(frame: .zero)
            emptyRowView = view
            let rowH = view.configure(style: proseStyle, width: column)
            mountOnly(view, frame: NSRect(x: columnX, y: 0, width: column, height: rowH))
            notifyHeight(rowH + proseStyle.gap)
            return true

        case .message(let row):
            switch row.kind {
            case .user(let message):
                proseCache = nil
                if Self.nativeUsers, proseStyle.prose.typeface == .system, let style = proseStyle.userBubble,
                   !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   message.images.isEmpty, message.files.isEmpty, message.deliveryStatus == nil {
                    let bubble = userBubble ?? TranscriptUserBubble(frame: .zero)
                    userBubble = bubble
                    let height = bubble.configure(text: message.text, width: width, style: style, preserveSelection: sameIdentity)
                    mountOnly(bubble, frame: NSRect(x: 0, y: 0, width: width, height: height))
                    notifyHeight(height)
                    return true
                }
                let rich = richUserView ?? TranscriptUserRichRowView(frame: .zero)
                richUserView = rich
                let rowH = rich.configure(message: message, style: proseStyle, callbacks: callbacks, width: column)
                mountOnly(rich, frame: NSRect(x: columnX, y: 0, width: column, height: rowH))
                notifyHeight(rowH + proseStyle.gap)
                return true

            case .tools(let group):
                proseCache = nil
                if !group.expanded, !group.active, !Self.hasToolImages(group) {
                    let header = toolHeader ?? TranscriptCollapsedToolHeader()
                    toolHeader = header
                    header.identifier = .init("agent-tool-group-\(group.key)")
                    let toggleGroup = callbacks.toggleGroup
                    let groupKey = group.key
                    let height = header.configure(headline: group.headline, hasCommand: group.hasCommand, failed: group.failed, style: proseStyle) {
                        toggleGroup(groupKey)
                    }
                    if column >= header.minimumWidth {
                        mountOnly(header, frame: NSRect(x: columnX, y: 0, width: column, height: height))
                        notifyHeight(height + proseStyle.gap)
                        return true
                    }
                }
                let groupView = toolGroupView ?? TranscriptToolGroupView(frame: .zero)
                toolGroupView = groupView
                groupView.onIntrinsicHeightChanged = { [weak self] in
                    self?.handleDynamicIntrinsicHeightChange()
                }
                let rowH = groupView.configure(group: group, style: proseStyle, callbacks: callbacks, width: column)
                mountOnly(groupView, frame: NSRect(x: columnX, y: 0, width: column, height: rowH))
                notifyHeight(rowH + proseStyle.gap)
                return true

            case .reasoning(let think):
                proseCache = nil
                if !think.expanded {
                    let header = reasoningHeader ?? TranscriptCollapsedReasoningHeader()
                    reasoningHeader = header
                    header.identifier = .init("agent-reasoning-\(row.id)")
                    let rowID = row.id
                    let toggleReasoning = callbacks.toggleReasoning
                    let height = header.configure(style: proseStyle) {
                        toggleReasoning(rowID)
                    }
                    mountOnly(header, frame: NSRect(x: columnX, y: 0, width: column, height: height))
                    notifyHeight(height + proseStyle.gap)
                    return true
                } else {
                    let view = expandedReasoningView ?? TranscriptExpandedReasoningView(frame: .zero)
                    expandedReasoningView = view
                    let rowID = row.id
                    let toggleReasoning = callbacks.toggleReasoning
                    let rowH = view.configure(text: think.text, style: proseStyle, width: column) {
                        toggleReasoning(rowID)
                    }
                    mountOnly(view, frame: NSRect(x: columnX, y: 0, width: column, height: rowH))
                    notifyHeight(rowH + proseStyle.gap)
                    return true
                }

            case .assistant(let message):
                let body: TranscriptBodyCache.Body
                if let cache = proseCache, cache.source == message.text, cache.style == proseStyle.prose,
                   cache.isDark == isDark, !force {
                    body = cache.body
                } else {
                    body = pool.transcriptBodies.resolve(row.id, source: message.text, style: proseStyle.prose, dark: isDark)
                    proseCache = (message.text, proseStyle.prose, isDark, body)
                }

                let bodyWidth = max(1, column - 2 * proseStyle.inset)
                let bodyX = columnX + proseStyle.inset

                if case .prose(let built) = body {
                    if sameIdentity, markdownContainer?.superview === self {
                        rememberSelection(in: markdownContainer)
                    }
                    markdownContainer?.reset()
                    let text = prose ?? AgentProseTextView()
                    prose = text
                    text.isVerticallyResizable = false
                    if let container = text.textContainer {
                        container.widthTracksTextView = false
                        let targetContainerSize = NSSize(width: bodyWidth, height: .greatestFiniteMagnitude)
                        if container.size != targetContainerSize { container.size = targetContainerSize }
                    }
                    text.onOpen = callbacks.openURL
                    text.apply(built)
                    if !sameIdentity, text.selectedRange() != NSRange(location: 0, length: 0) {
                        text.setSelectedRange(NSRange(location: 0, length: 0))
                    }
                    let size = text.measure(width: bodyWidth)
                    let h = max(1, size.height)
                    mountOnly(text, frame: NSRect(x: bodyX, y: 0, width: bodyWidth, height: h))
                    restoreSelection(in: text)
                    notifyHeight(size.height + proseStyle.gap)
                    return true
                }

                guard case .mixed(let resolvedSegments) = body else { return false }
                if sameIdentity, prose?.superview === self {
                    rememberSelection(in: prose)
                }
                let md = markdownContainer ?? NativeMarkdownContainerView(frame: .zero)
                markdownContainer = md
                md.onIntrinsicHeightChanged = { [weak self, weak md] in
                    guard let self, let md, md.superview === self, let ps = self.proseStyle else { return }
                    let newH = md.measuredHeight
                    self.activeSubviewFrame = NSRect(x: self.activeSubviewFrame.minX, y: 0, width: self.activeSubviewFrame.width, height: newH)
                    if md.frame != self.activeSubviewFrame { md.frame = self.activeSubviewFrame }
                    self.notifyHeight(newH + ps.gap)
                }
                let mdConfig = NativeMarkdownConfiguration(
                    proseStyle: proseStyle.prose,
                    isDark: isDark,
                    visualizationRemote: callbacks.agentRemote,
                    imageDirectory: callbacks.cwd,
                    detailsPrefix: "\(row.id)/body"
                )
                let contentHeight = md.configureSegments(
                    segments: resolvedSegments,
                    sourceText: message.text,
                    config: mdConfig,
                    detailsState: callbacks.detailsState,
                    pool: pool,
                    remoteFiles: callbacks.remoteFiles,
                    openURL: callbacks.openURL,
                    preserveReadingPosition: callbacks.preserveReadingPosition,
                    width: bodyWidth,
                    resetSelection: !sameIdentity
                )
                mountOnly(md, frame: NSRect(x: bodyX, y: 0, width: bodyWidth, height: contentHeight))
                restoreSelection(in: md)
                notifyHeight(contentHeight + proseStyle.gap)
                return true

            case .notice(let text):
                proseCache = nil
                let view = noticeRowView ?? TranscriptNoticeRowView(frame: .zero)
                noticeRowView = view
                let rowH = view.configure(text: text, style: proseStyle, width: column)
                view.toolTip = nil
                view.setAccessibilityLabel(text)
                mountOnly(view, frame: NSRect(x: columnX, y: 0, width: column, height: rowH))
                notifyHeight(rowH + proseStyle.gap)
                return true

            case .error(let text):
                proseCache = nil
                let view = errorBannerView ?? TranscriptErrorBannerView(frame: .zero)
                errorBannerView = view
                let rowH = view.configure(text: text, style: proseStyle, width: column)
                mountOnly(view, frame: NSRect(x: columnX, y: 0, width: column, height: rowH))
                notifyHeight(rowH + proseStyle.gap)
                return true

            case .browserActivity(let title):
                proseCache = nil
                let view = browserActivityRowView ?? TranscriptBrowserActivityRowView(frame: .zero)
                browserActivityRowView = view
                let rowH = view.configure(title: title, style: proseStyle, width: column)
                mountOnly(view, frame: NSRect(x: columnX, y: 0, width: column, height: rowH))
                notifyHeight(rowH + proseStyle.gap)
                return true

            case .notification(let notification):
                proseCache = nil
                let view = notificationCardView ?? TranscriptNotificationCardView(frame: .zero)
                notificationCardView = view
                let rowH = view.configure(notification: notification, style: proseStyle, width: column)
                mountOnly(view, frame: NSRect(x: columnX, y: 0, width: column, height: rowH))
                notifyHeight(rowH + proseStyle.gap)
                return true

            case .teamMessage(let message):
                proseCache = nil
                let view = teamMessageCardView ?? TranscriptTeamMessageCardView(frame: .zero)
                teamMessageCardView = view
                view.onIntrinsicHeightChanged = { [weak self] in
                    self?.handleDynamicIntrinsicHeightChange()
                }
                let rowH = view.configure(
                    rowID: row.id,
                    message: message,
                    style: proseStyle,
                    isDark: isDark,
                    pool: pool,
                    callbacks: callbacks,
                    width: column
                )
                mountOnly(view, frame: NSRect(x: columnX, y: 0, width: column, height: rowH))
                notifyHeight(rowH + proseStyle.gap)
                return true

            case .plan(let plan):
                proseCache = nil
                let view = planCardView ?? TranscriptTaskPlanCardView(frame: .zero)
                planCardView = view
                let rowID = row.id
                let togglePlan = callbacks.togglePlan
                let rowH = view.configure(plan: plan, style: proseStyle, width: column) {
                    togglePlan(rowID)
                }
                mountOnly(view, frame: NSRect(x: columnX, y: 0, width: column, height: rowH))
                notifyHeight(rowH + proseStyle.gap)
                return true

            case .subtasks(let subtasks):
                proseCache = nil
                let view = subtasksCardView ?? TranscriptSubtasksCardView(frame: .zero)
                subtasksCardView = view
                view.onIntrinsicHeightChanged = { [weak self] in
                    self?.handleDynamicIntrinsicHeightChange()
                }
                let rowH = view.configure(
                    rowID: row.id,
                    subtasks: subtasks,
                    style: proseStyle,
                    isDark: isDark,
                    pool: pool,
                    callbacks: callbacks,
                    width: column
                )
                mountOnly(view, frame: NSRect(x: columnX, y: 0, width: column, height: rowH))
                notifyHeight(rowH + proseStyle.gap)
                return true
            }
        }
    }

    func stop() {
        tailView?.stopTimer()
        markdownContainer?.reset()
        richUserView?.reset()
        toolGroupView?.reset()
        teamMessageCardView?.reset()
        subtasksCardView?.reset()
    }

    func measuredHeight() -> CGFloat? { reportedHeight }
}

private final class TranscriptTableCell: NSView {
    private(set) var rowContent: TranscriptTableRowContent?
    var entry: TranscriptListEntry? { rowContent?.entry }
    override var isFlipped: Bool { true }

    func mount(_ content: TranscriptTableRowContent) {
        guard rowContent !== content else { return }
        unmount()
        (content.superview as? TranscriptTableCell)?.unmount()
        rowContent = content
        addSubview(content)
        needsLayout = true
    }

    func unmount() {
        rowContent?.removeFromSuperview()
        rowContent = nil
    }

    override func layout() {
        super.layout()
        if let rowContent, rowContent.frame != bounds { rowContent.frame = bounds }
    }

    func measuredHeight() -> CGFloat? { rowContent?.measuredHeight() }
}

/// Sole layout owner: stable IDs, row reuse, size cache, batched mutations and
/// anchor compensation all belong here. Native input remains with NSScrollView.
@MainActor
final class TranscriptTableCoordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, TranscriptViewportGeometry {
    private struct Update {
        let entries: [TranscriptListEntry]
        let revision: UInt64
        let presentationSerial: UInt64
        let singleTailID: TranscriptListEntry.ID?
        let isDark: Bool
        let isEnabled: Bool
        let remoteFiles: any RemoteFileReading
        let openURL: (URL) -> Void
        let openImage: ((AgentImagePreviewItem) -> Void)?
        let proseStyle: TranscriptProseStyle
    }

    private let model: AgentStreamModel
    private let layout: AgentTranscriptLayout
    private weak var scroll: TranscriptTableScrollView?
    private let table = TranscriptNativeTableView()
    private var controller: TranscriptScrollController?
    private var entries: [TranscriptListEntry] = []
    private var indexes: [TranscriptListEntry.ID: Int] = [:]
    private var heights: [TranscriptListEntry.ID: CGFloat] = [:]
    private var predictedHeights: [TranscriptListEntry.ID: CGFloat] = [:]
    private var rowContents: [TranscriptListEntry.ID: TranscriptTableRowContent] = [:]
    private var recycledContents: [TranscriptTableRowContent] = []
    private let componentPool = NativeMarkdownComponentPool()
    private var useSequence: UInt64 = 0
    private let contentCacheFloor = 32
    private let contentCacheLimit = 128
    private let recycledContentLimit = 24
    private let contentCacheViewportSpan: CGFloat = 16
    private var isDarkState = true
    private var isDarkInitialized = false
    private var isEnabledState = true
    private let remoteFilesProxy = DynamicRemoteFiles()
    private var remoteFiles: any RemoteFileReading {
        get { remoteFilesProxy.current }
        set { remoteFilesProxy.current = newValue }
    }
    private var openURLHandler: (URL) -> Void = { NSWorkspace.shared.open($0) }
    private var openImageHandler: ((AgentImagePreviewItem) -> Void)?
    private var proseStyle: TranscriptProseStyle
    private var revision: UInt64 = 0
    private var flushedSerial: UInt64?
    private var width: CGFloat = 0
    private var dirty: Set<TranscriptListEntry.ID> = []
    private var pending: DispatchWorkItem?
    private var queuedUpdate: Update?
    private var applying = false
    private var stopped = false

    private final class PrewarmGate: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: UInt64(0))
        func bump() -> UInt64 { lock.withLock { $0 &+= 1; return $0 } }
        func isCurrent(_ token: UInt64) -> Bool { lock.withLock { $0 == token } }
    }
    private let prewarmGate = PrewarmGate()
    private var prewarmedIDs: Set<UInt64> = []
    private var lastClipHeight: CGFloat = 0
    private var lastVisibleState = true
    private var boundsObserver: NSObjectProtocol?
    private var lastClipMinY: CGFloat = 0
    private var scrollingUp = false
    private(set) var transactionCount = 0
    private(set) var measurementCount = 0
    private(set) var configurationCount = 0
    private(set) var createdContentCount = 0

    var cachedBodyCount: Int { componentPool.transcriptBodies.count }
    var cachedBodyHits: Int { componentPool.transcriptBodies.hits }
    var cachedContentCount: Int { rowContents.count }
    var nativeProseContentCount: Int { rowContents.values.filter(\.usesNativeProse).count }
    var nativeUserContentCount: Int { rowContents.values.filter(\.usesNativeUserBubble).count }
    var hostingContentCount: Int { 0 }
    var inactiveCachedContentCount: Int { rowContents.values.filter { $0.superview == nil }.count }
    var cachedContentHeight: CGFloat { rowContents.values.reduce(0) { $0 + contentHeight($1) } }
    var cachePaneVisible: Bool { model.paneGate.isVisible }
    var cachedContentHeightBudget: CGFloat { contentHeightBudget }
    func isBound(to candidate: AgentStreamModel) -> Bool { model === candidate }

    func isPureNativeCachedAndMeasured(row: Int) -> Bool {
        guard entries.indices.contains(row) else { return false }
        let id = entries[row].id
        return heights[id] != nil && rowContents[id] != nil
    }

    func isPureNativeColdPredicted(row: Int) -> Bool {
        guard entries.indices.contains(row) else { return false }
        let id = entries[row].id
        return heights[id] != nil || predictedHeights[id] != nil
    }

    private func effectiveHeight(for entry: TranscriptListEntry) -> CGFloat {
        heights[entry.id] ?? predictedHeights[entry.id] ?? entry.estimatedHeight
    }

    var hasCoherentRowGeometry: Bool {
        guard !entries.isEmpty else { return true }
        let height = entries.reduce(CGFloat.zero) { $0 + effectiveHeight(for: $1) }
        return abs(table.rect(ofRow: entries.count - 1).maxY - height) < 0.5
    }
    var hasPendingLayout: Bool { applying || pending != nil || queuedUpdate != nil }

    func isMeasured(_ id: UInt64) -> Bool { heights[.message(id)] != nil }

    init(model: AgentStreamModel, layout: AgentTranscriptLayout, proseStyle: TranscriptProseStyle) {
        self.model = model
        self.layout = layout
        self.proseStyle = proseStyle
        super.init()
        TranscriptMemoryPressureMonitor.shared.register(self)
    }

    private func makeRowCallbacks() -> TranscriptRowCallbacks {
        let model = self.model
        let layout = self.layout
        let scrollRef = self.scroll
        return TranscriptRowCallbacks(
            toggleGroup: { [weak model] in model?.toggleGroup($0) },
            toggleTool: { [weak model] in model?.toggleTool($0) },
            toggleReasoning: { [weak model] in model?.toggleReasoning($0) },
            togglePlan: { [weak model] in model?.togglePlan($0) },
            toggleSubtasks: { [weak model] in model?.toggleSubtasks($0) },
            toggleSubtask: { [weak model] rowID, taskID, instructions in
                model?.toggleSubtask(rowID, task: taskID, instructions: instructions)
            },
            loadEarlier: { [weak model, weak layout] in
                guard let model else { return }
                layout?.preserveReadingPosition()
                model.loadEarlier()
            },
            lookupImage: { [weak model] id in model?.imageCache[id] },
            requestLoadImage: { [weak model] id, name in
                guard let model else { return }
                Task { @MainActor in await model.loadImageFromDisk(id: id, name: name) }
            },
            openUserImage: { [weak self, weak model, weak scrollRef] id, name, fallback in
                guard let model else { return }
                Task { @MainActor in
                    let original = await model.fullSizeImage(id: id, name: name)
                    let item = AgentImagePreviewItem(image: original ?? fallback, name: name)
                    if let openImage = self?.openImageHandler {
                        openImage(item)
                    } else {
                        NativeImagePreviewSheet.present(item, in: scrollRef?.window)
                    }
                }
            },
            openURL: { [weak self] url in self?.openURLHandler(url) },
            preserveReadingPosition: { [weak layout] in layout?.preserveReadingPosition() },
            detailsState: model.markdownDetailsState,
            remoteFiles: remoteFilesProxy,
            cwd: model.cwd,
            agentRemote: model.agentRemote
        )
    }

    func makeScrollView() -> TranscriptTableScrollView {
        let scroll = TranscriptTableScrollView()
        scroll.transcript = self
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        let canvasColor = NSColor(AgentPaneStyle.current.canvas)
        scroll.drawsBackground = true
        scroll.backgroundColor = canvasColor
        scroll.verticalScrollElasticity = .allowed
        scroll.horizontalScrollElasticity = .none
        scroll.autohidesScrollers = true
        let column = NSTableColumn(identifier: .init("transcript"))
        column.resizingMask = .autoresizingMask
        table.coordinator = self
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = canvasColor
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.focusRingType = .none
        table.allowsEmptySelection = true
        table.usesAutomaticRowHeights = false
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.delegate = self
        table.dataSource = self
        scroll.documentView = table
        scroll.contentView.drawsBackground = true
        scroll.contentView.backgroundColor = canvasColor
        self.scroll = scroll
        scroll.windowChanged = { [weak self] in self?.adopt() }
        scroll.viewportChanged = { [weak self] in self?.resize() }
        return scroll
    }

    private func adopt() {
        guard let scroll, scroll.window != nil else {
            detachController()
            return
        }
        guard controller == nil, !entries.isEmpty else { return }
        let owner = TranscriptScrollController(model: model, atBottom: { [weak self] in
            guard let self, let scroll = self.scroll, let end = self.endY(in: scroll) else { return false }
            return end <= scroll.contentView.bounds.maxY + 2
        })
        owner.usesLayoutTransactions = true
        owner.captureAnchor = { [weak self] in self?.captureAnchor() }
        owner.canCaptureFallbackAnchor = { [weak self] in self?.hasPendingLayout == false }
        owner.canConfirmVisibleTail = { [weak self] in self?.hasPendingLayout == false }
        owner.anchorY = { [weak self] in self?.clipY(for: $0.id) }
        owner.anchorExists = { [weak self] in self?.indexes[.message($0)] != nil }
        owner.endY = { [weak self, weak scroll] in
            guard let self, let scroll else { return nil }
            return self.endY(in: scroll)
        }
        owner.hasMessages = { [weak self] in !(self?.model.snapshots.isEmpty ?? true) }
        controller = owner
        layout.history.controller = owner
        layout.history.nativeGeometry = self
        layout.bottomEdge.nativeGeometry = self
        owner.watch(scroll)
        lastClipMinY = scroll.contentView.bounds.minY
        scrollingUp = false
        if boundsObserver == nil {
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scroll.contentView,
                queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.noteClipBoundsDidChange()
                }
            }
        }
        resize()
        owner.contentChanged(revision: revision)
    }

    private func noteClipBoundsDidChange() {
        guard !applying, !stopped, let clip = scroll?.contentView else { return }
        let y = clip.bounds.minY
        if y < lastClipMinY - 0.5 {
            scrollingUp = true
        } else if y > lastClipMinY + 0.5 {
            scrollingUp = false
        }
        lastClipMinY = y
    }

    func updateNative(
        entries next: [TranscriptListEntry],
        revision: UInt64,
        presentationSerial: UInt64,
        tailUpdate: AgentStreamModel.PresentationTailUpdate?,
        isDark: Bool = true,
        isEnabled: Bool = true,
        remoteFiles: any RemoteFileReading = UnavailableRemoteFiles(),
        openURL: @escaping (URL) -> Void,
        openImage: ((AgentImagePreviewItem) -> Void)? = nil,
        proseStyle: TranscriptProseStyle
    ) {
        guard !stopped else { return }
        let singleTailID: TranscriptListEntry.ID?
        if let prev = queuedUpdate {
            if let prevTail = prev.singleTailID,
               let tailUpdate,
               tailUpdate.prevSerial == prev.presentationSerial,
               tailUpdate.entryID == prevTail {
                singleTailID = prevTail
            } else {
                singleTailID = nil
            }
        } else if let tailUpdate, tailUpdate.prevSerial == flushedSerial {
            singleTailID = tailUpdate.entryID
        } else {
            singleTailID = nil
        }
        queuedUpdate = Update(
            entries: next,
            revision: revision,
            presentationSerial: presentationSerial,
            singleTailID: singleTailID,
            isDark: isDark,
            isEnabled: isEnabled,
            remoteFiles: remoteFiles,
            openURL: openURL,
            openImage: openImage,
            proseStyle: proseStyle
        )
        schedule()
    }

    private func flush() {
        guard !stopped, !applying else { return }
        let hasUpdate = queuedUpdate != nil
        let update = queuedUpdate ?? Update(
            entries: entries,
            revision: revision,
            presentationSerial: flushedSerial ?? 0,
            singleTailID: nil,
            isDark: isDarkState,
            isEnabled: isEnabledState,
            remoteFiles: remoteFiles,
            openURL: openURLHandler,
            openImage: openImageHandler,
            proseStyle: proseStyle
        )
        queuedUpdate = nil
        let next = update.entries
        let prior = entries
        let darkChanged = !isDarkInitialized || isDarkState != update.isDark
        let refresh = darkChanged || proseStyle != update.proseStyle
        if darkChanged {
            let canvasColor = NSColor(AgentPaneStyle.current.canvas)
            scroll?.backgroundColor = canvasColor
            scroll?.contentView.backgroundColor = canvasColor
            table.backgroundColor = canvasColor
        }
        let nextWidth = max(1, floor(scroll?.contentSize.width ?? 1))
        let resized = abs(nextWidth - width) > 0.5
        isDarkState = update.isDark
        isDarkInitialized = true
        isEnabledState = update.isEnabled
        remoteFiles = update.remoteFiles
        openURLHandler = update.openURL
        openImageHandler = update.openImage
        self.proseStyle = update.proseStyle
        revision = update.revision
        let dataChanged = hasUpdate && (flushedSerial.map { $0 != update.presentationSerial } ?? (!next.isEmpty || !prior.isEmpty))
        let singleTailIndex: Int?
        if dataChanged, !refresh, !resized,
           let tailID = update.singleTailID,
           !prior.isEmpty, prior.count == next.count {
            let candidate = tailID == .tail ? next.count - 1 : next.count - 2
            if next.indices.contains(candidate), prior[candidate].id == tailID, next[candidate].id == tailID {
                singleTailIndex = candidate
            } else {
                singleTailIndex = nil
            }
        } else {
            singleTailIndex = nil
        }
        var identityChanged = false
        var commonPrefix = 0
        var commonSuffix = 0
        var insertedRange: Range<Int>?
        var removedRange: Range<Int>?
        if dataChanged, singleTailIndex == nil {
            let limit = min(prior.count, next.count)
            while commonPrefix < limit, prior[commonPrefix].id == next[commonPrefix].id {
                commonPrefix += 1
            }
            while commonPrefix + commonSuffix < limit,
                  prior[prior.count - 1 - commonSuffix].id == next[next.count - 1 - commonSuffix].id {
                commonSuffix += 1
            }
            if commonPrefix + commonSuffix == prior.count && commonPrefix + commonSuffix == next.count {
                identityChanged = false
            } else {
                identityChanged = true
                if !prior.isEmpty, commonPrefix + commonSuffix == prior.count, commonPrefix + commonSuffix < next.count {
                    insertedRange = commonPrefix ..< (next.count - commonSuffix)
                } else if !prior.isEmpty, commonPrefix + commonSuffix == next.count, commonPrefix + commonSuffix < prior.count {
                    removedRange = commonPrefix ..< (prior.count - commonSuffix)
                }
            }
        }
        let changed = dataChanged || refresh || resized || !dirty.isEmpty
        trimContentCache()
        if hasUpdate { flushedSerial = update.presentationSerial }
        guard changed else {
            controller?.contentChanged(revision: revision)
            return
        }
        let callbacks = makeRowCallbacks()
        var didReloadAll = false
        var insertedIndices = IndexSet()
        var extraResized = IndexSet()
        let checkOffscreenHeights = refresh || resized
        transact(needsPreMeasureLayout: identityChanged || resized,
                 checkOffscreenHeights: checkOffscreenHeights,
                 didReloadAll: { didReloadAll },
                 insertedIndices: { insertedIndices },
                 extraResized: { extraResized }) {
            self.width = nextWidth
            if resized {
                self.table.tableColumns.first?.width = nextWidth
                self.table.setFrameSize(NSSize(width: nextWidth, height: self.table.frame.height))
            }
            if refresh || resized {
                self.predictedHeights.removeAll(keepingCapacity: true)
                for row in 0..<self.entries.count where self.cell(at: row) == nil {
                    self.heights.removeValue(forKey: self.entries[row].id)
                }
            }
            let allowOffscreenLayout = !AgentProseTextView.isActivelyScrolling && self.controller?.isInteractionActive != true
            if dataChanged { self.entries = next }
            if let singleTailIndex {
                let id = next[singleTailIndex].id
                if let cell = self.cell(at: singleTailIndex), let rowContent = cell.rowContent {
                    let old = cell.entry
                    if rowContent.configure(
                        next[singleTailIndex],
                        width: self.width,
                        isDark: self.isDarkState,
                        isEnabled: self.isEnabledState,
                        proseStyle: self.proseStyle,
                        pool: self.componentPool,
                        callbacks: callbacks,
                        force: false
                    ) {
                        self.configurationCount += 1
                    }
                    if old != next[singleTailIndex] || self.heights[id] == nil {
                        if rowContent.measuredHeight() != self.heights[id] {
                            self.dirty.insert(id)
                        }
                    }
                } else if next[singleTailIndex].id == .tail {
                    if self.syncOffscreenTailHeight(in: next, at: singleTailIndex, priorEntry: prior[singleTailIndex]) {
                        extraResized.insert(singleTailIndex)
                    }
                } else {
                    let oldH = self.effectiveHeight(for: prior[singleTailIndex])
                    self.heights.removeValue(forKey: id)
                    self.predictedHeights.removeValue(forKey: id)
                    if let predicted = self.computePredictedHeight(
                        for: next[singleTailIndex], width: self.width, allowTextLayout: allowOffscreenLayout, callbacks: callbacks
                    ) {
                        self.predictedHeights[id] = predicted
                    }
                    if abs(self.effectiveHeight(for: next[singleTailIndex]) - oldH) > 0.5 {
                        extraResized.insert(singleTailIndex)
                    }
                }
                return
            }
            if dataChanged, !prior.isEmpty, !identityChanged {
                for i in next.indices where prior[i] != next[i] {
                    let id = next[i].id
                    let oldH = self.effectiveHeight(for: prior[i])
                    self.predictedHeights.removeValue(forKey: id)
                    if self.cell(at: i) == nil {
                        self.heights.removeValue(forKey: id)
                        if !checkOffscreenHeights {
                            if let predicted = self.computePredictedHeight(
                                for: next[i], width: self.width, allowTextLayout: allowOffscreenLayout, callbacks: callbacks
                            ) {
                                self.predictedHeights[id] = predicted
                            }
                            if abs(self.effectiveHeight(for: next[i]) - oldH) > 0.5 {
                                extraResized.insert(i)
                            }
                        }
                    }
                }
            }
            if identityChanged {
                let priorChangedOffscreen: [TranscriptListEntry.ID: CGFloat] = {
                    guard dataChanged, !prior.isEmpty else { return [:] }
                    let priorMap = Dictionary(uniqueKeysWithValues: prior.map { ($0.id, $0) })
                    var oldHeights: [TranscriptListEntry.ID: CGFloat] = [:]
                    for item in next {
                        if let oldItem = priorMap[item.id], oldItem != item {
                            oldHeights[item.id] = self.effectiveHeight(for: oldItem)
                            self.predictedHeights.removeValue(forKey: item.id)
                            if let oldIdx = self.indexes[item.id], self.cell(at: oldIdx) == nil {
                                self.heights.removeValue(forKey: item.id)
                            }
                        }
                    }
                    return oldHeights
                }()
                if let insertedRange {
                    for i in (next.count - commonSuffix) ..< next.count {
                        self.indexes[next[i].id] = i
                    }
                    for i in insertedRange {
                        self.indexes[next[i].id] = i
                    }
                    let inserted = IndexSet(integersIn: insertedRange)
                    if checkOffscreenHeights {
                        self.populatePredictedHeights(for: next, targetIndices: nil, width: self.width, callbacks: callbacks)
                    } else {
                        self.populatePredictedHeights(for: next, targetIndices: inserted, width: self.width, callbacks: callbacks)
                    }
                    insertedIndices = inserted
                    self.table.beginUpdates()
                    self.table.insertRows(at: inserted, withAnimation: [])
                    self.table.endUpdates()
                } else if let removedRange {
                    for i in removedRange {
                        let id = prior[i].id
                        self.indexes.removeValue(forKey: id)
                        self.heights.removeValue(forKey: id)
                        self.predictedHeights.removeValue(forKey: id)
                        self.rowContents.removeValue(forKey: id)?.stop()
                    }
                    for i in (next.count - commonSuffix) ..< next.count {
                        self.indexes[next[i].id] = i
                    }
                    if checkOffscreenHeights {
                        self.populatePredictedHeights(for: next, targetIndices: nil, width: self.width, callbacks: callbacks)
                    }
                    self.table.beginUpdates()
                    self.table.removeRows(at: IndexSet(integersIn: removedRange), withAnimation: [])
                    self.table.endUpdates()
                } else {
                    self.indexes = Dictionary(uniqueKeysWithValues: next.enumerated().map { ($0.element.id, $0.offset) })
                    self.heights = self.heights.filter { self.indexes[$0.key] != nil }
                    self.predictedHeights = self.predictedHeights.filter { self.indexes[$0.key] != nil }
                    for (id, rc) in self.rowContents where self.indexes[id] == nil {
                        rc.stop()
                    }
                    self.rowContents = self.rowContents.filter { self.indexes[$0.key] != nil }
                    let difference = next.map(\.id).difference(from: prior.map(\.id))
                    let removals = IndexSet(difference.compactMap { change in
                        if case .remove(let index, _, _) = change { return index }; return nil
                    })
                    let insertions = IndexSet(difference.compactMap { change in
                        if case .insert(let index, _, _) = change { return index }; return nil
                    })
                    if prior.isEmpty {
                        self.populatePredictedHeights(for: next, targetIndices: nil, width: self.width, callbacks: callbacks)
                        didReloadAll = true
                        self.table.reloadData()
                    } else {
                        if checkOffscreenHeights {
                            self.populatePredictedHeights(for: next, targetIndices: nil, width: self.width, callbacks: callbacks)
                        } else if !insertions.isEmpty {
                            self.populatePredictedHeights(for: next, targetIndices: insertions, width: self.width, callbacks: callbacks)
                        }
                        insertedIndices = insertions
                        self.table.beginUpdates()
                        if !removals.isEmpty { self.table.removeRows(at: removals, withAnimation: []) }
                        if !insertions.isEmpty { self.table.insertRows(at: insertions, withAnimation: []) }
                        self.table.endUpdates()
                    }
                }
                if !checkOffscreenHeights, !didReloadAll, !priorChangedOffscreen.isEmpty {
                    for (id, oldH) in priorChangedOffscreen {
                        guard let newIdx = self.indexes[id], self.cell(at: newIdx) == nil else { continue }
                        if self.heights[id] == nil, self.predictedHeights[id] == nil,
                           let predicted = self.computePredictedHeight(
                               for: next[newIdx], width: self.width, allowTextLayout: allowOffscreenLayout, callbacks: callbacks
                           ) {
                            self.predictedHeights[id] = predicted
                        }
                        if abs(self.effectiveHeight(for: next[newIdx]) - oldH) > 0.5 {
                            extraResized.insert(newIdx)
                        }
                    }
                }
            } else if checkOffscreenHeights {
                self.populatePredictedHeights(for: next, targetIndices: nil, width: self.width, callbacks: callbacks)
            }
            if dataChanged || refresh || resized {
                self.table.enumerateAvailableRowViews { _, row in
                    guard next.indices.contains(row), let cell = self.cell(at: row),
                          let rowContent = cell.rowContent else { return }
                    let old = cell.entry
                    if rowContent.configure(
                        next[row],
                        width: self.width,
                        isDark: self.isDarkState,
                        isEnabled: self.isEnabledState,
                        proseStyle: self.proseStyle,
                        pool: self.componentPool,
                        callbacks: callbacks,
                        force: refresh
                    ) {
                        self.configurationCount += 1
                    }
                    if old != next[row] || refresh || resized { self.dirty.insert(next[row].id) }
                }
                if let tailIndex = next.indices.last, next[tailIndex].id == .tail, self.cell(at: tailIndex) == nil {
                    let priorTail = prior.last?.id == .tail ? prior.last : nil
                    if self.syncOffscreenTailHeight(in: next, at: tailIndex, priorEntry: priorTail), !checkOffscreenHeights, !didReloadAll {
                        extraResized.insert(tailIndex)
                    }
                }
            }
        }
        adopt()
        if (identityChanged || refresh), singleTailIndex == nil {
            prewarmColdMarkdownIfNeeded(in: next, style: update.proseStyle.prose, force: refresh)
        }
        resize()
    }

    func syncPaneVisibility(_ visible: Bool) {
        guard visible != lastVisibleState else { return }
        lastVisibleState = visible
        if !visible {
            _ = prewarmGate.bump()
            if table.window != nil {
                table.prepareContent(in: table.visibleRect)
            }
            trimContentCache()
            componentPool.purge()
        }
    }

    func shedMemoryPressure() {
        guard !stopped else { return }
        _ = prewarmGate.bump()
        recycledContents.forEach { $0.stop() }
        recycledContents.removeAll(keepingCapacity: false)
        for (id, rc) in rowContents where rc.superview == nil {
            rc.resetForPool()
            rc.stop()
            rowContents.removeValue(forKey: id)
        }
        componentPool.purge()
    }

    private func prewarmColdMarkdownIfNeeded(in entries: [TranscriptListEntry], style: AgentProseStyle, force: Bool) {
        guard !stopped, model.paneGate.isVisible else { return }
        if force { prewarmedIDs.removeAll(keepingCapacity: true) }
        let gate = prewarmGate
        let token = gate.bump()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            guard let self, !self.stopped, gate.isCurrent(token),
                  self.model.paneGate.isVisible,
                  self.scroll?.window != nil,
                  self.scroll?.isHiddenOrHasHiddenAncestor == false,
                  self.controller?.isInteractionActive != true else { return }
            var sources: [String] = []
            sources.reserveCapacity(48)
            for entry in self.entries.reversed() {
                guard sources.count < 48 else { break }
                guard case .message(let row) = entry.content,
                      case .assistant(let msg) = row.kind else { continue }
                if self.heights[.message(row.id)] != nil || self.prewarmedIDs.contains(row.id) { continue }
                self.prewarmedIDs.insert(row.id)
                if msg.text.utf8.count >= 64 {
                    sources.append(msg.text)
                }
            }
            guard !sources.isEmpty else { return }
            let snapshotSources = sources
            DispatchQueue.global(qos: .utility).async {
                for source in snapshotSources {
                    guard gate.isCurrent(token) && !AgentProseTextView.isActivelyScrollingSnapshot else { return }
                    let blocks = AgentMarkdown.parse(source)
                    guard gate.isCurrent(token) && !AgentProseTextView.isActivelyScrollingSnapshot, !blocks.isEmpty else { continue }
                    let plain = blocks.allSatisfy { block in
                        switch block {
                        case .heading, .paragraph, .code, .bullets, .ordered, .quote: true
                        default: false
                        }
                    }
                    if plain {
                        _ = AgentProse.build(blocks, style: style)
                    } else {
                        _ = NativeMarkdownSegment.buildSegments(from: blocks, style: style)
                    }
                }
            }
        }
    }

    @discardableResult
    private func syncOffscreenTailHeight(in entries: [TranscriptListEntry], at index: Int, priorEntry: TranscriptListEntry?) -> Bool {
        guard entries.indices.contains(index),
              case .tail(let live, let activity, let started) = entries[index].content else { return false }
        let height = TranscriptTailView.cellHeight(
            live: live, label: activity, started: started, width: width, style: proseStyle
        )
        let previousEffective = heights[.tail] ?? predictedHeights[.tail] ?? (priorEntry ?? entries[index]).estimatedHeight
        if heights[.tail] != height {
            heights[.tail] = height
        }
        return abs(height - previousEffective) > 0.5
    }

    private func populatePredictedHeights(
        for entries: [TranscriptListEntry],
        targetIndices: IndexSet?,
        width: CGFloat,
        callbacks: TranscriptRowCallbacks
    ) {
        guard width > 1, !entries.isEmpty else { return }
        if let targetIndices {
            for i in targetIndices where entries.indices.contains(i) {
                let item = entries[i]
                if heights[item.id] == nil, predictedHeights[item.id] == nil,
                   let h = computeFastPredictedHeight(for: item, width: width) {
                    predictedHeights[item.id] = h
                }
            }
        } else {
            for item in entries where heights[item.id] == nil && predictedHeights[item.id] == nil {
                if let h = computeFastPredictedHeight(for: item, width: width) {
                    predictedHeights[item.id] = h
                }
            }
        }
        guard !AgentProseTextView.isActivelyScrolling, controller?.isInteractionActive != true else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.006
        var layoutCount = 0
        let layoutBudget = 140
        if let targetIndices {
            for i in targetIndices.reversed() where entries.indices.contains(i) {
                guard layoutCount < layoutBudget, ProcessInfo.processInfo.systemUptime < deadline else { break }
                let item = entries[i]
                guard heights[item.id] == nil, predictedHeights[item.id] == nil else { continue }
                if let h = computePredictedHeight(for: item, width: width, allowTextLayout: true, callbacks: callbacks) {
                    predictedHeights[item.id] = h
                    layoutCount += 1
                }
            }
        } else {
            for item in entries.reversed() {
                guard layoutCount < layoutBudget, ProcessInfo.processInfo.systemUptime < deadline else { break }
                guard heights[item.id] == nil, predictedHeights[item.id] == nil else { continue }
                if let h = computePredictedHeight(for: item, width: width, allowTextLayout: true, callbacks: callbacks) {
                    predictedHeights[item.id] = h
                    layoutCount += 1
                }
            }
        }
    }

    private func computeFastPredictedHeight(for entry: TranscriptListEntry, width: CGFloat) -> CGFloat? {
        guard width > 1 else { return nil }
        switch entry.content {
        case .top:
            return 16
        case .tail(let live, let activity, let started):
            return TranscriptTailView.cellHeight(live: live, label: activity, started: started, width: width, style: proseStyle)
        case .history:
            return TranscriptHistoryRowView.cellHeight(style: proseStyle)
        case .empty:
            return TranscriptEmptyRowView.cellHeight(style: proseStyle)
        case .message(let row):
            switch row.kind {
            case .reasoning(let think) where !think.expanded:
                return TranscriptCollapsedReasoningHeader.cellHeight(style: proseStyle)
            case .tools(let group) where !group.expanded && !group.active && !TranscriptTableRowContent.hasToolImages(group):
                return TranscriptCollapsedToolHeader.cellHeight(
                    headline: group.headline, failed: group.failed, style: proseStyle, width: width
                )
            default:
                return nil
            }
        }
    }

    private func computePredictedHeight(
        for entry: TranscriptListEntry,
        width: CGFloat,
        allowTextLayout: Bool,
        callbacks: TranscriptRowCallbacks
    ) -> CGFloat? {
        if let fast = computeFastPredictedHeight(for: entry, width: width) { return fast }
        guard allowTextLayout, width > 1, case .message(let row) = entry.content else { return nil }
        let column = max(1, min(proseStyle.columnWidth, width - 2 * proseStyle.margin))

        switch row.kind {
        case .user(let message):
            guard message.text.utf8.count <= 16_384 else { return nil }
            if TranscriptTableRowContent.nativeUsers,
               proseStyle.prose.typeface == .system,
               let style = proseStyle.userBubble,
               !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               message.images.isEmpty, message.files.isEmpty, message.deliveryStatus == nil {
                return TranscriptUserBubble.cellHeight(text: message.text, width: width, style: style)
            }
            return TranscriptUserRichRowView.cellHeight(
                message: message, style: proseStyle, lookupImage: callbacks.lookupImage, columnWidth: column
            )

        case .assistant(let message):
            guard message.text.utf8.count <= 32_768 else { return nil }
            let body = componentPool.transcriptBodies.resolve(
                row.id, source: message.text, style: proseStyle.prose, dark: isDarkState)
            let bodyWidth = max(1, column - 2 * proseStyle.inset)
            if case .prose(let built) = body {
                let proseHeight: CGFloat
                if built.text.length == 0 {
                    proseHeight = 0
                } else {
                    let raw = AgentTextMeasure.size(built.text, width: bodyWidth)
                    proseHeight = max(0, raw.height - built.trailing + built.leading + built.bottomInset)
                }
                return max(1, ceil(proseHeight + proseStyle.gap))
            }
            guard case .mixed(let segments) = body else { return nil }
            let mdConfig = NativeMarkdownConfiguration(
                proseStyle: proseStyle.prose,
                isDark: isDarkState,
                visualizationRemote: callbacks.agentRemote,
                imageDirectory: callbacks.cwd,
                detailsPrefix: "\(row.id)/body"
            )
            let contentH = NativeMarkdownContainerView.measureSegmentsHeight(
                segments: segments, config: mdConfig, detailsState: callbacks.detailsState, width: bodyWidth
            )
            return max(1, ceil(contentH + proseStyle.gap))

        case .reasoning(let think):
            guard think.text.utf8.count <= 16_384 else { return nil }
            return TranscriptExpandedReasoningView.cellHeight(text: think.text, style: proseStyle, columnWidth: column)

        case .tools(let group):
            return TranscriptToolGroupView.cellHeight(group: group, style: proseStyle, columnWidth: column)

        case .notice(let text):
            return TranscriptNoticeRowView.cellHeight(text: text, style: proseStyle, columnWidth: column)

        case .error(let text):
            return TranscriptErrorBannerView.cellHeight(text: text, style: proseStyle, columnWidth: column)

        case .browserActivity(let title):
            return TranscriptBrowserActivityRowView.cellHeight(title: title, style: proseStyle, columnWidth: column)

        case .notification(let notification):
            return TranscriptNotificationCardView.cellHeight(notification: notification, style: proseStyle, columnWidth: column)

        case .teamMessage(let message):
            return TranscriptTeamMessageCardView.cellHeight(
                rowID: row.id, message: message, style: proseStyle, isDark: isDarkState, callbacks: callbacks, columnWidth: column
            )

        case .plan(let plan):
            return TranscriptTaskPlanCardView.cellHeight(plan: plan, style: proseStyle, columnWidth: column)

        case .subtasks(let subtasks):
            return TranscriptSubtasksCardView.cellHeight(
                rowID: row.id, subtasks: subtasks, style: proseStyle, isDark: isDarkState, callbacks: callbacks, columnWidth: column
            )
        }
    }

    private func resize() {
        guard !applying, !stopped, let scroll else { return }
        let clipHeight = scroll.contentView.bounds.height
        if lastClipHeight > 0, clipHeight < lastClipHeight - 1, table.window != nil {
            table.prepareContent(in: table.visibleRect)
        }
        lastClipHeight = clipHeight
        trimContentCache()
        let next = max(1, floor(scroll.contentSize.width))
        guard abs(next - width) > 0.5 else { return }
        schedule()
    }

    private func invalidate(_ content: TranscriptTableRowContent) {
        guard !stopped else { return }
        trimContentCache()
        guard content.superview != nil, let entry = content.entry, indexes[entry.id] != nil,
              let height = content.measuredHeight(), heights[entry.id] != height else { return }
        if !applying, heights[entry.id] == nil, abs(height - effectiveHeight(for: entry)) <= 0.5 {
            heights[entry.id] = height
            measurementCount += 1
            return
        }
        dirty.insert(entry.id)
        schedule()
    }

    private func schedule() {
        guard !applying, pending == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pending = nil
            self.flush()
        }
        pending = work
        DispatchQueue.main.async(execute: work)
    }

    private func transact(needsPreMeasureLayout: Bool = true,
                          checkOffscreenHeights: Bool = false,
                          didReloadAll: @escaping () -> Bool = { false },
                          insertedIndices: @escaping () -> IndexSet = { IndexSet() },
                          extraResized: @escaping () -> IndexSet = { IndexSet() },
                          _ mutation: @escaping () -> Void) {
        guard !applying, !stopped else { return }
        noteClipBoundsDidChange()
        applying = true
        pending?.cancel()
        pending = nil
        let changes = {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                var oldTableHeights: [TranscriptListEntry.ID: CGFloat] = [:]
                if checkOffscreenHeights {
                    oldTableHeights.reserveCapacity(self.entries.count)
                    for item in self.entries {
                        oldTableHeights[item.id] = self.effectiveHeight(for: item)
                    }
                }
                let clip = self.scroll?.contentView
                let clipMinYBefore = clip?.bounds.minY ?? 0
                let visibleBefore: [(row: Int, id: TranscriptListEntry.ID, minY: CGFloat)] = {
                    guard let clip, let scroll = self.scroll, scroll.window != nil,
                          self.controller?.allowsInlineAnchorCompensation == true else { return [] }
                    let visible = self.table.rows(in: self.table.convert(clip.bounds, from: clip))
                    guard visible.location != NSNotFound else { return [] }
                    let range = visible.location..<min(self.entries.count, NSMaxRange(visible))
                    return range.map { row in
                        let rect = self.table.convert(self.table.rect(ofRow: row), to: clip)
                        return (row, self.entries[row].id, rect.minY)
                    }
                }()
                mutation()
                if checkOffscreenHeights {
                    if didReloadAll() {
                        oldTableHeights.removeAll(keepingCapacity: true)
                        for item in self.entries {
                            oldTableHeights[item.id] = self.effectiveHeight(for: item)
                        }
                    } else {
                        let ins = insertedIndices()
                        if !ins.isEmpty {
                            for row in ins where self.entries.indices.contains(row) {
                                let item = self.entries[row]
                                oldTableHeights[item.id] = self.effectiveHeight(for: item)
                            }
                        }
                    }
                }
                let dirtyNeedsLayout = needsPreMeasureLayout || self.dirty.contains { id in
                    guard let index = self.indexes[id] else { return true }
                    return self.cell(at: index) == nil
                }
                if dirtyNeedsLayout {
                    self.table.layoutSubtreeIfNeeded()
                }
                let pending = self.dirty
                self.dirty.removeAll()
                var resized = extraResized()
                for id in pending {
                    guard let index = self.indexes[id], let cell = self.cell(at: index), cell.entry?.id == id else { continue }
                    guard let height = cell.measuredHeight() else { continue }
                    self.measurementCount += 1
                    let priorEffective = self.effectiveHeight(for: self.entries[index])
                    self.heights[id] = height
                    if !checkOffscreenHeights, abs(height - priorEffective) > 0.5 {
                        resized.insert(index)
                    }
                }
                if checkOffscreenHeights {
                    for (index, item) in self.entries.enumerated() {
                        let nowH = self.effectiveHeight(for: item)
                        if let priorH = oldTableHeights[item.id] {
                            if abs(nowH - priorH) > 0.5 {
                                resized.insert(index)
                            }
                        } else {
                            resized.insert(index)
                        }
                    }
                }
                let anchorBefore: (id: TranscriptListEntry.ID, minY: CGFloat)? = {
                    guard !visibleBefore.isEmpty, !resized.isEmpty,
                          self.controller?.allowsInlineAnchorCompensation == true else { return nil }
                    if self.controller?.isInteractionActive != true,
                       let pinnedID = self.controller?.pinnedAnchorID,
                       let pinned = visibleBefore.first(where: { $0.id == .message(pinnedID) }),
                       self.indexes[pinned.id] != nil {
                        return (pinned.id, pinned.minY)
                    }
                    let ordered = self.scrollingUp ? Array(visibleBefore.reversed()) : visibleBefore
                    if let stable = ordered.first(where: { item in
                        guard let newIndex = self.indexes[item.id] else { return false }
                        return !resized.contains(newIndex)
                    }) {
                        return (stable.id, stable.minY)
                    }
                    if !self.scrollingUp,
                       let onscreen = ordered.first(where: { $0.minY >= clipMinYBefore - 1 && self.indexes[$0.id] != nil }) {
                        return (onscreen.id, onscreen.minY)
                    }
                    if let fallback = ordered.first(where: { self.indexes[$0.id] != nil }) {
                        return (fallback.id, fallback.minY)
                    }
                    return nil
                }()
                if !resized.isEmpty { self.table.noteHeightOfRows(withIndexesChanged: resized) }
                if let anchorBefore, !resized.isEmpty,
                    self.controller?.allowsInlineAnchorCompensation == true,
                    let clip, let scroll = self.scroll,
                    let afterRow = self.indexes[anchorBefore.id] {
                    let afterRect = self.table.convert(self.table.rect(ofRow: afterRow), to: clip)
                    let delta = afterRect.minY - anchorBefore.minY
                    if abs(delta) > 0.5 {
                        let targetOrigin = clip.constrainBoundsRect(
                            NSRect(x: clip.bounds.minX, y: clip.bounds.minY + delta,
                                   width: clip.bounds.width, height: clip.bounds.height)
                        ).origin
                        let appliedDelta = targetOrigin.y - clip.bounds.minY
                        if abs(appliedDelta) > 0.5 {
                            clip.setBoundsOrigin(targetOrigin)
                            scroll.reflectScrolledClipView(clip)
                            self.controller?.didCompensateLayoutTransaction(deltaY: appliedDelta)
                        }
                    }
                }
                self.table.layoutSubtreeIfNeeded()
                if let clip {
                    self.lastClipMinY = clip.bounds.minY
                }
            }
        }
        transactionCount += 1
        if let controller { controller.performLayoutTransaction(changes, revision: revision) }
        else { changes() }
        applying = false
        if !dirty.isEmpty || queuedUpdate != nil { schedule() }
    }

    private func cell(at row: Int) -> TranscriptTableCell? {
        table.view(atColumn: 0, row: row, makeIfNecessary: false) as? TranscriptTableCell
    }

    // Prefer an already provisioned host among the oldest few unused rows.
    // Never sacrifice a recent row near the viewport just to match its kind.
    private func inactiveContent(preferring kind: ReuseKind? = nil)
        -> (key: TranscriptListEntry.ID, value: TranscriptTableRowContent)? {
        typealias Candidate = (key: TranscriptListEntry.ID, value: TranscriptTableRowContent)
        var oldest: Candidate?
        var matching: Candidate?
        for pair in rowContents where pair.value.superview == nil {
            if pair.value.lastUse < (oldest?.value.lastUse ?? .max) { oldest = pair }
            if let kind, pair.value.lastUse < (matching?.value.lastUse ?? .max),
               kind.matches(pair.value) { matching = pair }
        }
        if let matching, let oldest, matching.value.lastUse - oldest.value.lastUse <= 8 { return matching }
        return oldest
    }

    private var contentHeightBudget: CGFloat {
        guard model.paneGate.isVisible else { return 0 }
        return max(1, scroll?.contentView.bounds.height ?? 1) * contentCacheViewportSpan
    }

    private func contentHeight(_ content: TranscriptTableRowContent) -> CGFloat {
        max(1, content.measuredHeight() ?? content.entry.map { effectiveHeight(for: $0) } ?? 80)
    }

    private enum ReuseKind {
        case assistant, user, tools, reasoning

        init?(_ entry: TranscriptListEntry) {
            guard case .message(let row) = entry.content else { return nil }
            switch row.kind {
            case .assistant: self = .assistant
            case .user: self = .user
            case .tools: self = .tools
            case .reasoning: self = .reasoning
            default: return nil
            }
        }

        @MainActor func matches(_ content: TranscriptTableRowContent) -> Bool {
            switch self {
            case .assistant: content.hasWarmProse
            case .user: content.hasWarmUserBubble
            case .tools: content.hasWarmToolHeader
            case .reasoning: content.hasWarmReasoningHeader
            }
        }
    }

    private func dequeueRecycledContent(for kind: ReuseKind?) -> TranscriptTableRowContent? {
        if let kind, let index = recycledContents.lastIndex(where: { kind.matches($0) }) {
            return recycledContents.remove(at: index)
        }
        return recycledContents.popLast()
    }

    private func content(for id: TranscriptListEntry.ID) -> TranscriptTableRowContent {
        useSequence &+= 1
        if let cached = rowContents[id] {
            cached.lastUse = useSequence
            return cached
        }
        let result: TranscriptTableRowContent
        let estimatedHeight = indexes[id].map { effectiveHeight(for: entries[$0]) } ?? 80
        let floor = model.paneGate.isVisible ? contentCacheFloor : 0
        let full = rowContents.count >= floor
            && (rowContents.count >= contentCacheLimit || cachedContentHeight + estimatedHeight > contentHeightBudget)
        let kind = indexes[id].flatMap { ReuseKind(entries[$0]) }
        if full, let evicted = inactiveContent(preferring: kind) {
            rowContents.removeValue(forKey: evicted.key)
            evicted.value.resetForPool()
            result = evicted.value
        } else if let pooled = dequeueRecycledContent(for: kind) {
            result = pooled
        } else {
            result = TranscriptTableRowContent(frame: .zero)
            createdContentCount += 1
        }
        result.lastUse = useSequence
        rowContents[id] = result
        return result
    }

    private func trimContentCache() {
        let visible = model.paneGate.isVisible
        if !visible {
            if !recycledContents.isEmpty {
                recycledContents.forEach { $0.stop() }
                recycledContents.removeAll(keepingCapacity: false)
            }
            for (id, rc) in rowContents where rc.superview == nil {
                rc.resetForPool()
                rc.stop()
                rowContents.removeValue(forKey: id)
            }
            return
        }
        guard rowContents.count > contentCacheFloor else { return }
        var height = cachedContentHeight
        while rowContents.count > contentCacheFloor,
              rowContents.count > contentCacheLimit || height > contentHeightBudget,
              let evicted = inactiveContent() {
            height -= contentHeight(evicted.value)
            rowContents.removeValue(forKey: evicted.key)
            if recycledContents.count < recycledContentLimit {
                evicted.value.resetForPool()
                recycledContents.append(evicted.value)
            } else {
                evicted.value.stop()
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard entries.indices.contains(row) else { return 1 }
        return effectiveHeight(for: entries[row])
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard entries.indices.contains(row) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("transcript-row")
        let cell = table.makeView(withIdentifier: identifier, owner: nil) as? TranscriptTableCell
            ?? TranscriptTableCell(frame: .zero)
        cell.identifier = identifier
        let rowContent = content(for: entries[row].id)
        rowContent.sizeChanged = nil
        cell.mount(rowContent)
        if rowContent.configure(
            entries[row],
            width: max(1, width),
            isDark: isDarkState,
            isEnabled: isEnabledState,
            proseStyle: proseStyle,
            pool: componentPool,
            callbacks: makeRowCallbacks()
        ) {
            configurationCount += 1
        }
        rowContent.sizeChanged = { [weak self, weak rowContent] in
            if let rowContent { self?.invalidate(rowContent) }
        }
        invalidate(rowContent) // Also trims the content cache.
        return cell
    }

    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
        (rowView.view(atColumn: 0) as? TranscriptTableCell)?.unmount()
        trimContentCache()
    }

    func endY(in scroll: NSScrollView) -> CGFloat? {
        guard scroll === self.scroll, scroll.window != nil, !entries.isEmpty else { return nil }
        return table.convert(table.rect(ofRow: entries.count - 1), to: scroll.contentView).maxY
    }
    func clipY(for id: UInt64) -> CGFloat? {
        guard let scroll, scroll.window != nil, let index = indexes[.message(id)] else { return nil }
        return table.convert(table.rect(ofRow: index), to: scroll.contentView).minY
    }
    func viewportOffset(for id: UInt64) -> CGFloat? {
        guard let y = clipY(for: id), let scroll else { return nil }
        return y - scroll.contentView.bounds.minY
    }
    func captureAnchor() -> TranscriptViewportAnchor? {
        guard let scroll, scroll.window != nil else { return nil }
        let bounds = scroll.contentView.bounds
        let visible = table.rows(in: table.convert(bounds, from: scroll.contentView))
        guard visible.location != NSNotFound else { return nil }
        for row in visible.location..<min(entries.count, NSMaxRange(visible)) {
            if case .message(let id) = entries[row].id, let y = clipY(for: id) {
                return TranscriptViewportAnchor(id: id, offset: y - bounds.minY)
            }
        }
        return nil
    }

    func stop() {
        stopped = true
        _ = prewarmGate.bump()
        pending?.cancel()
        pending = nil
        queuedUpdate = nil
        detachController()
        scroll?.windowChanged = nil
        scroll?.viewportChanged = nil
        table.delegate = nil
        table.dataSource = nil
        rowContents.values.forEach { $0.stop() }
        rowContents.removeAll()
        recycledContents.forEach { $0.stop() }
        recycledContents.removeAll()
        componentPool.purge()
    }

    private func detachController() {
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
            self.boundsObserver = nil
        }
        controller?.stop()
        if layout.history.controller === controller { layout.history.controller = nil }
        if layout.history.nativeGeometry === self { layout.history.nativeGeometry = nil }
        if layout.bottomEdge.nativeGeometry === self { layout.bottomEdge.nativeGeometry = nil }
        controller = nil
    }
}


/// Read-only structured history for managed sessions, including pure TUI.
