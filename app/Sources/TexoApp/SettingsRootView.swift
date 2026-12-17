import AppKit
import Combine
import TexoCore

@MainActor
protocol SettingsPart: AnyObject {
    var view: NSView { get }
    func refresh()
    func dispose()
}

extension SettingsPart {
    func dispose() {}
}

@MainActor
enum SettingsKit {
    enum Metrics {
        static let sidebarInnerWidth: CGFloat = 186
        static let sidebarWidth: CGFloat = sidebarInnerWidth + MacShell.inset * 2
        static let headerHeight: CGFloat = 40
        static let windowDefaultSize = NSSize(width: 880, height: 760)
        static let windowMinSize = NSSize(width: 760, height: 600)
        static let pageTopInset = MacSpace.x8
        static let contentMaxWidth: CGFloat = 720
        static let rowVerticalPadding: CGFloat = 10
        static let blockVerticalPadding: CGFloat = 12
        static let groupSpacing: CGFloat = 14
        static let fieldWidth: CGFloat = 260
        static let smallNumberFieldWidth: CGFloat = 90
    }

    static func group(_ title: String, rows: [NSView], footer: String? = nil) -> NSView {
        let stack = ToolKit.group(title, rows: rows)
        guard let footer, !footer.isEmpty else { return stack }
        let note = self.footer(footer)
        (stack as? NSStackView)?.addArrangedSubview(note)
        if let stack = stack as? NSStackView {
            ToolKit.stretchWidth(note, in: stack)
            if stack.arrangedSubviews.count >= 2 { stack.setCustomSpacing(10, after: stack.arrangedSubviews[stack.arrangedSubviews.count - 2]) }
        }
        return stack
    }

    static func localizedLines(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? "" : L10n.tr(String($0)) }
            .joined(separator: "\n")
    }

    static func footerLines(_ lines: [String]) -> NSAttributedString {
        markdown(lines.map { L10n.tr($0) }.joined(separator: "\n"), size: MacType.secondary, color: NativePanePalette.mutedText)
    }

    static func footer(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: "")
        field.attributedStringValue = markdown(localizedLines(text), size: MacType.secondary, color: NativePanePalette.mutedText)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.isSelectable = false
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    static func markdown(_ text: String, size: CGFloat, color: NSColor) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let parts = text.components(separatedBy: "**")
        for (index, part) in parts.enumerated() where !part.isEmpty {
            let bold = index % 2 == 1 && index < parts.count - (parts.count % 2 == 0 ? 1 : 0)
            result.append(NSAttributedString(string: part, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular),
                .foregroundColor: color,
            ]))
        }
        return result
    }

    static func value(_ text: String) -> NSTextField {
        let field = ToolKit.label(text, color: NativePanePalette.mutedText, font: .monospacedSystemFont(ofSize: MacType.code, weight: .regular))
        field.isSelectable = true
        return field
    }

    static func block(_ title: String? = nil, detail: String? = nil, content: NSView) -> NSView {
        var views: [NSView] = []
        if let title { views.append(ToolKit.label(title)) }
        if let detail { views.append(ToolKit.note(detail)) }
        views.append(content)
        let stack = ToolKit.vstack(views, spacing: 4)
        if views.count > 1 { stack.setCustomSpacing(12, after: views[views.count - 2]) }
        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            stack.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: Metrics.blockVerticalPadding),
            stack.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -Metrics.blockVerticalPadding),
        ])
        return wrapper
    }

    static func field(_ value: String, placeholder: String, width: CGFloat? = 240, ascii: Bool = false,
                      id: String? = nil) -> (NSView, SettingsTextField) {
        wrapField(SettingsTextField(), value: value, placeholder: placeholder, width: width, ascii: ascii, id: id)
    }

    static func secureField(_ value: String, placeholder: String, width: CGFloat? = 240, ascii: Bool = false,
                            id: String? = nil) -> (NSView, SettingsSecureField) {
        wrapField(SettingsSecureField(), value: value, placeholder: placeholder, width: width, ascii: ascii, id: id)
    }

    private static func wrapField<Field: SettingsEditableField>(_ field: Field, value: String, placeholder: String,
                                                                width: CGFloat?, ascii: Bool, id: String?) -> (NSView, Field) {
        field.identifier = id.map { NSUserInterfaceItemIdentifier(rawValue: $0) }
        field.ascii = ascii
        field.stringValue = value
        field.placeholderAttributedString = NSAttributedString(string: L10n.tr(placeholder), attributes: [
            .font: NSFont.systemFont(ofSize: MacType.list), .foregroundColor: NativePanePalette.mutedText,
        ])
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: MacType.list)
        field.textColor = NativePanePalette.text
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.translatesAutoresizingMaskIntoConstraints = false
        let box = ToolKit.card(field, insets: NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10))
        box.fillColor = SidebarInk.field
        box.borderColor = SidebarInk.hairline
        box.borderWidth = 1
        box.heightAnchor.constraint(equalToConstant: 30).isActive = true
        if let width { box.widthAnchor.constraint(equalToConstant: width).isActive = true }
        return (box, field)
    }

    static func row(_ title: String, detail: String, control: NSView?) -> (NSView, NSTextField) {
        let note = ToolKit.note(detail)
        let texts = ToolKit.vstack([ToolKit.label(title), note], spacing: 2)
        texts.setContentHuggingPriority(.defaultLow, for: .horizontal)
        var items: [NSView] = [texts]
        if let control {
            control.setContentCompressionResistancePriority(.required, for: .horizontal)
            control.setContentHuggingPriority(.required, for: .horizontal)
            items.append(control)
        }
        let row = ToolKit.hstack(items, spacing: 12)
        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            row.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -10),
        ])
        return (wrapper, note)
    }

    static func card(_ title: String, items: [NSView], footer: String? = nil) -> NSView {
        var parts: [NSView] = [ToolKit.title(title),
                               ToolKit.card(ToolKit.vstack(items, spacing: 0), insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12))]
        if let footer, !footer.isEmpty { parts.append(self.footer(footer)) }
        let stack = ToolKit.vstack(parts, spacing: 8)
        if parts.count == 3 { stack.setCustomSpacing(10, after: parts[1]) }
        return stack
    }

    static func caption(_ text: String, vertical: CGFloat = 8, color: NSColor = NativePanePalette.mutedText) -> NSView {
        let label = ToolKit.label(text, size: MacType.secondary, color: color, wraps: true)
        return padded(label, vertical: vertical)
    }

    static func padded(_ content: NSView, vertical: CGFloat) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: vertical),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -vertical),
        ])
        return box
    }

    static func inset(_ content: NSView, top: CGFloat) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: top),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    static func checkbox(_ title: String, on: Bool, onChange: @escaping (Bool) -> Void) -> NSButton {
        ToolKit.checkbox(title, on: on, onChange: onChange)
    }

    static func toggle(_ on: Bool, label: String, onChange: @escaping (Bool) -> Void) -> NSSwitch {
        ToolKit.toggle(on, label: label, onChange: onChange)
    }
}

