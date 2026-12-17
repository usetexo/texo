import AppKit
import TexoCore
import SwiftUI
import UniformTypeIdentifiers

///
/// Each window owns a comparable presentation; repository traffic does not
/// automatically invalidate the sidebar chrome or its native scroll container.
struct SidebarView: View {
    static let skipped: Set<String> = Set(
        (ProcessInfo.processInfo.environment["TEXO_SIDEBAR_SKIP"] ?? "")
            .split(separator: ",").map(String.init)
    )
    let model: WorkspaceModel
    var attentionPlacement: AttentionInboxPlacement = .hidden
    @Environment(\.windowState) private var windowState
    var body: some View {
        let window = windowState ?? model.activeWindow
        SidebarChrome(
            model: model, window: window,
            attentionPlacement: attentionPlacement
        )
            .id(WorkspacePresentationIdentity(model: ObjectIdentifier(model), window: window.id))
    }
}

private struct SidebarChrome: NSViewRepresentable {
    let model: WorkspaceModel
    let window: WindowState
    let attentionPlacement: AttentionInboxPlacement

    func makeNSView(context: Context) -> SidebarChromeView {
        SidebarChromeView(model: model, window: window,
                          attentionPlacement: attentionPlacement)
    }

    func updateNSView(_ view: SidebarChromeView, context: Context) {}

    static func dismantleNSView(_ view: SidebarChromeView, coordinator: ()) { view.stop() }
}

///
struct SidebarList: View {
    @MainActor static var topGap: CGFloat { SidebarListAreaView.topGap }
    let model: WorkspaceModel
    var window: WindowState? = nil

    var body: some View {
        if SidebarNativeList.enabled {
            SidebarNativeListContent(model: model, window: window ?? model.activeWindow)
                .id(WorkspacePresentationIdentity(model: ObjectIdentifier(model),
                                                  window: (window ?? model.activeWindow).id))
        } else {
            SidebarListContent(model: model, window: window)
                .id(WorkspacePresentationIdentity(model: ObjectIdentifier(model),
                                                  window: (window ?? model.activeWindow).id))
        }
    }
}

private struct SidebarNativeListContent: NSViewRepresentable {
    let model: WorkspaceModel
    let window: WindowState

    func makeNSView(context: Context) -> SidebarListAreaView { SidebarListAreaView(model: model, window: window) }
    func updateNSView(_ view: SidebarListAreaView, context: Context) {}
    static func dismantleNSView(_ view: SidebarListAreaView, coordinator: ()) { view.stop() }
}

private struct SidebarListContent: View {
    @MainActor static let topGap: CGFloat = 12

    let model: WorkspaceModel
    let window: WindowState
    @StateObject private var presentation: SidebarListViewModel

    init(model: WorkspaceModel, window: WindowState? = nil) {
        let window = window ?? model.activeWindow
        self.model = model
        self.window = window
        _presentation = StateObject(wrappedValue: SidebarListViewModel(model: model, window: window))
    }
    @StateObject private var indicator = DropIndicator()
    @State private var rootTargeted = false
    @State private var temporaryTargeted = false

    private func acceptTemporary(_ items: [String]) -> Bool {
        indicator.clear()
        guard let payload = items.first.flatMap(DragPayload.init(text:)),
              case let .session(id) = payload else { return false }
        model.setTemporary(true, session: id)
        return true
    }

    @ViewBuilder
    private func sidebarEntry(_ entry: SidebarListSnapshot.Entry, placed: Set<String>) -> some View {
        switch entry {
        case let .row(row):
            RowView(snap: row, model: model, indicator: indicator)
                .equatable()
        case let .creation(tab):
            PendingSessionRow(title: tab.title, selected: tab.selected, depth: tab.depth,
                select: { model.selectPendingTab(tab.id, in: window) },
                close: { model.closePendingTab(tab.id) })
        case let .task(row):
            Button {
                model.selectControlPlaneTask(row.task.entityId, in: window)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: row.task.status == .inReview ? "checkmark.circle" : "circle.dashed")
                        .font(.system(size: MacType.list))
                        .foregroundStyle(AppTheme.mutedText)
                    Text(row.task.title)
                        .font(.system(size: MacType.list))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(ControlPlaneSidebarProjection.sidebarSubtitle(for: row.task))
                        .font(.system(size: MacType.caption))
                        .foregroundStyle(AppTheme.mutedText)
                }
                .padding(.leading, CGFloat(row.depth) * 16 + 10)
                .padding(.trailing, DesignTokens.Space.treeIndent)
                .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                .background(row.selected ? AppTheme.accent.opacity(0.14) : .clear)
            }
            .buttonStyle(.plain)
        case .temporaryHeader:
            VStack(spacing: DesignTokens.Space.small) {
                Rectangle().fill(AppTheme.hairline).frame(height: 0.5)
                    .padding(.horizontal, DesignTokens.Space.treeIndent)
                NewSessionRow(model: model).equatable()
            }
            .padding(.top, 12)
            .padding(.bottom, 4)
            .background(temporaryTargeted ? AppTheme.accent.opacity(0.12) : .clear)
            .contentShape(Rectangle())
            .dropDestination(for: String.self) { items, _ in
                acceptTemporary(items)
            } isTargeted: { targeted in
                temporaryTargeted = targeted
                if targeted { indicator.clear() }
            }
            .accessibilityIdentifier("sidebar-temporary-section")
        }
    }

    var body: some View {
        let snapshot = presentation.snapshot
        let rows = snapshot.rows
        let placed = snapshot.placed
        let hasTemporaryRows = snapshot.hasTemporaryRows
        Group {
            // Pure AppKit rows by default; the hosted-row and LazyVStack paths are
            // kept only for controlled same-build comparisons.
            if ProcessInfo.processInfo.environment["TEXO_SIDEBAR_NATIVE"] != "0" {
                NativeSidebarList(snapshot: snapshot, model: model, window: window, temporaryTargeted: temporaryTargeted) { entry in
                        AnyView(
                            Group {
                                if let entry {
                                    sidebarEntry(entry, placed: placed)
                                } else {
                                    Color.clear
                                        .frame(minHeight: hasTemporaryRows ? 160 : 300)
                                        .contentShape(Rectangle())
                                        .dropDestination(for: String.self) { items, _ in acceptTemporary(items) }
                                }
                            }
                            .padding(.horizontal, DesignTokens.Space.small)
                        )
                }
            } else {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(snapshot.entries) { entry in
                        sidebarEntry(entry, placed: placed)
                    }

                    Color.clear
                        .frame(minHeight: hasTemporaryRows ? 160 : 300)
                        .contentShape(Rectangle())
                        .dropDestination(for: String.self) { items, _ in acceptTemporary(items) }
                }
                .padding(.horizontal, DesignTokens.Space.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    SidebarScrollKeeper(
                        model: model, window: window, workspace: snapshot.workspaceID
                    )
                )
            }
            //
            //
            //
            .onChange(of: snapshot.workspaceID) { _, to in
                guard model.sidebarScroll(of: to) == nil else { return }
                DispatchQueue.main.async {
                    let anchor = window.selection.flatMap { selection in
                        rows.first { $0.id == selection }?.id
                    } ?? rows.first?.id
                    guard let anchor else { return }
                    proxy.scrollTo(anchor, anchor: .top)
                }
            }
            .onChange(of: snapshot.scrollTarget) { _, target in
                guard let target else { return }
                //
                DispatchQueue.main.async {
                    withAnimation(.easeOut(duration: MacMotion.fade)) { proxy.scrollTo(target, anchor: .center) }
                    model.scrollTarget = nil
                }
            }
        }
            }
        }
        //
        .onAppear {
            presentation.start()
        }
        .padding(.top, Self.topGap)
        .background(rootTargeted ? AppTheme.accent.opacity(0.12) : .clear)
        .dropDestination(for: String.self) { items, _ in
            indicator.clear()
            guard let payload = items.first.flatMap(DragPayload.init(text:)) else { return false }
            model.drop(payload, onto: nil, slot: .into)
            return true
        } isTargeted: { targeted in
            rootTargeted = targeted
            if targeted { indicator.clear() }
        }
        .onChange(of: model.layout(in: window)) { _, _ in indicator.clear() }
        .hostedNativeContextMenuCatchAll {
            SnapshotMenu(of: SidebarNativeMenus.creationMenu(model: model, folder: nil, window: window))
        }
    }
}

