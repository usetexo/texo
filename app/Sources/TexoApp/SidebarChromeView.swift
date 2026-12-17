import AppKit
import Combine
import SwiftUI
import TexoCore

///
///
@MainActor
final class SidebarListAreaView: NSView {
    static let topGap: CGFloat = 2

    private let model: WorkspaceModel
    private let coordinator: SidebarNativeListCoordinator
    private let island = ContextMenuIsland()
    private let scrollEdge = NativeSurfaceView(frame: .zero)
    private var scrollToken: NSObjectProtocol?
    private var targeted = false { didSet { if targeted != oldValue { needsDisplay = true } } }

    init(model: WorkspaceModel, window: WindowState) {
        self.model = model
        let presentation = SidebarListViewModel(model: model, window: window)
        let coordinator = SidebarNativeListCoordinator(model: model, window: window)
        coordinator.menuProvider = { [model, window] item in
            SidebarNativeMenus.menu(for: item, model: model, window: window)
        }
        coordinator.bind(presentation)
        self.coordinator = coordinator
        super.init(frame: NSRect(x: 0, y: 0, width: 264, height: 400))

        let scroll = coordinator.scroll
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        scrollEdge.fillColor = SidebarInk.hairline
        scrollEdge.isHidden = true
        scrollEdge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollEdge)
        island.catchAll = true
        island.build = {
            SnapshotMenu(of: SidebarNativeMenus.creationMenu(model: model, folder: nil, window: window))
        }
        island.translatesAutoresizingMaskIntoConstraints = false
        addSubview(island)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: Self.topGap),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollEdge.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollEdge.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollEdge.topAnchor.constraint(equalTo: scroll.topAnchor),
            scrollEdge.heightAnchor.constraint(equalToConstant: 0.5),
            island.leadingAnchor.constraint(equalTo: leadingAnchor),
            island.trailingAnchor.constraint(equalTo: trailingAnchor),
            island.topAnchor.constraint(equalTo: topAnchor),
            island.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        registerForDraggedTypes([.string, .fileURL])
        let clip = scroll.contentView
        clip.postsBoundsChangedNotifications = true
        scrollToken = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncScrollEdge() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func stop() {
        if let scrollToken { NotificationCenter.default.removeObserver(scrollToken) }
        scrollToken = nil
        coordinator.stop()
    }

    private func syncScrollEdge() {
        let atTop = coordinator.scroll.contentView.bounds.minY <= 0.5
        if scrollEdge.isHidden != atTop { scrollEdge.isHidden = atTop }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard targeted else { return }
        SidebarInk.accent.withAlphaComponent(0.12).setFill()
        bounds.fill()
    }

    static func droppedDirectory(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = trimmed.hasPrefix("file://") ? URL(string: trimmed) : trimmed.hasPrefix("/") ? URL(fileURLWithPath: trimmed) : nil
        guard let url, url.isFileURL else { return nil }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue ? url : nil
    }

    private func accepts(_ info: NSDraggingInfo) -> Bool {
        let board = info.draggingPasteboard
        return board.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            || board.canReadObject(forClasses: [NSString.self], options: nil)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        targeted = accepts(sender)
        return targeted ? .move : []
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { targeted ? .move : [] }
    override func draggingExited(_ sender: NSDraggingInfo?) { targeted = false }
    override func draggingEnded(_ sender: NSDraggingInfo) { targeted = false }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        targeted = false
        let board = sender.draggingPasteboard
        let texts = board.readObjects(forClasses: [NSString.self], options: nil) as? [String] ?? []
        if let payload = texts.first.flatMap(DragPayload.init(text:)) {
            model.drop(payload, onto: nil, slot: .into)
            return true
        }
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { return model.openProjects(dropped: urls) }
        return model.openProjects(dropped: texts.compactMap(Self.droppedDirectory))
    }
}

///
///
@MainActor
final class SidebarChromeView: NSView {
    private let model: WorkspaceModel
    private let windowState: WindowState
    private let placement: AttentionInboxPlacement
    private let presentation: SidebarChromeViewModel
    private var changes: AnyCancellable?
    private var snapshot: SidebarChromeSnapshot?

    private let stack = NSStackView()
    private let topBar: SidebarTopBarView?
    private let newEntry: SidebarNewEntryView
    private let controlsRow = NSView()
    private let search = NativeSidebarSearch(frame: .zero)
    private let filterButton: SidebarTopBarView
    private var showsSearch = false
    private let list: NSView
    private let listArea: SidebarListAreaView?
    private let agentTools = AgentToolsBarView()
    private let workspaceBar: WorkspaceBarView?
    private var inbox: NativeInboxButton?
    private var inboxPopover: NSPopover?
    private var tagSheet: NSPanel?