@MainActor
protocol SettingsEditableField: NSTextField {
    var onChange: ((String) -> Void)? { get set }
    var onCommit: ((String) -> Void)? { get set }
    var onSubmit: (() -> Void)? { get set }
    var ascii: Bool { get set }
    var editing: Bool { get }
    var programmaticUpdate: Bool { get set }
    func show(_ value: String)
}

extension SettingsEditableField {
    func show(_ value: String) {
        if !editing, currentEditor() == nil, stringValue != value {
            programmaticUpdate = true
            defer { programmaticUpdate = false }
            stringValue = value
        }
    }

    func engageASCIIKeyboardIfNeeded(_ succeeded: Bool) -> Bool {
        if succeeded, ascii { ASCIIKeyboard.engage() }
        return succeeded
    }

    func applyEnabledColor() {
        textColor = isEnabled ? NativePanePalette.text : NativePanePalette.mutedText.withAlphaComponent(0.7)
    }

    func finishEditing(_ obj: Notification) {
        onCommit?(stringValue)
        if (obj.userInfo?["NSTextMovement"] as? Int) == NSTextMovement.return.rawValue { onSubmit?() }
    }
}

@MainActor
final class SettingsTextField: NSTextField, NSTextFieldDelegate, SettingsEditableField {
    var onChange: ((String) -> Void)?
    var onCommit: ((String) -> Void)?
    var onSubmit: (() -> Void)?
    var ascii = false
    private(set) var editing = false
    var programmaticUpdate = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        delegate = self
    }
    required init?(coder: NSCoder) { fatalError() }

    override func becomeFirstResponder() -> Bool {
        engageASCIIKeyboardIfNeeded(super.becomeFirstResponder())
    }

    override var stringValue: String {
        didSet {
            guard !programmaticUpdate, stringValue != oldValue else { return }
            onChange?(stringValue)
        }
    }

    override var isEnabled: Bool {
        didSet { applyEnabledColor() }
    }

    func controlTextDidBeginEditing(_ obj: Notification) { editing = true }
    func controlTextDidChange(_ obj: Notification) { onChange?(stringValue) }
    func controlTextDidEndEditing(_ obj: Notification) {
        editing = false
        finishEditing(obj)
    }
}

@MainActor
final class SettingsSecureField: NSSecureTextField, NSTextFieldDelegate, SettingsEditableField {
    var onChange: ((String) -> Void)?
    var onCommit: ((String) -> Void)?
    var onSubmit: (() -> Void)?
    var ascii = false
    private(set) var editing = false
    var programmaticUpdate = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        delegate = self
    }
    required init?(coder: NSCoder) { fatalError() }

    override func becomeFirstResponder() -> Bool {
        engageASCIIKeyboardIfNeeded(super.becomeFirstResponder())
    }

    override var stringValue: String {
        didSet {
            guard !programmaticUpdate, stringValue != oldValue else { return }
            onChange?(stringValue)
        }
    }

    override var isEnabled: Bool {
        didSet { applyEnabledColor() }
    }

    func controlTextDidBeginEditing(_ obj: Notification) { editing = true }
    func controlTextDidChange(_ obj: Notification) { onChange?(stringValue) }
    func controlTextDidEndEditing(_ obj: Notification) {
        editing = false
        finishEditing(obj)
    }
}

@MainActor
final class SettingsSimplePart: SettingsPart {
    let view: NSView
    private let update: () -> Void
    init(_ view: NSView, update: @escaping () -> Void = {}) {
        self.view = view
        self.update = update
        update()
    }
    func refresh() { update() }
}

@MainActor
final class SettingsRebuildingPart: SettingsPart {
    let view = NSView()
    private let signature: () -> AnyHashable
    var rebuild: () -> NSView
    private var last: AnyHashable?
    var onRebuild: (() -> Void)?

    init(signature: @escaping () -> AnyHashable, build: @escaping () -> NSView) {
        self.signature = signature
        self.rebuild = build
        view.translatesAutoresizingMaskIntoConstraints = false
        refresh()
    }

    func refresh() { refresh(force: false) }