/// The single SwiftUI ↔ AppKit boundary of the sidebar list: everything inside
/// the scroll view is [`SidebarNativeListCoordinator`] and AppKit row views.
enum SidebarNativeList {
    static let enabled = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_APPKIT"] != "0"
        && ProcessInfo.processInfo.environment["TEXO_SIDEBAR_NATIVE"] != "0"
}

/// See [`NativeSessionMenuBuilder`].
///
///
enum SidebarNativeMenus {
    @MainActor
    static func menu(for item: SidebarNativeItem, model: WorkspaceModel,
                     window: WindowState) -> NSMenu? {
        switch item {
        case let .row(snapshot):
            if case .external = snapshot.row.node { return nil }
            return SnapshotMenu(of: RowContextMenu.makeMenu(
                row: snapshot.row, model: model, window: window))
        case .creation:
            return nil
        case let .task(row):
            return ControlPlaneSidebarProjection.taskMenu(for: row.task, model: model, window: window)
        case .footer:
            return SnapshotMenu(of: makeCreationMenu(model: model, folder: nil, window: window))
        }
    }

    @MainActor
    static func creationMenu(model: WorkspaceModel, folder: String?,
                             window: WindowState) -> NSMenu {
        makeCreationMenu(model: model, folder: folder, window: window)
    }

    @MainActor
    static func makeCreationMenu(model: WorkspaceModel, folder: String?,
                                 window: WindowState) -> NSMenu {
        let menu = TexoMenu.make()
        menu.addActionItem(title: L10n.tr("New…"), image: NativePanePalette.symbol("plus", size: AppTheme.IconSize.md)) {
            model.promptForNewSession(in: folder, window: window)
        }
        if BuildEdition.current.showsTasksAndApprovals {
            menu.addActionItem(title: L10n.tr("New Dispatch Task…"),
                               image: NativePanePalette.symbol("checklist", size: AppTheme.IconSize.md)) {
                model.openCreateControlPlaneTask(folder: folder, from: window)
            }
        }
        if folder == nil {
            menu.addActionItem(title: L10n.tr("Open Project…"),
                               image: NativePanePalette.symbol("folder.badge.plus", size: AppTheme.IconSize.md)) {
                model.openProject()
            }
            menu.addActionItem(title: L10n.tr("New Empty Group"),
                               image: NativePanePalette.symbol("folder", size: AppTheme.IconSize.md)) {
                model.newFolder(under: nil)
            }
        }
        return menu
    }


    @MainActor
    static func addStatusMenu(_ menu: NativeActionHoldingMenu, current: SidebarLayout.Status?,
                               node: String, model: WorkspaceModel, window: WindowState) {
        menu.addSubmenu(L10n.tr("Status")) { sub in
            for status in SidebarLayout.Status.allCases {
                sub.addActionItem(title: L10n.tr(StatusGlyph.title(status)), checked: current == status,
                                  image: NativePanePalette.statusIcon(for: status, size: 15)) {
                    model.setStatus(status, for: node, in: window)
                }
            }
            sub.addActionItem(title: L10n.tr("Not Set"), checked: current == nil) {
                model.setStatus(nil, for: node, in: window)
            }
        }
    }

    @MainActor
    static func addPriorityMenu(_ menu: NativeActionHoldingMenu, current: SidebarLayout.Priority,
                                 node: String, model: WorkspaceModel) {
        menu.addSubmenu(L10n.tr("Priority")) { sub in
            for priority in SidebarLayout.Priority.allCases {
                sub.addActionItem(title: L10n.tr(priority.label), checked: current == priority) {
                    model.setPriority(priority, for: node)
                }
            }
        }
    }

    ///
    @MainActor
    static func addTagMenu(_ menu: NativeActionHoldingMenu, node: String,
                            model: WorkspaceModel, window: WindowState) {
        menu.addSubmenu(L10n.tr("Tag")) { sub in
            let layout = model.layout(in: window)
            let active = layout.tags(of: node)
            for tag in layout.allTags {
                sub.addActionItem(title: tag, checked: active.contains(tag),
                                  image: TagMenuLabel.swatch(layout.tagColor(tag))) {
                    model.toggleTag(tag, for: node, in: window)
                }
            }
            if !layout.allTags.isEmpty {
                sub.addSubmenu(L10n.tr("Color")) { colorSub in
                    for tag in layout.allTags {
                        let current = layout.tagColor(tag)
                        let entry = colorSub.addSubmenu(tag) { tagSub in
                            tagSub.addActionItem(title: L10n.tr("Default Gray"), checked: current == nil,
                                                 image: TagMenuLabel.swatch(nil)) {
                                model.setTagColor(nil, for: tag, in: window)
                            }
                            for color in SidebarLayout.TagColor.allCases {
                                tagSub.addActionItem(title: L10n.tr(color.label), checked: current == color,
                                                     image: TagMenuLabel.swatch(color)) {
                                    model.setTagColor(color, for: tag, in: window)
                                }
                            }
                        }
                        entry.image = TagMenuLabel.swatch(current)
                    }
                }
            }
            sub.addActionItem(title: L10n.tr("New Tag…")) {
                model.beginTagging(node, in: window)
            }
        }
    }

    @MainActor
    static func addMoveMenu(_ menu: NativeActionHoldingMenu, payload: DragPayload,
                             model: WorkspaceModel, window: WindowState) {
        let layout = model.layout(in: window)
        let targets = layout.moveTargets(for: payload)
        let current = layout.container(of: payload)
        let atRoot = current == nil
        if !targets.isEmpty || !atRoot {
            menu.addSubmenu(L10n.tr("Move to…")) { sub in
                sub.addActionItem(title: L10n.tr("Top Level"), enabled: !atRoot) {
                    model.move(payload, intoFolder: nil)
                }
                for target in targets {
                    let id = target.id
                    sub.addActionItem(title: target.label, enabled: id != current) {
                        model.move(payload, intoFolder: id)
                    }
                }
            }
        }
        if model.workspaces.list.count > 1 {
            let currentWorkspace = model.workspaceID(of: window)
            menu.addSubmenu(L10n.tr("Move to Workspace")) { sub in
                for workspace in model.workspaces.list {
                    let id = workspace.id
                    sub.addActionItem(title: workspace.name, enabled: id != currentWorkspace) {
                        model.move(payload, toWorkspace: id)
                    }
                }
            }
        }
    }