    init(model: WorkspaceModel, window: WindowState, attentionPlacement: AttentionInboxPlacement = .hidden) {
        self.model = model
        self.windowState = window
        self.placement = attentionPlacement
        presentation = SidebarChromeViewModel(model: model, window: window)
        topBar = SidebarView.skipped.contains("topbar") ? nil : SidebarTopBarView(model: model, window: window)
        filterButton = SidebarTopBarView(model: model, window: window, onlyFilterMenu: true)
        newEntry = SidebarNewEntryView(model: model, window: window)
        if SidebarNativeList.enabled {
            let area = SidebarListAreaView(model: model, window: window)
            listArea = area
            list = area
        } else {
            listArea = nil
            list = NSHostingView(rootView: SidebarList(model: model, window: window).environment(\.windowState, window))
        }
        workspaceBar = SidebarView.skipped.contains("wsbar") ? nil : WorkspaceBarView(model: model, window: window)
        super.init(frame: NSRect(x: 0, y: 0, width: 264, height: 600))

        buildControlsRow()
        var views: [NSView] = []
        if let topBar { views.append(topBar) }
        views.append(newEntry)
        if placement == .firstRow || placement == .centeredRow { views.append(makeInbox(centered: placement == .centeredRow)) }
        views.append(controlsRow)
        if placement == .aboveList { views.append(makeInbox()) }
        views.append(list)
        views.append(agentTools)
        let rule = NativeSurfaceView(frame: .zero)
        rule.fillColor = SidebarInk.hairline
        rule.translatesAutoresizingMaskIntoConstraints = false
        rule.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
        views.append(rule)
        if let workspaceBar { views.append(workspaceBar) }

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.distribution = .fill
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        views.forEach { stack.addArrangedSubview($0); ToolKit.stretchWidth($0, in: stack) }
        list.setContentHuggingPriority(.init(1), for: .vertical)
        list.setContentCompressionResistancePriority(.init(1), for: .vertical)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        if placement == .floatingMiddle {
            let entry = makeInbox(centered: true, floating: true)
            addSubview(entry)
            NSLayoutConstraint.activate([
                entry.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
                entry.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
                entry.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        changes = presentation.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.apply() } }
        }
        apply()
    }
    required init?(coder: NSCoder) { fatalError() }

    func stop() {
        changes = nil
        listArea?.stop()
    }

    override func draw(_ dirtyRect: NSRect) {
        if MacShell.glass { return }
        SidebarInk.sidebar.setFill()
        bounds.fill()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { syncTagSheet() }
    }


    private func buildControlsRow() {
        search.translatesAutoresizingMaskIntoConstraints = false
        filterButton.translatesAutoresizingMaskIntoConstraints = false
        controlsRow.translatesAutoresizingMaskIntoConstraints = false
        controlsRow.addSubview(search)
        controlsRow.addSubview(filterButton)
        NSLayoutConstraint.activate([
            search.leadingAnchor.constraint(equalTo: controlsRow.leadingAnchor),
            search.topAnchor.constraint(equalTo: controlsRow.topAnchor),
            search.bottomAnchor.constraint(equalTo: controlsRow.bottomAnchor),
            filterButton.leadingAnchor.constraint(equalTo: search.trailingAnchor, constant: 4),
            filterButton.trailingAnchor.constraint(equalTo: controlsRow.trailingAnchor, constant: -10),
            filterButton.centerYAnchor.constraint(equalTo: controlsRow.centerYAnchor),
        ])
        let model = model, window = windowState
        search.edit = { text in
            var filter = model.filter(in: window)
            filter.text = text
            model.setFilter(filter, in: window)
        }
        search.close = { [weak self] in
            self?.showsSearch = false
            self?.layoutControls()
        }
        controlsRow.isHidden = true
    }

    private func layoutControls() {
        guard let snapshot else { return }
        controlsRow.isHidden = !(showsSearch || !snapshot.controls.text.isEmpty)
        if !controlsRow.isHidden {
            search.configure(text: snapshot.controls.text, focus: showsSearch, request: snapshot.controls.searchFocusRequests)
        }
    }


    private func makeInbox(centered: Bool = false, floating: Bool = false) -> NSView {
        let button = NativeInboxButton(frame: .zero)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.configure(counts: InboxCounts(), elsewhere: 0, centered: centered, floating: floating)
        button.open = { [weak self, weak button] in
            guard let self, let button else { return }
            self.toggleInbox(from: button)
        }
        inbox = button
        return button
    }

    private func toggleInbox(from button: NSView) {
        if let inboxPopover, inboxPopover.isShown { inboxPopover.close(); return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: AttentionInboxView(model: model) { [weak popover] in
            popover?.close()
        })
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: button.isFlipped ? .maxY : .minY)
        inboxPopover = popover
    }

    private static func inboxHelp(count: Int, elsewhere: Int) -> String {
        var parts: [String] = []
        parts.append(count > 0 ? L10n.tr("Waiting in this workspace: %lld (⌘J for next)", count) : "Nothing is waiting on you in this workspace")
        if elsewhere > 0 { parts.append(L10n.tr("Waiting in other workspaces: %lld", elsewhere)) }
        return parts.joined(separator: "；")
    }


    private func apply() {
        let next = presentation.snapshot
        let previous = snapshot
        guard next != previous else { return }
        snapshot = next
        topBar?.apply(next.topBar)
        filterButton.apply(next.topBar)
        if let previous, previous.controls.searchFocusRequests != next.controls.searchFocusRequests { showsSearch = true }
        layoutControls()
        if let inbox {
            inbox.configure(counts: next.inbox, elsewhere: next.elsewhere,
                            centered: placement == .centeredRow || placement == .floatingMiddle,
                            floating: placement == .floatingMiddle)
            inbox.toolTip = Self.inboxHelp(count: next.inbox.total, elsewhere: next.elsewhere)
        }
        workspaceBar?.apply(next.workspaces)
        syncTagSheet()
    }


    private func syncTagSheet() {
        guard let snapshot else { return }
        if snapshot.isTagging, tagSheet == nil, let host = window {
            let model = model
            tagSheet = NewTagSheetView.present(on: host, colors: snapshot.tagColors,
                commit: { name, color in model.commitNewTag(name, color: color) },
                cancel: { model.taggingSession = nil })
        } else if !snapshot.isTagging, let sheet = tagSheet {
            tagSheet = nil
            sheet.sheetParent?.endSheet(sheet)
            sheet.orderOut(nil)
        }
    }
}