    func refresh(force: Bool) {
        let next = signature()
        guard force || next != last else { return }
        last = next
        var focus: (NSUserInterfaceItemIdentifier, NSRange)?
        if let editor = view.window?.firstResponder as? NSTextView, editor.isFieldEditor,
           let field = editor.delegate as? NSTextField, field.isDescendant(of: view), let id = field.identifier {
            focus = (id, editor.selectedRange)
        }
        view.subviews.forEach { $0.removeFromSuperview() }
        let content = rebuild()
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.topAnchor.constraint(equalTo: view.topAnchor),
            content.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        if let (id, range) = focus, let window = view.window,
           let field = content.descendants(NSTextField.self).first(where: { $0.identifier == id }), field.isEditable {
            window.makeFirstResponder(field)
            field.currentEditor()?.selectedRange = NSRange(location: min(range.location, field.stringValue.utf16.count), length: 0)
        }
        onRebuild?()
    }
}

///
///
@MainActor
final class SettingsRootView: NSView {
    let model: WorkspaceModel
    private let expandSync: Bool
    private(set) var page: SettingsPage
    private static let rightCanvasColor = NSColor(AppTheme.canvas)
    private let rightColumn = NSView()
    private let headerView = HeaderDragView()
    private let headerTitle = ToolKit.label("", size: MacType.title, weight: .semibold)
    private let topFade = ScrollEdgeFadeView(edge: .top)
    private let headerSeparator = ToolKit.divider()
    private let pageView = ToolPageView(insets: NSEdgeInsets(top: SettingsKit.Metrics.pageTopInset, left: 18, bottom: 24, right: 18),
                                        spacing: SettingsKit.Metrics.groupSpacing)
    private let searchField = SidebarSearchField()
    private let noMatchesLabel = ToolKit.label("No matching settings", size: MacType.secondary, color: NativePanePalette.mutedText, wraps: true)
    private var items: [SettingsPage: SidebarItem] = [:]
    private let saveFeedback = NSView()
    private var parts: [SettingsPart] = []
    var partCount: Int { parts.count }
    var displayedHeaderTitle: String { headerTitle.stringValue }
    var visibleSidebarPages: [SettingsPage] {
        SettingsPage.sidebarPages.filter { !(items[$0]?.isHidden ?? true) }
    }
    private var changes: [AnyCancellable] = []
    private var pending = false
    private(set) var visible = true
    private var observed: NSWindow?
    private var tokens: [NSObjectProtocol] = []
    private var keyMonitor: Any?
    private var sidebarTopConstraint: NSLayoutConstraint?
    private var headerHeightConstraint: NSLayoutConstraint?
    private var headerTitleCenterConstraint: NSLayoutConstraint?