    @MainActor
    static func addBindingMenu(_ menu: NativeActionHoldingMenu, owner: BindingOwner,
                                model: WorkspaceModel, window: WindowState) {
        if case let .folder(id) = owner, model.boundCwd(of: owner) == nil,
           let project = model.projectFolder(containing: id, in: model.workspaceID(of: window)),
           project != id, let name = model.layout(in: window).folder(project)?.name {
            menu.addDisabledLabel(L10n.tr("Directory: follow project “%@”", name))
        }
        menu.addActionItem(title: model.boundCwd(of: owner) == nil
            ? L10n.tr("Set as Project Folder…")
            : L10n.tr("Change Project Folder…")) {
            model.chooseCwd(for: owner)
        }
        if model.boundCwd(of: owner) != nil {
            menu.addActionItem(title: L10n.tr("Detach Project Folder")) {
                model.clearCwd(for: owner)
            }
        }
        for remote in model.remotes.filter({ $0.state.isUp }) {
            let name = remote.name
            menu.addActionItem(title: model.boundCwd(of: owner, on: name) == nil
                ? L10n.tr("Set directory on %@…", model.remoteLabel(name))
                : L10n.tr("Change directory on %@…", model.remoteLabel(name))) {
                model.chooseRemoteCwd(for: owner, on: name)
            }
        }
        if model.settings.hasWebProfiles {
            let inherited = model.settings.webProfileName(token: model.inheritedWebProfile(of: owner))
            let follow = model.container(of: owner) == nil
                ? L10n.tr("Follow workspace (%@)", inherited)
                : L10n.tr("Follow parent (%@)", inherited)
            let current: String?
            switch owner {
            case let .folder(id): current = model.layout(in: window).folder(id)?.webProfile
            case let .workspace(id): current = model.workspaces[id]?.webProfile
            }
            menu.addSubmenu(L10n.tr("Web Profiles")) { sub in
                sub.addActionItem(title: follow, checked: current == nil) {
                    switch owner {
                    case let .folder(id): model.layout.setWebProfile(nil, for: id)
                    case let .workspace(id): model.bindWebProfile(nil, toWorkspace: id)
                    }
                }
                sub.addActionItem(title: AppSettings.defaultWebProfileName,
                                  checked: current == WebProfile.defaultToken) {
                    switch owner {
                    case let .folder(id): model.layout.setWebProfile(WebProfile.defaultToken, for: id)
                    case let .workspace(id): model.bindWebProfile(WebProfile.defaultToken, toWorkspace: id)
                    }
                }
                for profile in model.settings.webProfiles {
                    let token = profile.token
                    sub.addActionItem(title: profile.name, checked: current == token) {
                        switch owner {
                        case let .folder(id): model.layout.setWebProfile(token, for: id)
                        case let .workspace(id): model.bindWebProfile(token, toWorkspace: id)
                        }
                    }
                }
            }
        }
    }
}

struct NewSessionRow: View, Equatable {
    nonisolated static func == (_: NewSessionRow, _: NewSessionRow) -> Bool { true }

    let model: WorkspaceModel
    @Environment(\.windowState) private var windowState
    @State private var hovering = false

    var body: some View {
        Button {
            model.promptForNewSession(in: nil, window: windowState)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "plus")
                    .font(.system(size: AppTheme.IconSize.md, weight: .medium))
                    .foregroundStyle(hovering ? AppTheme.text : AppTheme.mutedText)
                    .frame(width: 16)
                Text("New")
                    .font(.system(size: MacType.list, weight: .medium))
                    .foregroundStyle(hovering ? AppTheme.text : AppTheme.mutedText)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: MacIcon.small, weight: .semibold))
                    .foregroundStyle(AppTheme.mutedText)
            }
            .padding(.horizontal, DesignTokens.Space.treeIndent)
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: MacRadius.medium)
                    .fill(hovering ? AppTheme.sidebarHover : .clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering in
            if isHovering, SidebarScrollActivity.isScrolling { return }
            hovering = isHovering
        }
        .help("New (goes into the selected project, otherwise into Scratch below)")
        .accessibilityIdentifier("sidebar-new-temporary")
    }
}



final class ClosureMenuItem: NSMenuItem {
    private let run: @MainActor () -> Void

    init(title: String, run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("不走 nib") }

    @MainActor @objc private func fire() { run() }
}


///
///
@MainActor
final class DropIndicator: ObservableObject {
    struct Marker: Equatable {
        let row: String
        let slot: DropSlot
    }

    @Published private(set) var marker: Marker?

    private let heartbeat: TimeInterval
    private var watchdog: Timer?
    private var lastShown = Date()

    init(heartbeat: TimeInterval = 0.2) {
        self.heartbeat = heartbeat
    }

    func slot(for row: String) -> DropSlot? { marker?.row == row ? marker?.slot : nil }

    func show(_ slot: DropSlot, on row: String) {
        lastShown = Date()
        let next = Marker(row: row, slot: slot)
        guard marker != next else { return }
        marker = next
        startWatchdog()
    }

    func clear(row: String? = nil) {
        if let row, marker?.row != row { return }
        watchdog?.invalidate()
        watchdog = nil
        if marker != nil { marker = nil }
    }