    init(model: WorkspaceModel, expandSync: Bool = false, page: SettingsPage? = nil) {
        self.model = model
        self.expandSync = expandSync
        self.page = (page ?? SettingsPage.lastViewed).host
        super.init(frame: NSRect(origin: .zero, size: SettingsKit.Metrics.windowDefaultSize))
        let canvasColor = Self.rightCanvasColor
        rightColumn.wantsLayer = true
        rightColumn.layer?.backgroundColor = canvasColor.cgColor
        rightColumn.translatesAutoresizingMaskIntoConstraints = false
        headerView.translatesAutoresizingMaskIntoConstraints = false
        headerView.addSubview(headerTitle)
        pageView.background = canvasColor
        pageView.limitContentWidth(SettingsKit.Metrics.contentMaxWidth)
        topFade.color = canvasColor
        topFade.translatesAutoresizingMaskIntoConstraints = false

        let sidebar = SidebarBackdrop()
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        var entries: [NSView] = []
        for item in SettingsPage.sidebarPages {
            let view = SidebarItem(page: item) { [weak self] in self?.show(item) }
            items[item] = view
            entries.append(view)
        }
        let list = ToolKit.vstack(entries, spacing: 2)
        noMatchesLabel.isHidden = true
        saveFeedback.translatesAutoresizingMaskIntoConstraints = false
        searchField.onChange = { [weak self] query in self?.applySearch(query) }
        sidebar.addSubview(searchField)
        sidebar.addSubview(list)
        sidebar.addSubview(noMatchesLabel)
        sidebar.addSubview(saveFeedback)

        pageView.translatesAutoresizingMaskIntoConstraints = false
        rightColumn.addSubview(headerView)
        rightColumn.addSubview(pageView)
        rightColumn.addSubview(topFade)
        rightColumn.addSubview(headerSeparator)
        headerSeparator.isHidden = true
        pageView.onScrolledChange = { [weak self] scrolled in self?.headerSeparator.isHidden = !scrolled }
        for view in [sidebar, rightColumn] as [NSView] { addSubview(view) }

        let sideInset = MacShell.inset + 8
        let initialSidebarTop = MacShell.inset + 10
        let sidebarTop = searchField.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: initialSidebarTop)
        let headerHeight = headerView.heightAnchor.constraint(equalToConstant: SettingsKit.Metrics.headerHeight)
        let headerCenter = headerTitle.centerYAnchor.constraint(equalTo: headerView.topAnchor, constant: 20)
        sidebarTopConstraint = sidebarTop
        headerHeightConstraint = headerHeight
        headerTitleCenterConstraint = headerCenter

        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: Self.sidebarWidth),
            searchField.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: sideInset),
            searchField.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -sideInset),
            sidebarTop,
            list.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: sideInset),
            list.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -sideInset),
            list.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            noMatchesLabel.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: sideInset + 8),
            noMatchesLabel.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -(sideInset + 8)),
            noMatchesLabel.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 14),
            saveFeedback.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: sideInset),
            saveFeedback.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -(MacShell.inset + 4)),
            saveFeedback.heightAnchor.constraint(equalToConstant: 24),
            saveFeedback.widthAnchor.constraint(equalToConstant: 24),
            rightColumn.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            rightColumn.trailingAnchor.constraint(equalTo: trailingAnchor),
            rightColumn.topAnchor.constraint(equalTo: topAnchor),
            rightColumn.bottomAnchor.constraint(equalTo: bottomAnchor),
            headerView.leadingAnchor.constraint(equalTo: rightColumn.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: rightColumn.trailingAnchor),
            headerView.topAnchor.constraint(equalTo: rightColumn.topAnchor),
            headerHeight,
            headerTitle.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 18),
            headerTitle.trailingAnchor.constraint(lessThanOrEqualTo: headerView.trailingAnchor, constant: -18),
            headerCenter,
            pageView.leadingAnchor.constraint(equalTo: rightColumn.leadingAnchor),
            pageView.trailingAnchor.constraint(equalTo: rightColumn.trailingAnchor),
            pageView.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            pageView.bottomAnchor.constraint(equalTo: rightColumn.bottomAnchor),
            topFade.leadingAnchor.constraint(equalTo: pageView.leadingAnchor),
            topFade.trailingAnchor.constraint(equalTo: pageView.trailingAnchor),
            topFade.topAnchor.constraint(equalTo: pageView.topAnchor),
            topFade.heightAnchor.constraint(equalToConstant: SettingsKit.Metrics.pageTopInset),
            headerSeparator.leadingAnchor.constraint(equalTo: rightColumn.leadingAnchor),
            headerSeparator.trailingAnchor.constraint(equalTo: rightColumn.trailingAnchor),
            headerSeparator.bottomAnchor.constraint(equalTo: headerView.bottomAnchor),
        ])
        subscribe()
        takeRequestedPage()
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            rightColumn.layer?.backgroundColor = Self.rightCanvasColor.cgColor
        }
        topFade.color = Self.rightCanvasColor
        pageView.background = Self.rightCanvasColor
    }

    override func layout() {
        super.layout()
        if let window, window.styleMask.contains(.titled) {
            WindowButtons.align(in: window, to: SettingsKit.Metrics.headerHeight)
        }
    }

    static var sidebarWidth: CGFloat { SettingsKit.Metrics.sidebarWidth }


    func show(_ next: SettingsPage) {
        let target = next.host
        guard target != page else { return }
        page = target
        SettingsPage.lastViewed = target
        build()
    }

    func applySearch(_ query: String) {
        if searchField.query != query { searchField.setQuery(query) }
        var firstVisible: SettingsPage?
        for item in SettingsPage.sidebarPages {
            let matches = item.matches(query)
            items[item]?.isHidden = !matches
            if matches, firstVisible == nil { firstVisible = item }
        }
        noMatchesLabel.isHidden = firstVisible != nil
        if let firstVisible, items[page]?.isHidden == true { show(firstVisible) }
    }

    private func stepPage(delta: Int) {
        let pages = visibleSidebarPages
        guard let index = pages.firstIndex(of: page) else { return }
        let next = index + delta
        guard pages.indices.contains(next) else { return }
        show(pages[next])
    }

    private func takeRequestedPage() {
        guard let requested = model.requestedSettingsPage else { return }
        model.requestedSettingsPage = nil
        page = requested.host
    }

    private func build() {
        for (item, view) in items { view.selected = item == page }
        headerTitle.stringValue = L10n.tr(page.title)
        parts.forEach { $0.dispose() }
        guard visible else { parts = []; pageView.setContent([]); return }
        parts = SettingsPages.parts(for: page, model: model, expandSync: expandSync)
        pageView.setContent(parts.map(\.view))
        pageView.scrollToTop()
        renderSaveFeedback()
        SettingsBodyCounter.page += 1
    }


    private func subscribe() {
        var publishers: [AnyPublisher<Void, Never>] = [
            model.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            AgentTools.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            model.sync.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            model.appUpdate.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
        ]
        publishers.append(DiagnosticSummaryService.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher())
        changes = publishers.map { publisher in
            publisher.sink { [weak self] in self?.scheduleRefresh() }
        }
    }

    private func scheduleRefresh() {
        guard visible, !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pending = false
                self.refresh()
            }
        }
    }

    private func refresh() {
        guard visible else { return }
        if model.requestedSettingsPage != nil {
            let before = page
            takeRequestedPage()
            if page != before { SettingsPage.lastViewed = page; build(); return }
        }
        SettingsBodyCounter.page += 1
        parts.forEach { $0.refresh() }
        renderSaveFeedback()
    }

    private func renderSaveFeedback() {
        saveFeedback.subviews.forEach { $0.removeFromSuperview() }
        let model = model
        let button = ToolKit.feedbackButton(
            title: "Settings not saved yet", error: model.settingsSaveError,
            recoveryTitle: model.settingsSaveCanFence ? "Archive Original Request" : "Reapply",
            recover: { if model.settingsSaveCanFence { model.fenceSettingsRequest() } else { model.reapplySettingsDraft() } })
        saveFeedback.addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: saveFeedback.leadingAnchor),
            button.topAnchor.constraint(equalTo: saveFeedback.topAnchor),
        ])
    }


    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        guard let window else {
            tokens.forEach(center.removeObserver)
            tokens = []
            observed = nil
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
            return
        }
        guard window !== observed else { return }
        tokens.forEach(center.removeObserver)
        observed = window
        applySettingsChrome(to: window)
        installKeyMonitor()
        tokens = [
            center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setVisible(false) }
            },
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    self?.setVisible(true)
                    if let window, window.styleMask.contains(.titled) {
                        WindowButtons.align(in: window, to: SettingsKit.Metrics.headerHeight)
                    }
                }
            },
            center.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated {
                    if let window, window.styleMask.contains(.titled) {
                        WindowButtons.align(in: window, to: SettingsKit.Metrics.headerHeight)
                    }
                }
            },
            center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let window, window.isVisible, window.occlusionState.contains(.visible) else { return }
                    self?.setVisible(true)
                }
            },
        ]
    }

    private func setVisible(_ on: Bool) {
        guard on != visible else { return }
        visible = on
        if on { takeRequestedPage() }
        build()
    }

    private func applySettingsChrome(to window: NSWindow) {
        ToolWindow.applyChrome(to: window)
        window.standardWindowButton(.miniaturizeButton)?.isEnabled = false
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        let titled = window.styleMask.contains(.titled)
        sidebarTopConstraint?.constant = titled ? 48 : MacShell.inset + 10
        headerHeightConstraint?.constant = titled ? MacShell.inset + SettingsKit.Metrics.headerHeight : SettingsKit.Metrics.headerHeight
        headerTitleCenterConstraint?.constant = (titled ? MacShell.inset : 0) + SettingsKit.Metrics.headerHeight / 2
        if titled {
            let previousSize = window.contentView?.bounds.size
            if !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
                if let previousSize, previousSize.width >= SettingsKit.Metrics.windowMinSize.width,
                   previousSize.height >= SettingsKit.Metrics.windowMinSize.height {
                    window.setContentSize(previousSize)
                }
            }
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.backgroundColor = NSColor(AppTheme.canvas)
            WindowButtons.align(in: window, to: SettingsKit.Metrics.headerHeight)
            DispatchQueue.main.async { [weak window] in
                guard let window, window.styleMask.contains(.titled) else { return }
                WindowButtons.align(in: window, to: SettingsKit.Metrics.headerHeight)
            }
        }
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.observed, event.window === window,
                  window.attachedSheet == nil else { return event }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard mods.isEmpty else { return event }
            if event.keyCode == 53 {
                if !self.searchField.query.isEmpty {
                    self.applySearch("")
                    if self.searchField.isEditing { window.makeFirstResponder(nil) }
                    return nil
                }
                if !(window.firstResponder is NSText) {
                    window.performClose(nil)
                    return nil
                }
            } else if event.keyCode == 125 || event.keyCode == 126 {
                if !(window.firstResponder is NSText) || self.searchField.isEditing {
                    self.stepPage(delta: event.keyCode == 125 ? 1 : -1)
                    return nil
                }
            }
            return event
        }
    }


    private final class HeaderDragView: NSView {
        override var isFlipped: Bool { true }
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }

    private final class SidebarBackdrop: NSView {
        private let plate: MacGlassPlate? = MacShell.glass ? MacGlassPlate(cornerRadius: MacShell.sidebarRadius) : nil

        init() {
            super.init(frame: .zero)
            if let plate { addSubview(plate) }
        }
        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }
        override func layout() {
            super.layout()
            plate?.frame = bounds.insetBy(dx: MacShell.inset, dy: MacShell.inset)
        }
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
        override func draw(_ dirtyRect: NSRect) {
            NSColor(AppTheme.canvas).setFill()
            bounds.fill()
            guard plate == nil else { return }
            let card = bounds.insetBy(dx: MacShell.inset, dy: MacShell.inset)
            let path = NSBezierPath(roundedRect: card, xRadius: MacShell.sidebarRadius, yRadius: MacShell.sidebarRadius)
            SidebarInk.sidebar.setFill()
            path.fill()
            NSColor(AppTheme.shellEdge).setStroke()
            path.lineWidth = MacLine.hairline
            path.stroke()
        }
    }

    @MainActor
    private final class SidebarSearchField: NSView, NSTextFieldDelegate {
        private let field = NSTextField()
        private let clearButton = ClearButton()
        var onChange: ((String) -> Void)?
        var query: String { field.stringValue }
        var isEditing: Bool { field.currentEditor() != nil }

        init() {
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
            heightAnchor.constraint(equalToConstant: 28).isActive = true

            let box = NativeSurfaceView(frame: .zero)
            box.fillColor = SidebarInk.field
            box.borderColor = SidebarInk.hairline
            box.borderWidth = MacLine.hairline
            box.cornerRadius = MacRadius.medium
            box.translatesAutoresizingMaskIntoConstraints = false

            let lens = ToolKit.icon("magnifyingglass", size: MacType.secondary, color: NativePanePalette.mutedText)
            lens.setContentCompressionResistancePriority(.required, for: .horizontal)
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.font = .systemFont(ofSize: MacType.list)
            field.textColor = NativePanePalette.text
            field.placeholderAttributedString = NSAttributedString(string: L10n.tr("Search"), attributes: [
                .font: NSFont.systemFont(ofSize: MacType.list), .foregroundColor: NativePanePalette.mutedText,
            ])
            field.cell?.isScrollable = true
            field.cell?.wraps = false
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.delegate = self
            field.translatesAutoresizingMaskIntoConstraints = false

            clearButton.isHidden = true
            clearButton.onTap = { [weak self] in
                self?.setQuery("")
                self?.onChange?("")
            }

            addSubview(box)
            box.addSubview(lens)
            box.addSubview(field)
            box.addSubview(clearButton)
            NSLayoutConstraint.activate([
                box.leadingAnchor.constraint(equalTo: leadingAnchor),
                box.trailingAnchor.constraint(equalTo: trailingAnchor),
                box.topAnchor.constraint(equalTo: topAnchor),
                box.bottomAnchor.constraint(equalTo: bottomAnchor),
                lens.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
                lens.centerYAnchor.constraint(equalTo: box.centerYAnchor),
                field.leadingAnchor.constraint(equalTo: lens.trailingAnchor, constant: 6),
                field.centerYAnchor.constraint(equalTo: box.centerYAnchor),
                clearButton.leadingAnchor.constraint(equalTo: field.trailingAnchor, constant: 4),
                clearButton.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -6),
                clearButton.centerYAnchor.constraint(equalTo: box.centerYAnchor),
                clearButton.widthAnchor.constraint(equalToConstant: 16),
                clearButton.heightAnchor.constraint(equalToConstant: 16),
            ])
        }
        required init?(coder: NSCoder) { fatalError() }

        func setQuery(_ value: String) {
            field.stringValue = value
            clearButton.isHidden = value.isEmpty
        }

        func controlTextDidChange(_ obj: Notification) {
            clearButton.isHidden = field.stringValue.isEmpty
            onChange?(field.stringValue)
        }

        private final class ClearButton: NSView {
            var onTap: (() -> Void)?
            private let iconView = NSImageView()
            private var tracking: NSTrackingArea?

            init() {
                super.init(frame: .zero)
                translatesAutoresizingMaskIntoConstraints = false
                iconView.image = NativePanePalette.symbol("xmark.circle.fill", size: MacType.secondary)
                iconView.contentTintColor = NativePanePalette.mutedText
                iconView.translatesAutoresizingMaskIntoConstraints = false
                addSubview(iconView)
                NSLayoutConstraint.activate([
                    iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
                    iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
                ])
                setAccessibilityElement(true)
                setAccessibilityRole(.button)
                setAccessibilityLabel(L10n.tr("Clear"))
            }
            required init?(coder: NSCoder) { fatalError() }

            override func isAccessibilityElement() -> Bool { true }
            override func accessibilityPerformPress() -> Bool { onTap?(); return true }
            override func updateTrackingAreas() {
                super.updateTrackingAreas()
                if let tracking { removeTrackingArea(tracking) }
                let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
                addTrackingArea(area)
                tracking = area
            }
            override func mouseEntered(with event: NSEvent) { iconView.contentTintColor = NativePanePalette.text }
            override func mouseExited(with event: NSEvent) { iconView.contentTintColor = NativePanePalette.mutedText }
            override func mouseDown(with event: NSEvent) {}
            override func mouseUp(with event: NSEvent) {
                if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap?() }
            }
        }
    }

    final class SidebarItem: NSView {
        let page: SettingsPage
        private let onTap: () -> Void
        private var hovered = false
        private var tracking: NSTrackingArea?
        var selected = false {
            didSet { needsDisplay = true; setAccessibilitySelected(selected) }
        }

        init(page: SettingsPage, onTap: @escaping () -> Void) {
            self.page = page
            self.onTap = onTap
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
            heightAnchor.constraint(equalToConstant: MacControl.large).isActive = true
            let badge = NativeSurfaceView(frame: .zero)
            badge.fillColor = NSColor(page.swatch)
            badge.cornerRadius = MacRadius.small
            badge.translatesAutoresizingMaskIntoConstraints = false
            let icon = NSImageView()
            let symbol = NSImage(systemSymbolName: page.symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: MacType.caption, weight: .semibold))
            icon.image = symbol
            icon.contentTintColor = .white
            icon.imageScaling = .scaleProportionallyDown
            icon.translatesAutoresizingMaskIntoConstraints = false
            badge.addSubview(icon)
            let title = ToolKit.label(page.title)
            title.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let row = ToolKit.hstack([badge, title], spacing: 8)
            addSubview(row)
            NSLayoutConstraint.activate([
                badge.widthAnchor.constraint(equalToConstant: 18),
                badge.heightAnchor.constraint(equalToConstant: 18),
                icon.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
                icon.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
                row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                row.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel(L10n.tr(page.title))
        }
        required init?(coder: NSCoder) { fatalError() }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityPerformPress() -> Bool { onTap(); return true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            tracking = area
        }

        override func mouseEntered(with event: NSEvent) {
            hovered = true
            needsDisplay = true
        }

        override func mouseExited(with event: NSEvent) {
            hovered = false
            needsDisplay = true
        }

        override func mouseDown(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) {
            if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap() }
        }

        override func draw(_ dirtyRect: NSRect) {
            if selected {
                SidebarInk.surfaceSelected.setFill()
                NSBezierPath(roundedRect: bounds, xRadius: MacRadius.medium, yRadius: MacRadius.medium).fill()
                SidebarInk.selectionRail.setFill()
                let railRadius = MacLine.rail / 2
                NSBezierPath(roundedRect: NSRect(x: 2, y: 6, width: MacLine.rail, height: max(0, bounds.height - 12)),
                             xRadius: railRadius, yRadius: railRadius).fill()
            } else if hovered {
                SidebarInk.surfaceHover.setFill()
                NSBezierPath(roundedRect: bounds, xRadius: MacRadius.medium, yRadius: MacRadius.medium).fill()
            }
        }
    }
}