    ///
    ///
    ///
    ///
    private func startWatchdog() {
        guard watchdog == nil else { return }
        let timer = Timer(timeInterval: heartbeat, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let quiet = Date().timeIntervalSince(self.lastShown) > self.heartbeat * 2
                if NSEvent.pressedMouseButtons == 0, quiet { self.clear() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }
}

///
///
///

struct RowView: View, Equatable {
    ///
    nonisolated static func == (a: RowView, b: RowView) -> Bool {
        a.snap == b.snap
    }

    static let rowHeight = SidebarRowMetrics.height

    ///
    ///
    static let noteLineHeight: CGFloat = 15

    ///
    static let closeRevealDelay = Duration.milliseconds(350)

    ///
    static let trailingSlot: CGFloat = 22

    static let insertionLineHeight: CGFloat = 2

    let snap: SidebarRowSnapshot
    var row: Tree.Row { snap.row }
    let model: WorkspaceModel
    @Environment(\.windowState) private var windowState
    private var window: WindowState { windowState ?? model.activeWindow }
    @ObservedObject var indicator: DropIndicator
    @State private var hovering = false
    @State private var closeArmed = false
    @State private var closeTask: Task<Void, Never>?
    @State private var pressStarted: Date?

    static func height(for snapshot: SidebarRowSnapshot) -> CGFloat {
        if case let .subagent(task, _) = snapshot.row.node {
            return rowHeight + (SubagentRow.hasSubtitle(for: task) ? SidebarRowMetrics.metadataHeight : 0)
        }
        guard case .session = snapshot.row.node else { return rowHeight }
        let hasNote = !snapshot.note.isEmpty || snapshot.session?.noting == true
        return rowHeight + (hasNote ? noteLineHeight : 0)
    }

    private var rowHeight: CGFloat { Self.height(for: snap) }

    private var dropSlot: DropSlot? { indicator.slot(for: row.id) }

    private var isSelected: Bool {
        if case .change = row.node { return snap.showsOpenedChange }
        if case .subagent = row.node { return snap.showsOpenedSubagent }
        return snap.selected
    }

    private var draggable: Bool {
        if case .change = row.node { return false }
        if case .subagent = row.node { return false }
        return true
    }

    private static let bare = ProcessInfo.processInfo.environment["TEXO_LAG_BARE"] ?? ""

    var body: some View {
        if !RowView.bare.isEmpty {
            barebones
        } else {
            normalBody
        }
    }

    @ViewBuilder
    private var barebones: some View {
        if RowView.bare == "content" {
            content
                .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
                .padding(.leading, CGFloat(row.depth) * SidebarRowMetrics.indent)
        } else {
            Text(row.id)
                .font(.system(size: MacType.secondary))
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
                .padding(.leading, CGFloat(row.depth) * SidebarRowMetrics.indent)
        }
    }

    private var normalBody: some View {
        Group {
            if draggable {
                core
                    .draggable(row.id)
                    .onDrop(
                        of: RowDropDelegate.accepted,
                        delegate: RowDropDelegate(
                            row: row, model: model, indicator: indicator, height: rowHeight
                        )
                    )
            } else {
                core
            }
        }
        //
        //
        .hostedNativeContextMenu {
            SnapshotMenu(of: RowContextMenu.makeMenu(row: row, model: model, window: window))
        }
        //
        .padding(.leading, CGFloat(row.depth) * SidebarRowMetrics.indent)
        .overlay(alignment: .leading) {
            SidebarHierarchyGuides(guides: row.sessionGuides)
        }
    }

    private var core: some View {
        content
            .padding(.horizontal, DesignTokens.Space.small)
            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
            .background(background)
            .overlay(alignment: dropSlot == .after ? .bottom : .top) {
                if dropSlot == .before || dropSlot == .after {
                    Capsule()
                        .fill(AppTheme.accent)
                        .frame(height: Self.insertionLineHeight)
                }
            }
            .contentShape(Rectangle())
            .onHover { isHovering in
                if isHovering, SidebarScrollActivity.isScrolling { return }
                guard hovering != isHovering else { return }
                hovering = isHovering
                closeTask?.cancel()
                closeTask = nil
                guard isHovering else {
                    closeArmed = false
                    return
                }
                closeTask = Task { @MainActor in
                    try? await Task.sleep(for: Self.closeRevealDelay)
                    if !Task.isCancelled, hovering {
                        closeArmed = true
                    }
                }
            }
            .onChange(of: row.id) { _, _ in
                hovering = false
                closeArmed = false
                closeTask?.cancel()
                closeTask = nil
            }
            .onDisappear {
                closeTask?.cancel()
                closeTask = nil
            }
            .onTapGesture { tap() }
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if value.translation == .zero { pressStarted = value.time }
                    }
                    .onEnded { value in
                        let held = value.time.timeIntervalSince(pressStarted ?? value.time)
                        pressStarted = nil
                        guard held >= 0.75,
                              abs(value.translation.width) < 6, abs(value.translation.height) < 6
                        else { return }
                        tap()
                    }
            )
    }

    @ViewBuilder
    private var content: some View {
        switch row.node {
        case let .folder(folder, _):
            FolderRow(bits: snap.folder ?? .empty, folder: folder, model: model, hovering: hovering)
        case let .session(session):
            SessionRow(
                bits: snap.session ?? .empty,
                session: session,
                machineLabel: snap.machineLabel,
                model: model,
                favicons: model.favicons,
                changeCount: snap.changeCount,
                pendingCount: snap.pendingCount,
                unmanagedCount: snap.unmanagedCount,
                expanded: snap.expanded,
                showsClose: closeArmed,
                toggleExpanded: { model.toggleExpanded(session) },
                documentCount: snap.documentCount,
                documentsExpanded: snap.documentsExpanded,
                toggleDocuments: { model.toggleDocuments(session, in: window) },
                badgeBackdrop: rowBackdrop
            )
        case let .change(file, _):
            ChangeRow(file: file)
        case let .subagent(task, _):
            SubagentRow(task: task)
        case .external:
            EmptyView()
        }
    }

    ///
    private var isPinnedRight: Bool {
        guard case .session = row.node else { return false }
        return snap.inRightColumn
    }

    @ViewBuilder
    private var background: some View {
        if dropSlot == .into {
            RoundedRectangle(cornerRadius: MacRadius.medium).fill(AppTheme.accent.opacity(0.24))
        } else if isSelected {
            RoundedRectangle(cornerRadius: MacRadius.medium).fill(AppTheme.sidebarSelected)
        } else if isPinnedRight {
            RoundedRectangle(cornerRadius: MacRadius.medium).fill(AppTheme.sidebarPinned)
        } else if hovering {
            RoundedRectangle(cornerRadius: MacRadius.medium).fill(AppTheme.sidebarHover)
        }
    }

    ///
    fileprivate var rowBackdrop: Color {
        if isSelected {
            AppTheme.sidebarSelected
        } else if isPinnedRight {
            AppTheme.sidebarPinned
        } else if hovering {
            AppTheme.sidebarHover
        } else {
            AppTheme.sidebar
        }
    }

    private func tap() {
        indicator.clear()
        switch row.node {
        case let .folder(folder, _):
            model.toggleCollapsed(folder.id, in: window)
            model.select(row.id, in: window)
        case let .session(session):
            model.open(session, in: window)
        case let .change(file, session):
            model.openChange(file, of: session)
        case let .subagent(task, session):
            model.openSubagent(task, of: session, in: window)
        case .external:
            break
        }
    }
}

///
enum RowContextMenu {
    @MainActor
    static func makeMenu(row: Tree.Row, model: WorkspaceModel,
                         window: WindowState) -> NSMenu {
        switch row.node {
        case let .folder(folder, _):
            return folderMenu(folder, model: model, window: window)
        case let .session(session):
            return sessionMenu(session, model: model, window: window)
        case let .change(file, session):
            return changeMenu(file, session: session, model: model)
        case let .subagent(task, session):
            return subagentMenu(task, session: session, model: model, window: window)
        case .external:
            return TexoMenu.make()
        }
    }