@MainActor
enum SettingsPages {
    static func parts(for page: SettingsPage, model: WorkspaceModel, expandSync: Bool) -> [SettingsPart] {
        switch page {
        case .general:
            return [
                appearance(model),
                SettingsSections.language(),
                power(model),
                isolation(model),
            ]
        case .sessions:
            return [
                AgentOrderSettingsPart(model: model),
                AgentToolsSettingsPart(),
            ]
        case .texoAgent:
            return [
                CtxAgentSettingsPart(model: model),
                CtxAgentRemoteSettingsPart(model: model),
            ]
        case .web:
            return [HomePagePart(model: model), media(model),
                    WebProfilesPart(model: model), PasswordsPart(model: model)]
        case .profiles, .passwords, .remotes:
            return []
        case .sync:
            return [SyncSettingsPart(model: model, expanded: expandSync),
                    RemotesSettingsPart(model: model)]
        case .archive:
            return [ArchiveSettingsPart(model: model)]
        case .about:
            var parts: [SettingsPart] = [version(model),
                                         SettingsSections.macUpdate(model.appUpdate),
                                         SettingsSections.diagnostics(.shared, signedIn: { model.sync.account != nil })]
            if ProductTelemetry.eligible { parts.append(telemetry(model)) }
            return parts
        }
    }