    @MainActor
    private static func sessionMenu(_ session: Session, model: WorkspaceModel,
                                     window: WindowState) -> NSMenu {
        let menu = TexoMenu.make(L10n.tr("Session Menu"))
        if session.archived {
            menu.addSection("Session")
            menu.addActionItem(title: L10n.tr("Unarchive")) {
                Task { await model.restoreArchived(session: session.id) }
            }
            menu.addSection("Danger Zone")
            menu.addActionItem(title: L10n.tr("Delete Session…")) {
                model.requestDelete(session)
            }
            return menu
        }

        menu.addSection("Session")
        if session.id == model.rightSessionID(in: window) {
            menu.addActionItem(title: L10n.tr("Collapse Right Pane")) {
                model.closeRightColumn(in: window)
            }
        } else {
            menu.addActionItem(title: L10n.tr("Open in Right Pane")) {
                model.pinToRightColumn(session, in: window)
            }
        }
        if case .agentStream = session.kind {
            menu.addActionItem(title: L10n.tr("New Subsession…")) {
                model.promptForNewSession(in: model.layout(in: window).placement[session.id],
                                          window: window, parentSession: session)
            }
            if BuildEdition.current.showsTasksAndApprovals {
                if let linkedTask = model.controlPlaneTask(for: session.id) {
                    if linkedTask.status == .inReview {
                        menu.addActionItem(title: L10n.tr("Accept and Archive")) {
                            model.approveControlPlaneTask(linkedTask, archiveLinkedSession: true, in: window)
                        }
                    }
                    menu.addActionItem(title: L10n.tr("View Linked Task")) {
                        model.openControlPlane(from: window, selectingTaskID: linkedTask.entityId)
                    }
                } else {
                    menu.addActionItem(title: L10n.tr("Convert to Dispatch Task…")) {
                        model.openCreateControlPlaneTask(
                            folder: model.layout(in: window).placement[session.id],
                            initialTitle: session.displayName,
                            from: window)
                    }
                }
            }
            menu.addActionItem(
                title: L10n.tr("Open Document"),
                toolTip: L10n.tr("Look things up in the floating browser and quote pages or selected text into this session's draft")
            ) {
                model.openDocuments(for: session.id, in: window)
            }
        }
        if case .web = session.kind {
            menu.addActionItem(title: L10n.tr("Open in Global Browser")) {
                model.openInFloatingBrowser(session, in: window)
            }
        }
        menu.addActionItem(title: L10n.tr("Rename")) { model.renamingSession = session.id }
        let hasNote = !model.noteText(of: session.id).isEmpty
        menu.addActionItem(title: hasNote ? L10n.tr("Edit Note…") : L10n.tr("Note…")) {
            model.notingSession = session.id
        }
        if session.renamed {
            menu.addActionItem(title: L10n.tr("Restore Automatic Name")) {
                Task { await model.restoreAutomaticName(session: session.id) }
            }
        }
        if session.canFork {
            menu.addActionItem(
                title: L10n.tr("Fork"),
                toolTip: L10n.tr("Start a new session from this conversation as it stands: history is copied, and this one is untouched")
            ) {
                Task { await model.forkSession(session.id) }
            }
        }
        if let url = session.url, url != WebAddress.blank {
            menu.addActionItem(title: L10n.tr("Set as Home Page")) {
                model.setHomePage(fromSession: session)
            }
        }
        if case .web = session.kind, model.settings.hasWebProfiles {
            let current = session.webProfile
            menu.addSubmenu(
                L10n.tr("Web Profiles"),
                toolTip: L10n.tr("Switching profiles reloads this page: half-filled forms and back/forward history are lost")
            ) { sub in
                sub.addActionItem(title: AppSettings.defaultWebProfileName, checked: current == nil) {
                    guard current != nil else { return }
                    Task { await model.setWebProfile(nil, for: session.id) }
                }
                for profile in model.settings.webProfiles {
                    let token = profile.token
                    sub.addActionItem(title: profile.name, checked: current == token) {
                        guard current != token else { return }
                        Task { await model.setWebProfile(token, for: session.id) }
                    }
                }
            }
        }

        menu.addSection("Flag")
        SidebarNativeMenus.addStatusMenu(menu, current: model.status(of: session.id, in: window),
                                         node: session.id, model: model, window: window)
        SidebarNativeMenus.addPriorityMenu(menu, current: model.layout(in: window).priorityOf(session.id),
                                           node: session.id, model: model)
        SidebarNativeMenus.addTagMenu(menu, node: session.id, model: model, window: window)
        let suspended = model.isSuspended(session.id, in: window)
        menu.addActionItem(
            title: suspended ? L10n.tr("Unsnooze") : L10n.tr("Snooze"),
            toolTip: L10n.tr("Snoozing only hides it; the process keeps running. Unlike archiving.")
        ) {
            model.toggleSuspended(session.id, in: window)
        }

        menu.addSection("Move")
        SidebarNativeMenus.addMoveMenu(menu, payload: .session(session.id), model: model, window: window)

        menu.addSection("Danger Zone")
        if session.isAgentSession, !session.touched.isEmpty {
            menu.addActionItem(
                title: L10n.tr("Clear change history (%lld)", session.touched.count),
                toolTip: L10n.tr("Starts recording from now. Files themselves are untouched")
            ) {
                model.requestClearTouched(session)
            }
        }
        if session.isAgentSession {
            menu.addActionItem(title: L10n.tr("Archive")) { model.requestArchive(session) }
            menu.addActionItem(title: L10n.tr("Delete Session…")) { model.requestDelete(session) }
        } else {
            menu.addActionItem(title: L10n.tr("End Session")) { model.requestClose(session) }
        }
        return menu
    }

    @MainActor
    private static func folderMenu(_ folder: SidebarLayout.Folder, model: WorkspaceModel,
                                   window: WindowState) -> NSMenu {
        let menu = TexoMenu.make(L10n.tr("Session Menu"))
        menu.addSection("Group")
        menu.addActionItem(title: L10n.tr("New…")) {
            model.promptForNewSession(in: folder.id, window: window)
        }
        if BuildEdition.current.showsTasksAndApprovals {
            menu.addActionItem(title: L10n.tr("New Dispatch Task…")) {
                model.openCreateControlPlaneTask(folder: folder.id, from: window)
            }
        }
        menu.addActionItem(title: L10n.tr("Rename")) { model.renaming = folder.id }

        menu.addSection("Flag")
        SidebarNativeMenus.addStatusMenu(menu, current: model.status(of: folder.id, in: window),
                                         node: folder.id, model: model, window: window)
        SidebarNativeMenus.addPriorityMenu(menu, current: model.layout(in: window).priorityOf(folder.id),
                                           node: folder.id, model: model)
        SidebarNativeMenus.addTagMenu(menu, node: folder.id, model: model, window: window)

        menu.addSection("Directory")
        SidebarNativeMenus.addBindingMenu(menu, owner: .folder(folder.id), model: model, window: window)
        if let cwd = folder.cwd, !cwd.isEmpty {
            menu.addActionItem(title: L10n.tr("Browse Project Files")) {
                Task { await model.openFile(at: cwd, in: folder.id) }
            }
        }

        menu.addSection("Move") {
            SidebarNativeMenus.addMoveMenu(menu, payload: .folder(folder.id), model: model, window: window)
        }

        menu.addSection("Danger Zone")
        menu.addActionItem(title: folder.isProject ? L10n.tr("Remove Project") : L10n.tr("Delete Group")) {
            model.requestRemoveFolder(folder.id)
        }
        return menu
    }

    @MainActor
    private static func changeMenu(_ file: FileChange, session: String,
                                   model: WorkspaceModel) -> NSMenu {
        let menu = TexoMenu.make()
        menu.addActionItem(title: L10n.tr("Show in Finder")) {
            model.revealInFinder(file, of: session)
        }
        menu.addActionItem(title: L10n.tr("Copy Path")) {
            model.copyPath(of: file, in: session)
        }
        return menu
    }

    @MainActor
    private static func subagentMenu(_ task: AgentBackgroundTask, session: String,
                                     model: WorkspaceModel, window: WindowState) -> NSMenu {
        let menu = TexoMenu.make()
        menu.addSection("Session")
        menu.addActionItem(title: L10n.tr("View Details")) {
            model.openSubagent(task, of: session, in: window)
        }
        menu.addActionItem(title: L10n.tr("Back to Parent Session")) {
            model.closeSubagent()
            if let parent = model.session(withID: session) {
                model.open(parent, in: window)
            }
        }
        menu.addSection("Copy")
        if !task.prompt.isEmpty {
            menu.addActionItem(title: L10n.tr("Copy Original Prompt")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(task.prompt, forType: .string)
            }
        }
        menu.addActionItem(title: L10n.tr("Copy ID")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(task.id, forType: .string)
        }
        return menu
    }
}

///
///
private struct RowDropDelegate: DropDelegate {
    ///
    static let accepted: [UTType] = [.text, .plainText, .utf8PlainText]