    static func appearance(_ model: WorkspaceModel) -> SettingsPart {
        let cases = AppAppearance.allCases
        let picker = ToolKit.segmented(cases.map(\.label), selected: cases.firstIndex(of: model.settings.appearance) ?? 0,
                                       equalWidths: true) { index in
            model.settings.appearance = cases[index]
        }
        let view = ToolKit.group("Appearance", rows: [
            ToolKit.row(
                "Theme", detail: "Match macOS appearance automatically, or choose Light or Dark. Applies to terminals and web tabs.", control: picker),
        ])
        return SettingsSimplePart(view) {
            picker.selectedSegment = cases.firstIndex(of: model.settings.appearance) ?? 0
        }
    }

    static func power(_ model: WorkspaceModel) -> SettingsPart {
        let toggle = SettingsKit.toggle(model.settings.preventSystemSleep, label: "Prevent Mac from Sleeping") {
            model.settings.preventSystemSleep = $0
        }
        let view = ToolKit.group("Power", rows: [ToolKit.row(
            "Prevent Mac from Sleeping",
            detail: "Prevents idle sleep while Texo is open so local sessions and scheduled tasks stay active. Locking the screen, closing the lid, or choosing Sleep still works normally.",
            control: toggle)])
        return SettingsSimplePart(view) { toggle.state = model.settings.preventSystemSleep ? .on : .off }
    }