    let row: Tree.Row
    let model: WorkspaceModel
    let indicator: DropIndicator
    let height: CGFloat

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: Self.accepted) }

    func dropEntered(info: DropInfo) { indicator.show(landing(info), on: row.id) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        indicator.show(landing(info), on: row.id)
        return DropProposal(operation: .move)
    }

    func dropExited(info _: DropInfo) { indicator.clear(row: row.id) }

    func performDrop(info: DropInfo) -> Bool {
        let target = landing(info)
        indicator.clear()
        guard let provider = info.itemProviders(for: Self.accepted).first,
              provider.canLoadObject(ofClass: NSString.self)
        else { return false }
        let node = row.node
        let id = row.id
        _ = provider.loadObject(ofClass: NSString.self) { text, _ in
            guard let text = text as? String, let payload = DragPayload(text: text),
                  payload.text != id
            else { return }
            Task { @MainActor in model.drop(payload, onto: node, slot: target) }
        }
        return true
    }

    private func landing(_ info: DropInfo) -> DropSlot {
        DropSlot.at(y: info.location.y, height: height, canContain: row.node.canContain)
    }
}

///
///
///
///
struct RowTrailingIcon<Icon: View>: View {
    @ViewBuilder let icon: Icon

    var body: some View {
        icon
            .frame(width: RowView.trailingSlot, height: RowView.trailingSlot)
            .background(RoundedRectangle(cornerRadius: MacRadius.medium).fill(AppTheme.chip))
            .frame(height: RowView.rowHeight)
            .contentShape(Rectangle())
    }
}

struct FolderRow: View {
    @Environment(\.windowState) private var windowState
    let bits: SidebarRowSnapshot.FolderBits

    let folder: SidebarLayout.Folder
    let model: WorkspaceModel
    let hovering: Bool
    @FocusState private var focused: Bool
    @State private var draft = ""

    var body: some View {
        HStack(spacing: DesignTokens.Space.small) {
            //
            //
            //
            WorkspaceUtilityIcon(utility: .group, groupOpen: !folder.collapsed)

            if bits.renaming {
                TextField("", text: $draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: MacType.list, weight: .semibold))
                    .focused($focused)
                    .onSubmit { model.rename(folder: folder.id, to: draft) }
                    // “Publishing changes from within view updates”.
                    .task(id: folder.id) {
                        draft = folder.name
                        await Task.yield()
                        focused = true
                    }
                    .onChange(of: focused) { _, isFocused in
                        if !isFocused { model.rename(folder: folder.id, to: draft) }
                    }
            } else {
                //
                //
                Text(folder.name)
                    .font(.system(size: MacType.list, weight: .semibold))
                    .strikethrough(bits.status == .done, color: AppTheme.faintText)
                    .foregroundStyle(
                        bits.status == .done || bits.priority == .low ? AppTheme.mutedText : AppTheme.text
                    )
                    .lineLimit(1)
                //
                if !bits.directories.subtitle.isEmpty {
                    Text(bits.directories.subtitle)
                        .font(.system(size: MacType.footnote))
                        .foregroundStyle(AppTheme.mutedText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                //
                PriorityGlyph(priority: bits.priority)
                StatusGlyph(status: bits.status) { model.advanceStatus(folder.id) }
                TagGlyphs(tags: bits.tags, colors: bits.tagColors)
            }
            Spacer(minLength: 0)
            //
            if hovering {
                Button {
                    model.promptForNewSession(in: folder.id, window: windowState)
                } label: {
                    RowTrailingIcon {
                        Image(systemName: "plus")
                            .font(.system(size: MacType.footnote, weight: .semibold))
                            .foregroundStyle(AppTheme.mutedText)
                    }
                }
                .buttonStyle(.plain)
                .help("New Here…")
            }
        }
        .help(bits.directories.tooltip)
    }
}

private struct SessionHelp: ViewModifier {
    let text: String
    let enabled: Bool
    var native = false

    @ViewBuilder func body(content: Content) -> some View {
        if enabled && native { content.background(SessionToolTip(text: text)) }
        else if enabled { content.help(text) }
        else { content }
    }
}

/// SwiftUI .help on a child still registers the complete NSHostingView as its
/// tracking region. AppKit's tooltip stays on this icon-sized, noninteractive
/// view; the row supplies its accessibility hint separately.
private struct SessionToolTip: NSViewRepresentable {
    let text: String

    func makeNSView(context: NSViewRepresentableContext<Self>) -> Island {
        let view = Island()
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: Island, context: NSViewRepresentableContext<Self>) {
        let next = text.isEmpty ? nil : text
        if view.toolTip != next { view.toolTip = next }
    }

    final class Island: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

struct SessionRow: View {
    private static let iconHelp = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_ICON_HELP"] != "0"
    let bits: SidebarRowSnapshot.SessionBits

    let session: Session
    let machineLabel: String?
    let model: WorkspaceModel
    @Environment(\.windowState) private var windowState
    private var window: WindowState { windowState ?? model.activeWindow }
    @ObservedObject var favicons: FaviconStore
    let changeCount: Int
    let pendingCount: Int
    var unmanagedCount: Int = 0
    let expanded: Bool
    let showsClose: Bool
    let toggleExpanded: () -> Void
    var documentCount: Int = 0
    var documentsExpanded: Bool = false
    var toggleDocuments: () -> Void = {}
    let badgeBackdrop: Color
    @FocusState private var focused: Bool
    @State private var draft = ""
    @FocusState private var noteFocused: Bool
    @State private var noteDraft = ""

    private var renaming: Bool { bits.renaming }
    private var noting: Bool { bits.noting }
    private var note: SidebarLayout.Note? { bits.note }
    private var noteText: String { note?.text ?? "" }

    private var displayedName: String {
        session.renamed ? session.title : session.displayName
    }

    private var effectiveState: SessionState {
        bits.restarting ? .busy(what: "Reopening") : session.state
    }

    private var titleInk: Color {
        if effectiveArchived || bits.interrupted { return AppTheme.mutedText }
        if effectiveState.wantsAttention { return AppTheme.sessionInk(effectiveState) ?? AppTheme.text }
        if case .exited(0) = effectiveState { return AppTheme.mutedText }
        if bits.suspended || bits.status == .done || bits.priority == .low { return AppTheme.mutedText }
        return AppTheme.text
    }

    private var effectiveArchived: Bool { session.archived }

    var body: some View {
        let description = describedState
        let machine = bits.runtimeMetadata?.machineLabel
        VStack(alignment: .leading, spacing: 0) {
            mainLineContent(description: description)
                .sidebarProgress(effectiveArchived ? nil : session.progress)
                .modifier(SessionHelp(text: description, enabled: !Self.iconHelp && machine == nil))
                .accessibilityHint(Text(description))
            if noting || !noteText.isEmpty { noteLine }
        }
        .modifier(SessionHelp(
            text: machine.map { "\(displayedName)\n\($0)\n\(description)" } ?? "",
            enabled: machine != nil
        ))
    }