    static func isolation(_ model: WorkspaceModel) -> SettingsPart {
        let cases = IsolationMode.allCases
        let picker = ToolKit.segmented(cases.map(\.label), selected: cases.firstIndex(of: model.settings.isolationMode) ?? 0,
                                       equalWidths: true) { index in
            model.settings.isolationMode = cases[index]
        }
        let toggle = SettingsKit.toggle(model.settings.isolateNewSessionsByDefault, label: "Isolate New Sessions by Default") {
            model.settings.isolateNewSessionsByDefault = $0
        }
        let view = ToolKit.group("Workspace Isolation", rows: [
            ToolKit.row(
                "Isolation Method",
                detail: "CoW Copy clones folders instantly without creating Git branches. Git Worktree shares the repository’s Git history.",
                control: picker),
            ToolKit.row(
                "Isolate New Sessions by Default",
                detail: "Creates a separate workspace for new Agent and terminal sessions in bound projects. You can still override this per session.",
                control: toggle),
        ])
        return SettingsSimplePart(view) {
            picker.selectedSegment = cases.firstIndex(of: model.settings.isolationMode) ?? 0
            toggle.state = model.settings.isolateNewSessionsByDefault ? .on : .off
        }
    }


    static func media(_ model: WorkspaceModel) -> SettingsPart {
        let pip = SettingsKit.toggle(model.settings.webAutoPictureInPicture, label: "Automatic Picture in Picture") {
            model.settings.webAutoPictureInPicture = $0
        }
        let options: [(value: Int, title: String)] = [(0, "Never"), (15, "After 15 minutes"), (30, "After 30 minutes"), (60, "After 1 hour"), (180, "After 3 hours")]
        let holder = NSView()
        holder.translatesAutoresizingMaskIntoConstraints = false
        let (idleRow, idleNote) = SettingsKit.row("Reclaim Idle Tabs", detail: idleExplanation(model), control: holder)
        var shown: Int?
        let view = ToolKit.group("Video and Memory", rows: [
            ToolKit.row("Automatic Picture in Picture", detail: "Moves playing videos with audio into a floating window when you switch tabs.", control: pip),
            idleRow,
        ])
        return SettingsSimplePart(view) {
            pip.state = model.settings.webAutoPictureInPicture ? .on : .off
            let minutes = model.settings.webIdleMinutes
            if shown != minutes {
                shown = minutes
                holder.subviews.forEach { $0.removeFromSuperview() }
                let menu = ToolKit.choiceMenu(options.map { ($0.title, true) },
                                              selected: options.firstIndex { $0.value == minutes } ?? -1) { index in
                    model.settings.webIdleMinutes = options[index].value
                }
                holder.addSubview(menu)
                NSLayoutConstraint.activate([
                    menu.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
                    menu.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
                    menu.topAnchor.constraint(equalTo: holder.topAnchor),
                    menu.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
                ])
                idleNote.stringValue = L10n.tr(idleExplanation(model))
            }
        }
    }

    static func idleExplanation(_ model: WorkspaceModel) -> String {
        guard model.settings.webIdleTimeout != nil else { return "Keeps inactive tabs in memory until closed." }
        return "Unloads inactive tabs to save memory and restores them when you return. Playing or loading tabs are unaffected."
    }