    private func mainLineContent(description: String) -> some View {
        HStack(spacing: 8) {
            SessionIcon(
                program: session.brandProgram,
                kind: session.kind,
                favicon: favicons.icon(forSession: session.id, page: session.url),
                sidebar: true
            )
            .overlay(alignment: .bottomTrailing) {
                if let icon = MenuIcon.session(program: session.brandProgram, kind: session.kind), icon.isAgentTUI {
                    Image(nsImage: icon.sidebarBadge(backdrop: NSColor(badgeBackdrop)))
                        .offset(x: 5, y: 4)
                        .accessibilityHidden(true)
                }
            }
            .modifier(SessionHelp(text: description, enabled: Self.iconHelp && bits.runtimeMetadata?.machineLabel == nil, native: true))

            SidebarSessionTitle(count: documentCount, expanded: documentsExpanded, toggle: toggleDocuments) {
                if renaming {
                    TextField("", text: $draft)
                        .textFieldStyle(.plain)
                        .font(.system(size: MacType.list))
                        .focused($focused)
                        .onSubmit { commit() }
                        .task(id: session.id) {
                            draft = displayedName
                            await Task.yield()
                            focused = true
                        }
                        .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
                } else {
                    Text(displayedName)
                        .font(.system(size: MacType.list))
                        .fontWeight(bits.priority == .high || effectiveState.wantsAttention ? .semibold : .regular)
                        .strikethrough(bits.status == .done, color: AppTheme.faintText)
                        .foregroundStyle(titleInk)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 4) {
                PriorityGlyph(priority: bits.priority)
                StatusGlyph(status: bits.status) { model.advanceStatus(session.id, in: window) }
                TagGlyphs(tags: bits.tags, colors: bits.tagColors)
                if let progress = bits.runtimeProgress {
                    Text(progress)
                        .font(.init(MetricTypography.font(size: 10)))
                        .foregroundStyle(AppTheme.mutedText)
                        .lineLimit(1)
                        .frame(maxWidth: 51, alignment: .trailing)
                }
            }
            Spacer(minLength: 4)

            //
            //
            //
            ChangeDisclosureBadge(
                total: changeCount, pending: pendingCount,
                expanded: expanded, toggle: toggleExpanded, unmanaged: unmanagedCount
            )

            HStack(spacing: 4) {
                WorkspaceFeedbackButton(model: model, window: window, session: session.id)
                trailingControl
            }
        }
        .frame(height: RowView.rowHeight)
        // Session details live on the persistent icon. The trailing slot can
        // turn into an archive/close action while hovering over the row.
    }

    @ViewBuilder
    private var trailingControl: some View {
        if effectiveArchived {
            Image(systemName: "archivebox.fill")
                .font(.system(size: MacType.footnote))
                .foregroundStyle(AppTheme.mutedText)
                .frame(width: RowView.trailingSlot)
        } else if showsClose, !renaming {
            Button {
                if session.isAgentSession {
                    model.requestArchive(session)
                } else {
                    model.requestClose(session)
                }
            } label: {
                RowTrailingIcon {
                    Image(systemName: session.isAgentSession ? "archivebox" : "xmark")
                        .font(.system(size: MacType.caption, weight: .medium))
                        .foregroundStyle(AppTheme.mutedText)
                }
            }
            .buttonStyle(.plain)
            .help(session.isAgentSession ? "Archive Session" : "End Session")
        } else {
            StateBadge(
                id: session.id,
                state: effectiveState,
                interrupted: bits.interrupted,
                wantsAttention: !bits.restarting && bits.wantsAttention && !bits.interrupted,
                kind: session.kind,
                isShell: session.isShellSession
            )
            .frame(width: RowView.trailingSlot, height: 14)
        }
    }

    ///
    private var noteLine: some View {
        Group {
            if noting {
                TextField("What's Next…", text: $noteDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: MacType.footnote))
                    .foregroundStyle(AppTheme.text)
                    .focused($noteFocused)
                    .onSubmit { commitNote() }
                    .task(id: session.id) {
                        noteDraft = noteText
                        await Task.yield()
                        noteFocused = true
                    }
                    .onChange(of: noteFocused) { _, focused in if !focused { commitNote() } }
            } else {
                Text(noteText)
                    .font(.system(size: MacType.footnote))
                    .foregroundStyle(AppTheme.mutedText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(noteTooltip)
            }
        }
        .padding(.leading, 16 + 8)
        .padding(.trailing, DesignTokens.Space.small)
        .frame(height: RowView.noteLineHeight, alignment: .leading)
    }

    ///
    private var noteTooltip: String {
        guard let note else { return "" }
        guard let at = note.at else { return note.text }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = L10n.locale
        let when = formatter.localizedString(
            for: Date(timeIntervalSince1970: at), relativeTo: Date()
        )
        return L10n.tr("%@\n\nWritten %@", note.text, when)
    }

    private func commitNote() {
        model.setNote(noteDraft, for: session.id, in: window)
    }

    private func commit() {
        model.submitRename(session: session.id, to: draft)
    }

    private var describedState: String {
        let progress = effectiveArchived ? nil : session.progress?.summary
        return [stateDescription, progress].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var stateDescription: String {
        if session.isShellSession, case let .terminal(_, cwd, _, _) = session.kind {
            return machine + [bits.interrupted ? "Interrupted (origin machine offline)" : bits.restarting ? "Reopening" : session.shellStatusLabel ?? "Waiting for Input", shortenHome(cwd)].joined(separator: " · ")
        }
        if session.hostIsStale() {
            return L10n.tr("%@Running on an older Core (%@). Close and reopen the session to update. · %@", machine, session.hostBuild ?? L10n.tr("Unknown version"), currentState)
        }
        if bits.needsNewerCore {
            return L10n.tr("%@Changes unavailable. Update Core on that machine with texo remote install. · %@", machine, currentState)
        }
        if bits.needsHooks {
            return L10n.tr("%@No changes reported. Click Install or Trust at the bottom of the sidebar, then restart the agent. · %@", machine, currentState)
        }
        return machine + currentState
    }

    private var machine: String {
        machineLabel.map { L10n.tr("On %@ · ", $0) } ?? ""
    }

    private func scheduledText(nextAt: Date?, interval: TimeInterval?) -> String {
        var parts = ["Waiting for Scheduled Wake"]
        if let interval {
            let minutes = max(1, Int((interval / 60).rounded()))
            parts.append(interval >= 60 ? L10n.tr("Every %lld min", minutes) : L10n.tr("Every %lld sec", Int(interval)))
        }
        if let nextAt {
            parts.append(L10n.tr("Next: %@", nextAt.formatted(date: .omitted, time: .shortened)))
        }
        parts.append("Can Be Ignored")
        return parts.joined(separator: " · ")
    }

    private var currentState: String {
        if bits.interrupted { return "Interrupted (origin machine offline)" }
        if bits.restarting { return "Reopening" }
        return switch session.state {
        case let .waiting(why): why.map { L10n.tr("Waiting for you: %@", SessionState.displayReason($0)) } ?? "Waiting on You"
        case let .scheduled(nextAt, interval): scheduledText(nextAt: nextAt, interval: interval)
        case let .busy(what): what.map(SessionState.displayReason) ?? L10n.tr("Running")
        case let .exited(code): code == 0 ? "Finished" : L10n.tr("Exited (%lld)", Int64(code))
        case .idle:
            switch session.kind {
            case let .terminal(_, cwd, _, _): shortenHome(cwd)
            case let .agentStream(_, cwd, _, _): shortenHome(cwd)
            case let .web(url, _, _):
                bits.webProfileName.map { "\($0) · \(url)" } ?? url
            case let .file(path): path
            case .page: ""
            }
        }
    }

    private func shortenHome(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }
}

struct SessionIcon: View {
    let program: String
    let kind: SessionKind
    let favicon: FaviconStore.Icon?
    var sidebar = false

    var body: some View {
        let icon = MenuIcon.session(program: program, kind: kind)
        Group {
            if let image = sidebar ? icon?.baseImage : icon?.image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                if case .web = kind, let favicon {
                    SiteIcon(icon: favicon)
                } else if case .file = kind {
                    WorkspaceUtilityIcon(utility: .folder)
                } else if case .terminal = kind {
                    WorkspaceUtilityIcon(utility: .terminal)
                } else if case .web = kind {
                    WorkspaceUtilityIcon(utility: .web)
                } else {
                    fallbackIcon
                        .font(.system(size: MacType.footnote, weight: .medium))
                        .foregroundStyle(tint)
                }
            }
        }
        .frame(width: 16, height: 16)
    }

    private var tint: Color { AppTheme.mutedText }

    ///
    ///
    private var fallbackIcon: Image {
        switch kind {
        case .web: WebIcon.image(size: 16)
        case .file: Image(systemName: "folder.fill")
        case .page: Image(systemName: "rectangle.stack")
        case .agentStream: Image(systemName: "bubble.left.and.bubble.right")
        case .terminal:
            switch program {
            case "claude": Image(systemName: "sparkle")
            case "codex": Image(systemName: "chevron.left.forwardslash.chevron.right")
            default: Image(systemName: "terminal")
            }
        }
    }
}

///
///
private struct SiteIcon: View {
    let icon: FaviconStore.Icon