    static func version(_ model: WorkspaceModel) -> SettingsPart {
        SettingsRebuildingPart(signature: {
            [model.brokerBuild ?? "", "\(staleSessionCount(model))"] as [String]
        }) {
            var rows: [NSView] = [
                ToolKit.row(Build.productName, control: SettingsKit.value(Build.displayVersion)),
                ToolKit.row("Texo Core", detail: "Background service that manages sessions.", control: SettingsKit.value(model.brokerBuild ?? "Unknown")),
            ]
            let stale = staleSessionCount(model)
            if stale > 0 {
                rows.append(ToolKit.row("Legacy Session", detail: "Started by an earlier Core version. Close and reopen the tab to switch without interrupting other sessions.",
                                        control: SettingsKit.value(L10n.tr("%lld items", stale))))
            }
            return SettingsKit.group("Version", rows: rows, footer: versionExplanation(model))
        }
    }

    static func staleSessionCount(_ model: WorkspaceModel) -> Int {
        model.sessions.filter { !$0.isTUIViewHelper && $0.hostIsStale() }.count
    }

    static func versionExplanation(_ model: WorkspaceModel) -> String? {
        guard let build = model.brokerBuild, !Build.compatible(build, Build.coreSHA) else { return nil }
        return L10n.tr("The app and Core versions differ. Another Core process is using the connection. See %@/broker.log.", Paths.logDir())
    }

    static func telemetry(_ model: WorkspaceModel) -> SettingsPart {
        let toggle = SettingsKit.toggle(model.settings.telemetryEnabled == true, label: "Help Improve Texo") {
            model.settings.telemetryEnabled = $0
        }
        let view = ToolKit.group("Analytics & Crash Reports", rows: [ToolKit.row(
            "Help Improve Texo",
            detail: "Shares anonymous usage metrics, OS version, and crash locations. Conversations, commands, URLs, file paths, and accounts are never sent. Turning this off clears unsent records.",
            control: toggle)])
        return SettingsSimplePart(view) { toggle.state = model.settings.telemetryEnabled == true ? .on : .off }
    }
}

@MainActor
final class HomePagePart: SettingsPart {
    let view: NSView
    private let model: WorkspaceModel
    private let field: SettingsTextField
    private let detail: NSTextField
    private let actions = NSStackView()
    private var undo: String?
    private var undoExpiry: DispatchWorkItem?
    private var actionsSignature: [String] = []

    init(model: WorkspaceModel) {
        self.model = model
        let (box, field) = SettingsKit.field(model.settings.homePage, placeholder: "Leave empty to open a blank page", width: 260, ascii: true)
        self.field = field
        detail = ToolKit.note("")
        actions.orientation = .horizontal
        actions.spacing = 8
        actions.translatesAutoresizingMaskIntoConstraints = false
        let control = ToolKit.vstack([box, actions], spacing: 8, stretch: false)
        control.alignment = .trailing
        control.setHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        let texts = ToolKit.vstack([ToolKit.label("Home Page"), detail], spacing: 2)
        texts.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = ToolKit.hstack([texts, control], spacing: 12)
        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            row.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -10),
        ])
        view = ToolKit.group("New Tab", rows: [wrapper])
        field.onCommit = { [weak self] _ in self?.commit() }
        field.onChange = { [weak self] _ in self?.renderActions() }
        refresh()
    }

    func refresh() {
        field.show(model.settings.homePage)
        if let resolved = model.settings.newTabURL {
            detail.stringValue = L10n.tr("Press ⇧⌘T and then Return to open %@.", resolved)
        } else {
            detail.stringValue = L10n.tr("Press ⇧⌘T to open a new tab. When a home page is set, pressing Return opens it directly.")
        }
        renderActions()
    }

    private var currentPageURL: String? {
        guard let url = model.selectedSession?.url, url != WebAddress.blank else { return nil }
        return url
    }

    private func renderActions() {
        let signature = [field.stringValue.isEmpty ? "empty" : "text", undo.map { "undo:" + $0 } ?? "", currentPageURL ?? ""]
        guard signature != actionsSignature else { return }
        actionsSignature = signature
        actions.arrangedSubviews.forEach { actions.removeArrangedSubview($0); $0.removeFromSuperview() }
        actions.addArrangedSubview(ToolKit.spacer())
        let clear = Self.small("Clear") { [weak self] in self?.replace(with: "") }
        clear.isEnabled = !field.stringValue.isEmpty
        actions.addArrangedSubview(clear)
        if let previous = undo {
            let undoButton = Self.small("Undo") { [weak self] in self?.replace(with: previous, undoable: false) }
            undoButton.toolTip = L10n.tr("Revert to %@", previous.isEmpty ? L10n.tr("Blank Page") : previous)
            actions.addArrangedSubview(undoButton)
        }
        let current = Self.small("Use Current Page") { [weak self] in
            guard let self, let url = self.currentPageURL else { return }
            self.replace(with: url)
        }
        current.isEnabled = currentPageURL != nil
        current.toolTip = currentPageURL ?? L10n.tr("Select a web tab in the sidebar first")
        actions.addArrangedSubview(current)
    }

    static func small(_ title: String, action: @escaping () -> Void) -> NativeCustomButton {
        ToolKit.button(title, .secondary, action: action)
    }

    private func replace(with value: String, undoable: Bool = true) {
        let previous = field.stringValue
        guard previous != value else { return }
        field.stringValue = value
        commit()
        undoExpiry?.cancel()
        undo = undoable ? previous : nil
        if undoable {
            let expiry = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.undo = nil
                    self?.renderActions()
                }
            }
            undoExpiry = expiry
            DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: expiry)
        }
        renderActions()
    }

    private func commit() {
        let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if field.stringValue != trimmed { field.stringValue = trimmed }
        guard trimmed != model.settings.homePage else { return }
        model.settings.homePage = trimmed
    }
}