    private static let side: CGFloat = 14

    var body: some View {
        Image(nsImage: icon.image)
            .resizable()
            .frame(width: Self.side, height: Self.side)
            .clipShape(RoundedRectangle(
                cornerRadius: icon.isFilledSquare ? Self.side * 0.22 : 0, style: .continuous
            ))
    }
}

///
///
///
/// ```
/// ```
///
///
///
///
///
///
///
struct PriorityGlyph: View {
    let priority: SidebarLayout.Priority

    ///
    private static let size: CGFloat = 8

    var body: some View {
        shape
            .frame(width: Self.size, height: 14)
            .layoutPriority(1)
    }

    @ViewBuilder
    private var shape: some View {
        switch priority {
        case .high:
            VStack(spacing: -Self.size * 0.31) {
                Image(systemName: "chevron.up")
                Image(systemName: "chevron.up")
            }
            .font(.system(size: Self.size, weight: .bold))
            .foregroundStyle(AppTheme.priorityHigh)
        case .normal:
            VStack(spacing: Self.size * 0.28) {
                Capsule().frame(height: Self.size * 0.22)
                Capsule().frame(height: Self.size * 0.22)
            }
            .frame(width: Self.size * 0.86)
            .foregroundStyle(AppTheme.priorityNormal)
        case .low:
            Image(systemName: "chevron.down")
                .font(.system(size: Self.size, weight: .bold))
                .foregroundStyle(AppTheme.priorityLow)
        case .none:
            EmptyView()
        }
    }
}

///
///
///
struct SuspendMarkPalette {
    var fill: Color = AppTheme.suspendMark
    var ink: Color = AppTheme.sidebar
}

private struct SuspendMarkPaletteKey: EnvironmentKey {
    static let defaultValue = SuspendMarkPalette()
}

extension EnvironmentValues {
    var suspendMarkPalette: SuspendMarkPalette {
        get { self[SuspendMarkPaletteKey.self] }
        set { self[SuspendMarkPaletteKey.self] = newValue }
    }
}

struct SuspendGlyph: View {
    let suspended: Bool
    @Environment(\.suspendMarkPalette) private var palette

    ///
    ///
    ///
    ///
    ///
    private static let size: CGFloat = 8

    var body: some View {
        if suspended {
            Image(systemName: "pause.fill")
                .font(.system(size: Self.size, weight: .bold))
                .foregroundStyle(palette.ink)
                .padding(.horizontal, DesignTokens.Space.tight)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: MacRadius.small).fill(palette.fill)
                )
                .frame(height: 14)
                .layoutPriority(1)
        }
    }
}

private struct StateBadge: NSViewRepresentable {
    let id: String
    let state: SessionState
    let interrupted: Bool
    let wantsAttention: Bool
    let kind: SessionKind
    let isShell: Bool

    private var busy: Bool { if case .busy = state { true } else { false } }

    ///
    private var showsDot: Bool {
        if interrupted { return true }
        return switch kind {
        case .terminal: true
        case .agentStream: true
        case .web: busy
        case .file, .page: false
        }
    }

    private var phase: StatusSignalView.Phase {
        StatusSignalView.phase(state, wantsAttention: wantsAttention, interrupted: interrupted, showsDot: showsDot)
    }

    private var ink: Color {
        if interrupted { return AppTheme.stateIdle }
        return switch state {
        case .waiting: AppTheme.stateWaiting
        case .busy: AppTheme.stateBusy
        case .scheduled: AppTheme.stateScheduled
        case .idle: AppTheme.stateIdle
        case let .exited(code): code == 0 ? AppTheme.stateIdle : AppTheme.stateFailed
        }
    }

    func makeNSView(context _: NSViewRepresentableContext<Self>) -> StatusSignalView { StatusSignalView() }

    func updateNSView(_ view: StatusSignalView, context _: NSViewRepresentableContext<Self>) {
        view.configure(identity: id, phase: phase, glow: wantsAttention, palette: .init(
            ink: NSColor(ink), passed: NSColor(AppTheme.statePassed), onPassed: NSColor(AppTheme.sidebar)))
    }
}

///
///
///
///
///
struct BusyRing: View {
    let color: Color
    var size: CGFloat = 14

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        BusyRingLayer(color: color.opacity(0.75), spinning: !reduceMotion)
            .frame(width: size, height: size)
    }
}

struct BusyRingLayer: NSViewRepresentable {
    let color: Color
    let spinning: Bool

    func makeNSView(context _: NSViewRepresentableContext<Self>) -> BusyRingLayerView {
        BusyRingLayerView()
    }

    func updateNSView(_ view: BusyRingLayerView, context _: NSViewRepresentableContext<Self>) {
        view.configure(color: NSColor(color), spinning: spinning)
    }
}

final class BusyRingLayerView: NSView {
    private let ring = CAShapeLayer()
    private var stroke: NSColor = .clear
    private var spinning = false

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        ring.fillColor = nil
        ring.lineWidth = 2
        ring.lineCap = .round
        layer?.addSublayer(ring)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("BusyRingLayerView 不走 nib") }

    override func hitTest(_: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshStroke()
    }

    private func refreshStroke() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            ring.strokeColor = stroke.cgColor
        }
        CATransaction.commit()
    }

    func configure(color: NSColor, spinning: Bool) {
        stroke = color
        refreshStroke()
        ring.strokeEnd = spinning ? 0.75 : 1
        self.spinning = spinning
        syncAnimation()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.frame = bounds
        ring.path = CGPath(ellipseIn: bounds, transform: nil)
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scale = window?.backingScaleFactor { ring.contentsScale = scale }
        syncAnimation()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let scale = window?.backingScaleFactor { ring.contentsScale = scale }
    }

    private static let spinKey = "ctx.busy-ring.spin"

    private func syncAnimation() {
        guard spinning, window != nil else {
            ring.removeAnimation(forKey: Self.spinKey)
            return
        }
        guard ring.animation(forKey: Self.spinKey) == nil else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = -2 * Double.pi
        spin.duration = MacMotion.spin
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        ring.add(spin, forKey: Self.spinKey)
    }
}
