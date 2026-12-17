import AppKit
import Combine
import SwiftUI
import TexoCore


@MainActor
enum SettingsSections {
    static func spinner() -> NSProgressIndicator {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimation(nil)
        return spinner
    }


    ///
    static func language() -> SettingsPart {
        let languages = UILanguage.allCases
        let names: [UILanguage: String] = [.system: "System", .simplifiedChinese: "简体中文", .english: "English"]
        var part: SettingsRebuildingPart!
        part = SettingsRebuildingPart(signature: { L10n.currentLanguage().rawValue }) {
            let current = L10n.currentLanguage()
            let options = languages.map { (title: names[$0] ?? $0.rawValue, enabled: true) }
            let menu = ToolKit.choiceMenu(options, selected: languages.firstIndex(of: current) ?? 0) { index in
                L10n.apply(languages[index])
                part?.refresh(force: true)
            }
            let effectiveName = L10n.effective == .english ? "English" : "简体中文"
            let detail = L10n.tr("Restart Texo to apply. Current: %@.", effectiveName)
                + " " + L10n.tr("Uses English when the system language is not Chinese.")
            return SettingsKit.group("Language", rows: [
                ToolKit.row("Interface Language", detail: detail, control: menu),
            ])
        }
        return part
    }


    static func macUpdate(_ updater: MacAppUpdate) -> SettingsPart {
        SettingsRebuildingPart(signature: {
            ["\(updater.enabled)", "\(updater.phase)", updater.message, updater.release?.versionName ?? "", updater.release?.notes ?? ""] as [String]
        }) {
            if !updater.enabled {
                let row = ToolKit.row(
                    "Source Build",
                    detail: "This build has no auto-update. Update from GitHub Releases or rebuild from source.",
                    control: ToolKit.label("Off", size: MacType.secondary, color: NativePanePalette.mutedText)
                )
                return SettingsKit.group("App Updates", rows: [row])
            }
            let control: NSView
            if updater.busy {
                control = spinner()
            } else if updater.phase == .ready {
                control = ToolKit.button("Restart to Update", .primary) { updater.install() }
            } else if updater.phase == .failed, updater.release != nil {
                control = ToolKit.button("Retry") {
                    if updater.hasStagedUpdate { updater.install() } else { updater.check(automatic: false) }
                }
            } else {
                control = ToolKit.button("Check for Updates") { updater.check() }
            }
            let detail: String
            if updater.phase == .ready, let release = updater.release {
                detail = L10n.tr("Version %@ is ready (%.1f MB)", release.versionName, Double(release.size) / 1024 / 1024)
            } else if !updater.message.isEmpty {
                detail = updater.message
            } else {
                detail = "Downloads automatically in the background from Texo's official update channel"
            }
            var rows: [NSView] = [ToolKit.row("Check for Updates", detail: detail, control: control)]
            if [.ready, .failed].contains(updater.phase),
               let notes = updater.release?.notes.trimmingCharacters(in: .whitespacesAndNewlines),
               !notes.isEmpty {
                rows.append(releaseNotes(notes))
            }
            return SettingsKit.group("App Updates", rows: rows,
                footer: "Checks periodically and downloads updates silently in the background. Click Restart to Update when ready; accounts, layout, and running sessions are preserved.")
        }
    }

    private static func releaseNotes(_ text: String) -> NSView {
        let (box, textView) = ToolKit.textView(text, minHeight: 56) { _ in }
        textView.isEditable = false
        textView.textStorage?.setAttributedString(UpdatePresentation.notes(text))
        box.heightAnchor.constraint(lessThanOrEqualToConstant: 120).isActive = true
        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        box.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(box)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            box.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: DesignTokens.Space.small),
            box.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -DesignTokens.Space.treeIndent),
        ])
        return wrapper
    }


    static func diagnostics(_ service: DiagnosticSummaryService, signedIn: @escaping () -> Bool) -> SettingsPart {
        final class State { var preview = false }
        let state = State()
        var part: SettingsRebuildingPart!
        part = SettingsRebuildingPart(signature: {
            [service.lastSummary ?? "", "\(service.copying)", service.error ?? "",
             "\(service.copiedAt?.timeIntervalSince1970 ?? 0)", "\(state.preview)"] as [String]
        }) {
            var buttons: [NSView] = []
            if service.lastSummary != nil {
                buttons.append(ToolKit.button(state.preview ? "Hide Summary" : "Preview") {
                    state.preview.toggle()
                    part?.refresh()
                })
            }
            if service.copying {
                buttons.append(spinner())
            } else {
                buttons.append(ToolKit.button("Copy Diagnostics") {
                    Task { await service.copySanitizedSummary(syncSignedIn: signedIn()) }
                })
            }
            let detail: String
            if let error = service.error {
                detail = error
            } else if let at = service.copiedAt {
                detail = L10n.tr("Redacted summary copied at %@. You can now paste it.", at.formatted(date: .omitted, time: .shortened))
            } else {
                detail = "Runs texo doctor to check Core and CLI status while removing sensitive data."
            }
            var rows: [NSView] = [ToolKit.row("Sanitized Diagnostics", detail: detail, control: ToolKit.hstack(buttons, spacing: 8))]
            if state.preview, let summary = service.lastSummary {
                rows.append(preview(summary))
            }
            return SettingsKit.group("Diagnostics", rows: rows, footer: "The summary contains only versions, sync mode, CLI install state, and Core health.")
        }
        return part
    }

    static func preview(_ text: String) -> NSView {
        let (scroll, textView) = ToolKit.textView(text, minHeight: 60) { _ in }
        textView.isEditable = false
        textView.font = .monospacedSystemFont(ofSize: MacType.secondary, weight: .regular)
        textView.textColor = NativePanePalette.mutedText
        scroll.heightAnchor.constraint(lessThanOrEqualToConstant: 160).isActive = true
        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: wrapper.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -10),
        ])
        return wrapper
    }

    static func iconButton(_ symbol: String, help: String, tint: NSColor = NativePanePalette.text,
                           action: @escaping () -> Void) -> NativeCustomButton {
        let tip = L10n.tr(help)
        let button = ToolKit.button("", .secondary, action: action)
        button.iconImage = NativePanePalette.symbol(symbol, size: MacType.secondary)
        button.titleColor = tint
        button.toolTip = tip
        button.accessibilityCustomLabel = tip
        button.constraints.filter { $0.firstAttribute == .width }.forEach { button.removeConstraint($0) }
        button.widthAnchor.constraint(equalToConstant: 30).isActive = true
        return button
    }
}

///
@MainActor
final class ArchiveSettingsPart: SettingsPart {
    static let pageSize = 60
    static let pageStep = 200

    let view: NSView
    private let model: WorkspaceModel
    private let field: SettingsTextField
    private let list: SettingsRebuildingPart
    private var search = ""
    private var limit = ArchiveSettingsPart.pageSize

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    init(model: WorkspaceModel) {
        self.model = model
        let (box, field) = SettingsKit.field("", placeholder: "Search titles or session IDs", width: nil, id: "archive.search")
        self.field = field
        var rowsRef: (() -> [Session])?
        let list = SettingsRebuildingPart(signature: { [weak model] in
            guard let model else { return [String]() }
            let rows = rowsRef?() ?? []
            return [String(rows.count)] + rows.prefix(ArchiveSettingsPart.pageSize * 10).map {
                "\($0.id)|\($0.task ?? $0.contentTitle ?? $0.title)|\(model.pendingRemoteArchiveIDs.contains($0.id))|\($0.origin?.name ?? "")"
            } + ["\(model.brokerLink.isConnected)", model.archiveConnectedSources.sorted().joined(separator: ",")]
        }) { NSView() }
        self.list = list
        let card = ToolKit.card(
            ToolKit.vstack([SettingsKit.padded(box, vertical: 8), ToolKit.divider(), list.view], spacing: 0),
            insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        )
        let stack = ToolKit.vstack([
            ToolKit.title("Archived Sessions"),
            card,
            SettingsKit.footer("Archived records are kept on this Mac; restoring returns the session to its workspace."),
        ], spacing: 8)
        stack.setCustomSpacing(10, after: card)
        view = stack
        rowsRef = { [weak self] in self?.rows ?? [] }
        list.rebuild = { [weak self] in self?.buildList() ?? NSView() }
        field.onChange = { [weak self] text in
            self?.search = text
            self?.limit = ArchiveSettingsPart.pageSize
            self?.list.refresh()
        }
        list.refresh(force: true)
    }

    private var rows: [Session] { ArchiveView.matching(model.archivedSessions, query: search) }

    func refresh() { list.refresh() }

    private func title(_ session: Session) -> String { session.task ?? session.contentTitle ?? session.title }

    private func buildList() -> NSView {
        let rows = rows
        guard !rows.isEmpty else {
            return SettingsKit.caption(search.isEmpty ? "No archived sessions" : "No matching archived sessions", vertical: MacSpace.x12)
        }
        let ids = Set(rows.prefix(limit).map(\.id))
        var names: [String: String] = [:]
        for workspace in model.workspaces.list {
            for member in workspace.members where ids.contains(member) { names[member] = workspace.name }
        }
        var views: [NSView] = []
        for (index, session) in rows.prefix(limit).enumerated() {
            if index > 0 { views.append(ToolKit.divider()) }
            views.append(row(session, workspace: names[session.id]))
        }
        if rows.count > limit {
            views.append(ToolKit.divider())
            let more = ToolKit.button(L10n.tr("Load more (%lld remaining)", rows.count - limit), .text) { [weak self] in
                guard let self else { return }
                self.limit += Self.pageStep
                self.list.refresh(force: true)
            }
            more.titleColor = NativePanePalette.mutedText
            let holder = SettingsKit.padded(ToolKit.hstack([ToolKit.spacer(), more, ToolKit.spacer()], spacing: 0),
                                          vertical: SettingsKit.Metrics.rowVerticalPadding)
            views.append(holder)
        }
        return ToolKit.vstack(views, spacing: 0)
    }

    private func row(_ session: Session, workspace: String?) -> NSView {
        var meta: [NSView] = []
        if let workspace { meta.append(ToolKit.label(workspace, size: MacType.secondary, color: NativePanePalette.mutedText)) }
        meta.append(ToolKit.label(Self.formatter.string(from: Date(timeIntervalSince1970: Double(session.createdAt) / 1000)),
                                  size: MacType.secondary, color: NativePanePalette.mutedText))
        if model.pendingRemoteArchiveIDs.contains(session.id) {
            meta.append(ToolKit.label("Syncs when connected", size: MacType.secondary, color: NativePanePalette.mutedText))
        }
        meta.append(ToolKit.label(session.id, color: NativePanePalette.mutedText, font: .monospacedSystemFont(ofSize: MacType.secondary, weight: .regular)))
        let texts = ToolKit.vstack([ToolKit.label(title(session)), ToolKit.hstack(meta, spacing: 8)], spacing: MacSpace.x2, stretch: false)
        texts.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let model = model, id = session.id
        let restore = ToolKit.button("Restore") { Task { await model.restoreArchived(session: id) } }
        restore.isEnabled = !(session.origin == nil && !model.brokerLink.isConnected)
        let delete = SettingsSections.iconButton("trash", help: "Delete Session Record") { [weak self] in self?.confirmDelete(id) }
        delete.isEnabled = model.archiveConnectedSources.contains(session.origin?.name ?? "")
        let line = ToolKit.hstack([texts, ToolKit.spacer(), restore, delete], spacing: 16)
        line.setCustomSpacing(8, after: restore)
        return SettingsKit.padded(line, vertical: SettingsKit.Metrics.rowVerticalPadding)
    }

    private func confirmDelete(_ id: String) {
        guard let window = view.window else { return }
        let model = model
        ConfirmSheet.present(.init(title: "Delete this archived session?", message: "It is removed from Texo and cannot be recovered from the archive.", action: "Delete"),
                             in: window, onCancel: {}, onConfirm: { Task { await model.close(session: id) } })
    }
}

///
@MainActor
final class WebProfilesPart: SettingsPart {
    private let model: WorkspaceModel
    private let part: SettingsRebuildingPart
    private var adding = false
    private var draftName = ""
    var view: NSView { part.view }

    init(model: WorkspaceModel) {
        self.model = model
        part = SettingsRebuildingPart(signature: { [model] in
            model.settings.webProfiles.map { "\($0.id)|\($0.name)|\($0.paletteIndex)|\(WebProfilesPart.tabCount($0, model))" }
        }) { NSView() }
        part.rebuild = { [weak self] in self?.build() ?? NSView() }
        part.refresh(force: true)
    }

    func refresh() { part.refresh() }

    static func tabCount(_ profile: WebProfile, _ model: WorkspaceModel) -> Int {
        model.sessions.filter { $0.webProfile == profile.token }.count
    }

    private func build() -> NSView {
        let model = model
        var rows: [NSView] = [ToolKit.row("Default", detail: "Used for web tabs without a specific profile.")]
        for profile in model.settings.webProfiles {
            let count = Self.tabCount(profile, model)
            let dot = ToolKit.Dot(NSColor(AppTheme.profileColor(profile.paletteIndex)))
            let name = SettingsTextField()
            name.identifier = NSUserInterfaceItemIdentifier(rawValue: "profile.\(profile.id)")
            name.stringValue = profile.name
            name.placeholderString = L10n.tr("Name")
            name.isBordered = false
            name.drawsBackground = false
            name.focusRingType = .none
            name.font = .systemFont(ofSize: MacType.list)
            name.textColor = NativePanePalette.text
            name.translatesAutoresizingMaskIntoConstraints = false
            let id = profile.id
            name.onCommit = { model.renameWebProfile(id, to: $0) }
            let texts = ToolKit.vstack([name, ToolKit.label(count == 0 ? "Not in use" : L10n.tr("Tabs using this profile: %lld", count),
                                                            size: 12, color: NativePanePalette.mutedText)], spacing: 4)
            let remove = ToolKit.button("Delete…") { [weak self] in self?.confirmRemove(profile) }
            rows.append(SettingsKit.padded(ToolKit.hstack([dot, texts, remove], spacing: 12), vertical: SettingsKit.Metrics.rowVerticalPadding))
        }
        if adding {
            let (box, field) = SettingsKit.field(draftName, placeholder: "e.g. Work, Personal, Client A", width: 220, id: "profile.new")
            let create = ToolKit.button("Add") { [weak self] in self?.submit() }
            create.isEnabled = !draftName.trimmingCharacters(in: .whitespaces).isEmpty
            field.onChange = { [weak self, weak create] text in
                self?.draftName = text
                create?.isEnabled = !text.trimmingCharacters(in: .whitespaces).isEmpty
            }
            field.onSubmit = { [weak self] in self?.submit() }
            let cancel = ToolKit.button("Cancel") { [weak self] in
                self?.adding = false
                self?.draftName = ""
                self?.part.refresh(force: true)
            }
            rows.append(ToolKit.row("Profile Name", control: ToolKit.hstack([box, cancel, create], spacing: 8)))
            DispatchQueue.main.async { [weak field] in field?.window?.makeFirstResponder(field) }
        } else {
            let add = ToolKit.button("New Profile…") { [weak self] in
                self?.adding = true
                self?.part.refresh(force: true)
            }
            rows.append(SettingsKit.padded(ToolKit.hstack([ToolKit.spacer(), add], spacing: 0), vertical: SettingsKit.Metrics.rowVerticalPadding))
        }
        return SettingsKit.group("Web Profiles", rows: rows, footer: [
            "Each profile has its own cookies and local storage, so the same site can sign in to different accounts per profile.",
            "Right-click a web tab in the sidebar to switch profiles; pages opened in a group use the group's profile by default.",
        ].joined(separator: "\n"))
    }

    private func submit() {
        let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        adding = false
        draftName = ""
        model.addWebProfile(name: trimmed)
        part.refresh(force: true)
    }

    private func confirmRemove(_ profile: WebProfile) {
        guard let window = view.window else { return }
        let count = Self.tabCount(profile, model)
        let warning = "Sign-ins, cookies, and local storage for this profile will be deleted from disk. This cannot be undone."
        let model = model
        ConfirmSheet.present(.init(title: L10n.tr("Delete profile “%@”?", profile.name),
                                   message: count == 0 ? warning : warning + L10n.tr(" The %lld tabs using it will reload with the default profile.", count),
                                   action: "Delete and Erase Data"),
                             in: window, onCancel: {}, onConfirm: { Task { await model.removeWebProfile(profile) } })
    }
}

@MainActor
final class PasswordsPart: SettingsPart {
    private let model: WorkspaceModel
    private let vault: WebCredentialVault
    private let unlock: PasswordUnlock
    private let list: SettingsRebuildingPart
    private let filterBox: NSView
    private let filterField: SettingsTextField
    let view: NSView
    private var logins: [SavedLogin] = []
    private var blocked: [WebFormSite] = []
    private var filter = ""
    private var revealed: Set<String> = []
    private var editing: String?
    private var draft = ""

    init(model: WorkspaceModel, vault: WebCredentialVault = .shared, unlock: PasswordUnlock? = nil) {
        self.model = model
        self.vault = vault
        self.unlock = unlock ?? PasswordUnlock()
        let (box, field) = SettingsKit.field("", placeholder: "Filter by site or account", width: nil, id: "passwords.filter")
        filterBox = SettingsKit.padded(box, vertical: 8)
        filterField = field
        list = SettingsRebuildingPart(signature: { [] as [String] }) { NSView() }
        let body = ToolKit.vstack([filterBox, list.view], spacing: 0)
        let card = ToolKit.card(body, insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12))
        let footer = SettingsKit.footer("")
        let stack = ToolKit.vstack([ToolKit.title("Saved Passwords"), card, footer], spacing: 8)
        stack.setCustomSpacing(10, after: card)
        view = stack
        self.footerLabel = footer
        field.onChange = { [weak self] text in
            self?.filter = text
            self?.render()
        }
        list.rebuild = { [weak self] in self?.buildList() ?? NSView() }
        reload()
    }

    private let footerLabel: NSTextField

    func refresh() { reload() }

    private func reload() {
        let forms = vault.savedFormKeys().map { SavedLogin(kind: .form($0), user: $0.user) }
        let auth = vault.savedKeys().map { SavedLogin(kind: .auth($0), user: vault.credential(for: $0)?.user ?? "") }
        logins = (forms + auth).sorted { ($0.host, $0.user, $0.detail) < ($1.host, $1.user, $1.detail) }
        blocked = vault.blockedFormSites().sorted { $0.host < $1.host }
        render()
    }

    private var signature: [String] {
        logins.map { $0.id + "|" + ($0.subtitle(profileName: profileName($0.profile))) }
            + blocked.map(\.identity) + [filter, revealed.sorted().joined(separator: ","), editing ?? ""]
    }
    private var lastSignature: [String]?

    private func render() {
        filterBox.isHidden = !(logins.count > 6)
        var lines = ["Touch ID or this Mac's login password is required before revealing, copying, or changing a password.",
                     "After signing in to sync, passwords are synced to your other devices, encrypted."]
        if logins.contains(where: { $0.isAuth }) { lines.append("\"Server Login\" is for passwords a site requests through the system dialog (HTTP authentication).") }
        footerLabel.attributedStringValue = SettingsKit.footerLines(lines)
        let next = signature
        guard next != lastSignature else { return }
        lastSignature = next
        list.refresh(force: true)
    }

    private var shown: [SavedLogin] {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return logins }
        return logins.filter { $0.host.contains(needle) || $0.user.lowercased().contains(needle) }
    }

    private var blockedShown: [WebFormSite] {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return blocked }
        return blocked.filter { $0.host.contains(needle) }
    }

    private func buildList() -> NSView {
        if logins.isEmpty, blocked.isEmpty {
            return SettingsKit.caption("No saved passwords yet. When you sign in on a website, Texo offers to save it.", vertical: SettingsKit.Metrics.rowVerticalPadding)
        }
        var items: [NSView] = []
        for (index, login) in shown.enumerated() {
            if index > 0 { items.append(ToolKit.divider()) }
            items.append(row(login))
        }
        for site in blockedShown {
            items.append(ToolKit.divider())
            let restore = ToolKit.button("Ask Again") { [weak self] in
                self?.vault.unblockForm(site)
                self?.reload()
            }
            let texts = ToolKit.vstack([ToolKit.label(site.host), ToolKit.label("Never Save", size: MacType.secondary, color: NativePanePalette.mutedText)], spacing: 4)
            items.append(SettingsKit.padded(ToolKit.hstack([SettingsKit.inset(texts, top: 6), restore], spacing: 8, alignment: .top), vertical: SettingsKit.Metrics.rowVerticalPadding))
        }
        return ToolKit.vstack(items, spacing: 0)
    }

    private func row(_ login: SavedLogin) -> NSView {
        let texts = ToolKit.vstack([ToolKit.label(login.host),
                                    ToolKit.label(login.subtitle(profileName: profileName(login.profile)), size: MacType.secondary,
                                                  color: NativePanePalette.mutedText)], spacing: 4)
        var top: [NSView] = [texts]
        let id = login.id
        if editing != id {
            let shownNow = revealed.contains(id)
            top.append(ToolKit.button(shownNow ? "Hide" : "Show") { [weak self] in
                guard let self else { return }
                if self.revealed.contains(id) { self.revealed.remove(id); self.render() }
                else { self.unlock.run("Reveal Saved Password") { [weak self] in self?.revealed.insert(id); self?.render() } }
            })
            top.append(ToolKit.button("Copy") { [weak self] in
                self?.unlock.run("Copy Saved Password") { [weak self] in self?.copy(login) }
            })
            let more = NativeCustomButton(frame: .zero)
            more.iconImage = NativePanePalette.symbol("ellipsis", size: MacType.secondary)
            more.titleColor = NativePanePalette.text
            more.hoverFill = NativePanePalette.surfaceHover
            more.toolTip = L10n.tr("More")
            more.accessibilityCustomLabel = L10n.tr("More")
            more.translatesAutoresizingMaskIntoConstraints = false
            more.widthAnchor.constraint(equalToConstant: 24).isActive = true
            more.heightAnchor.constraint(equalToConstant: 24).isActive = true
            more.onTap = { [weak self, weak more] in
                guard let self, let more else { return }
                let menu = TexoMenu.make()
                menu.addSection(L10n.tr("Password"))
                menu.addActionItem(title: L10n.tr("Change Password…")) { [weak self] in
                    self?.unlock.run("Change Saved Password") { [weak self] in self?.beginEdit(login) }
                }
                menu.addSection(L10n.tr("Danger Zone"))
                menu.addActionItem(title: L10n.tr("Delete…")) { [weak self] in self?.confirmRemove(login) }
                menu.popUp(positioning: nil, at: NSPoint(x: 0, y: more.bounds.height + 4), in: more)
            }
            top.append(more)
        }
        top[0] = SettingsKit.inset(texts, top: 6)
        let head = ToolKit.hstack(top, spacing: 8, alignment: .top)
        head.setCustomSpacing(12, after: top[0])
        var parts: [NSView] = [head]
        if revealed.contains(id), editing != id {
            let secret = ToolKit.label(password(login) ?? "(Unreadable)", font: .monospacedSystemFont(ofSize: MacType.secondary, weight: .regular))
            secret.isSelectable = true
            parts.append(secret)
        }
        if editing == id {
            let (box, field) = SettingsKit.secureField(draft, placeholder: "New Password", width: nil, id: "passwords.edit")
            field.onChange = { [weak self] in self?.draft = $0 }
            field.onSubmit = { [weak self] in self?.commitEdit(login) }
            let cancel = ToolKit.button("Cancel") { [weak self] in
                self?.editing = nil
                self?.draft = ""
                self?.render()
            }
            let save = ToolKit.button("Save") { [weak self] in self?.commitEdit(login) }
            parts.append(ToolKit.hstack([box, cancel, save], spacing: 8))
            DispatchQueue.main.async { [weak field] in field?.window?.makeFirstResponder(field) }
        }
        return SettingsKit.padded(ToolKit.vstack(parts, spacing: 4), vertical: SettingsKit.Metrics.rowVerticalPadding)
    }

    private func password(_ login: SavedLogin) -> String? {
        switch login.kind {
        case let .form(key): vault.formCredential(for: key)?.password
        case let .auth(key): vault.credential(for: key)?.password
        }
    }

    private func copy(_ login: SavedLogin) {
        guard let password = password(login) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(password, forType: .string)
    }

    private func beginEdit(_ login: SavedLogin) {
        editing = login.id
        draft = ""
        revealed.remove(login.id)
        render()
    }

    private func commitEdit(_ login: SavedLogin) {
        let password = draft
        editing = nil
        draft = ""
        if !password.isEmpty {
            switch login.kind {
            case let .form(key): vault.saveForm(WebCredential(user: key.user, password: password), for: key.site)
            case let .auth(key): vault.save(WebCredential(user: login.user, password: password), for: key)
            }
        }
        reload()
    }

    private func confirmRemove(_ login: SavedLogin) {
        guard let window = view.window else { return }
        ConfirmSheet.present(.init(title: L10n.tr("Delete the password for %@ on %@?", login.user, login.host),
                                   message: "Deletes it from this Mac and all synced devices.", action: "Delete"),
                             in: window, onCancel: {}, onConfirm: { [weak self] in
            guard let self else { return }
            switch login.kind {
            case let .form(key): self.vault.removeForm(key)
            case let .auth(key): self.vault.remove(key)
            }
            self.revealed.remove(login.id)
            self.reload()
        })
    }

    private func profileName(_ token: String) -> String? {
        guard token != WebProfile.defaultToken else { return nil }
        return model.settings.webProfiles.first { $0.token == token }?.name
    }
}

///
@MainActor
final class SyncSettingsPart: SettingsPart {
    private let model: WorkspaceModel
    private let sync: SyncCoordinator
    private let comingSoon: Bool
    private let serverField: SettingsTextField
    private let rest: SettingsRebuildingPart
    private let footer: NSTextField
    let view: NSView
    private var email = ""
    private var password = ""
    private var busy = false
    private var busyAction: String?
    private var expanded: Bool
    private var askingForCard = false
    private var cardPassword = ""
    private weak var emailField: SettingsTextField?
    private weak var passwordField: SettingsSecureField?
    private weak var cardPasswordField: SettingsSecureField?

    init(model: WorkspaceModel, expanded: Bool = false, comingSoon: Bool = BuildDistribution.current.syncComingSoon) {
        self.model = model
        sync = model.sync
        self.comingSoon = comingSoon
        self.expanded = expanded
        let (box, field) = SettingsKit.field(model.settings.syncServer, placeholder: "https://…", width: 260, ascii: true, id: "sync.server")
        serverField = field
        rest = SettingsRebuildingPart(signature: { [] as [String] }) { NSView() }
        footer = SettingsKit.footer("")
        if comingSoon {
            let badge = ToolKit.label("Coming Soon", size: MacType.secondary, color: NativePanePalette.mutedText)
            let row = ToolKit.row("Texo Cloud Sync and Accounts", detail: "Currently local-only: all terminals, agents, and passwords stay on this Mac.", control: badge)
            let card = ToolKit.card(row, insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12))
            let stack = ToolKit.vstack([ToolKit.title("Sync"), card, footer], spacing: 8)
            stack.setCustomSpacing(10, after: card)
            view = stack
            refresh()
            return
        }
        let serverRow = ToolKit.row("Sync Server", detail: "Leave empty to stay offline. Passwords remain on this Mac.", control: box)
        let card = ToolKit.card(ToolKit.vstack([serverRow, rest.view], spacing: 0), insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12))
        let stack = ToolKit.vstack([ToolKit.title("Sync"), card, footer], spacing: 8)
        stack.setCustomSpacing(10, after: card)
        view = stack
        field.onCommit = { [weak self] _ in self?.commitServer() }
        rest.rebuild = { [weak self] in self?.build() ?? NSView() }
        refresh()
    }

    private var signature: [String] {
        [model.settings.syncServerURL == nil ? "" : "server", sync.account ?? "", String(describing: sync.state),
         "\(sync.networkBusy)", String(describing: sync.networkStatus), sync.networkError ?? "",
         String(describing: sync.hasRecovery), sync.relayError ?? "",
         "\(expanded)", "\(askingForCard)", "\(busy)", busyAction ?? ""]
    }
    private var last: [String]?

    func refresh() {
        if comingSoon {
            footer.attributedStringValue = SettingsKit.footerLines([
                "End-to-end encrypted sync and account networking arrive with **Texo Cloud**. Until then the app connects to no sync server.",
            ])
            return
        }
        serverField.show(model.settings.syncServer)
        var lines = ["**End-to-end encrypted:** Data is encrypted on your device before upload.",
                     "**Keep your recovery card safe:** A forgotten master password can only be recovered with your recovery card.",
                     "Website sign-ins are not synced and must be signed in again on other devices."]
        if model.settings.syncServerURL == nil { lines.append("Leave the server empty to stay offline. Passwords stay on this Mac and autofill normally.") }
        footer.attributedStringValue = SettingsKit.footerLines(lines)
        let next = signature
        guard next != last else { return }
        last = next
        rest.refresh(force: true)
    }

    private func build() -> NSView {
        var items: [NSView] = []
        if model.settings.syncServerURL != nil {
            items.append(ToolKit.divider())
            if let account = sync.account {
                items += [signedIn(account), ToolKit.divider(), networkRow(), ToolKit.divider(),
                          recoveryRow()]
            } else {
                items += signInForm()
            }
        }
        if case let .failed(message) = sync.state {
            let icon = ToolKit.icon("exclamationmark.triangle", size: MacType.secondary, color: SidebarInk.stateWaiting)
            items.append(SettingsKit.padded(
                ToolKit.hstack([icon, ToolKit.label(message, size: MacType.secondary, color: SidebarInk.stateWaiting, wraps: true)],
                               spacing: DesignTokens.Space.small, alignment: .top),
                vertical: 8
            ))
        }
        if let error = sync.relayError {
            let label = ToolKit.label(error, size: MacType.secondary, color: SidebarInk.stateFailed, wraps: true)
            label.isSelectable = true
            items.append(SettingsKit.padded(label, vertical: 8))
        }
        return ToolKit.vstack(items, spacing: 0)
    }

    private func perform(action: String? = nil, _ work: @escaping @MainActor () async -> Void) {
        busy = true
        busyAction = action
        refresh()
        Task { @MainActor [weak self] in
            await work()
            self?.busy = false
            self?.busyAction = nil
            self?.refresh()
        }
    }

    private func signedIn(_ account: String) -> NSView {
        let sync = sync
        let now = ToolKit.button("Sync Now") { [weak self] in self?.perform { await sync.syncNow() } }
        let out = ToolKit.button("Sign Out") { [weak self] in self?.perform { await sync.signOut() } }
        let locked = busy || sync.state == .syncing
        now.isEnabled = !locked
        out.isEnabled = !locked
        return ToolKit.row(account, detail: lastSyncedText, control: ToolKit.hstack([now, out], spacing: 8))
    }

    private var lastSyncedText: String {
        switch sync.state {
        case .syncing: return "Syncing…"
        case let .idle(when):
            guard let when else { return "Not synced yet" }
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = L10n.locale
            return L10n.tr("Last sync: %@", formatter.localizedString(for: when, relativeTo: Date()))
        case .failed, .off: return "Last sync failed"
        }
    }

    private func networkRow() -> NSView {
        var head: [NSView] = [ToolKit.label("Account Network"), ToolKit.spacer()]
        let sync = sync
        if sync.networkBusy { head.append(SettingsSections.spinner()) }
        else if sync.networkStatus.phase != "Running" {
            head.append(ToolKit.button(sync.networkStatus.phase == "NeedsPermission" ? "Authorize Account Network" : "Retry Connection") {
                Task { await sync.enableNetworkIfNeeded(force: true) }
            })
        }
        var parts: [NSView] = [ToolKit.hstack(head, spacing: 8),
                               ToolKit.label(sync.networkError ?? sync.networkStatus.message, size: MacType.secondary, color: NativePanePalette.mutedText, wraps: true)]
        if !sync.networkStatus.addresses.isEmpty {
            let addresses = ToolKit.label(sync.networkStatus.addresses.joined(separator: " · "), font: .monospacedSystemFont(ofSize: MacType.secondary, weight: .regular))
            addresses.isSelectable = true
            parts.append(addresses)
        }
        parts.append(ToolKit.label("Devices on the same account connect automatically over Texo’s virtual network.", size: MacType.secondary, color: NativePanePalette.mutedText, wraps: true))
        return SettingsKit.padded(ToolKit.vstack(parts, spacing: 8), vertical: 8)
    }

    private func recoveryRow() -> NSView {
        let sync = sync
        if askingForCard {
            let (box, field) = SettingsKit.secureField(cardPassword, placeholder: "Master Password", width: 200, id: "sync.card")
            cardPasswordField = field
            let generate = ToolKit.button("Generate", .primary) { [weak self] in self?.generateCard() }
            generate.isEnabled = !cardPassword.isEmpty && !busy
            let syncCard: (String) -> Void = { [weak self, weak generate] text in
                self?.cardPassword = text
                generate?.isEnabled = !text.isEmpty && !(self?.busy ?? true)
            }
            field.onChange = syncCard
            field.onCommit = syncCard
            field.onSubmit = { [weak self] in self?.generateCard() }
            let cancel = ToolKit.button("Cancel") { [weak self] in
                self?.askingForCard = false
                self?.cardPassword = ""
                self?.refresh()
            }
            DispatchQueue.main.async { [weak field] in field?.window?.makeFirstResponder(field) }
            return ToolKit.row("Master Password", detail: "A new card requires unlocking the vault with this first.", control: ToolKit.hstack([box, cancel, generate], spacing: 8))
        }
        cardPasswordField = nil
        let detail: NSView
        switch sync.hasRecovery {
        case .some(false):
            detail = ToolKit.hstack([ToolKit.icon("exclamationmark.triangle", size: MacType.secondary, color: SidebarInk.stateWaiting),
                                     ToolKit.label("No recovery card yet. Without one, a forgotten master password cannot be recovered.", size: MacType.secondary, color: SidebarInk.stateWaiting, wraps: true)],
                                    spacing: DesignTokens.Space.small, alignment: .top)
        case .some(true):
            detail = ToolKit.label("Saved. Use it to recover your account if you forget your master password.", size: MacType.secondary, color: NativePanePalette.mutedText)
        case .none:
            detail = ToolKit.label("Available after the first sync.", size: MacType.secondary, color: NativePanePalette.mutedText)
        }
        let texts = ToolKit.vstack([ToolKit.label("Recovery Card"), detail], spacing: 4)
        texts.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let button = ToolKit.button(sync.hasRecovery == true ? "Replace…" : "Generate Recovery Card…") { [weak self] in
            self?.askingForCard = true
            self?.refresh()
        }
        button.isEnabled = !busy
        return SettingsKit.padded(ToolKit.hstack([texts, button], spacing: 24), vertical: SettingsKit.Metrics.rowVerticalPadding)
    }

    private func generateCard() {
        if let cardPasswordField {
            cardPassword = cardPasswordField.stringValue
        }
        let password = cardPassword
        guard !password.isEmpty, !busy else { return }
        cardPassword = ""
        askingForCard = false
        let sync = sync
        perform { await sync.makeRecoveryCard(password: password) }
    }

    private var canSubmitSignIn: Bool {
        !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty && !busy
    }

    private func signInForm() -> [NSView] {
        guard expanded else {
            emailField = nil
            passwordField = nil
            let recover = ToolKit.button("Recover with Card…") { [weak self] in
                self?.commitServer()
                self?.presentRecover()
            }
            let open = ToolKit.button("Sign In or Sign Up…", .primary) { [weak self] in
                self?.commitServer()
                self?.expanded = true
                self?.refresh()
            }
            return [ToolKit.row("Account", detail: "Not signed in", control: ToolKit.hstack([recover, open], spacing: 8))]
        }
        let (emailBox, emailField) = SettingsKit.field(email, placeholder: "you@example.com", width: 260, ascii: true, id: "sync.email")
        let (passwordBox, passwordField) = SettingsKit.secureField(password, placeholder: "Master Password", width: 260, id: "sync.password")
        self.emailField = emailField
        self.passwordField = passwordField
        emailField.isEnabled = !busy
        passwordField.isEnabled = !busy
        let cancel = ToolKit.button("Cancel") { [weak self] in
            self?.expanded = false
            self?.email = ""
            self?.password = ""
            self?.refresh()
        }
        cancel.isEnabled = !busy
        let register = ToolKit.button("Create Account") { [weak self] in self?.submit(register: true) }
        let login = ToolKit.button("Sign In", .primary) { [weak self] in self?.submit(register: false) }
        let updateButtons: () -> Void = { [weak self, weak register, weak login] in
            let canSubmit = self?.canSubmitSignIn ?? false
            register?.isEnabled = canSubmit
            login?.isEnabled = canSubmit
        }
        updateButtons()
        let syncEmail: (String) -> Void = { [weak self] text in
            self?.email = text
            updateButtons()
        }
        let syncPassword: (String) -> Void = { [weak self] text in
            self?.password = text
            updateButtons()
        }
        emailField.onChange = syncEmail
        emailField.onCommit = syncEmail
        passwordField.onChange = syncPassword
        passwordField.onCommit = syncPassword
        passwordField.onSubmit = { [weak self] in self?.submit(register: false) }
        var actions: [NSView] = []
        if busy {
            actions.append(SettingsSections.spinner())
            if let busyAction {
                actions.append(ToolKit.label(busyAction, size: MacType.secondary, color: NativePanePalette.mutedText))
            }
        }
        actions += [ToolKit.spacer(), cancel, register, login]
        return [ToolKit.row("Email", control: emailBox), ToolKit.divider(),
                ToolKit.row("Master Password", detail: "Unlocks the vault; the server never sees it. If forgotten, only the recovery card helps.", control: passwordBox),
                SettingsKit.padded(ToolKit.hstack(actions, spacing: 8), vertical: SettingsKit.Metrics.rowVerticalPadding)]
    }

    private func submit(register: Bool) {
        commitServer()
        if let emailField {
            email = emailField.stringValue
        }
        if let passwordField {
            password = passwordField.stringValue
        }
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = password
        guard !email.isEmpty, !password.isEmpty, !busy else { return }
        self.password = ""
        let sync = sync
        perform(action: register ? "Creating account…" : "Signing in…") {
            if register { await sync.signUp(email: email, password: password) }
            else { await sync.signIn(email: email, password: password) }
        }
    }

    private func commitServer() {
        let trimmed = serverField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != model.settings.syncServer else { return }
        model.settings.syncServer = trimmed
        sync.configure(server: model.settings.syncServerURL)
    }

    private func presentRecover() {
        guard let host = view.window?.contentViewController else { return }
        var controller: NSViewController?
        let sheet = NSHostingController(rootView: RecoverSheet(sync: sync) { [weak host] in
            if let controller { host?.dismiss(controller) }
        })
        controller = sheet
        host.presentAsSheet(sheet)
    }
}

///
@MainActor
final class RemotesSettingsPart: SettingsPart {
    private let model: WorkspaceModel
    private let part: SettingsRebuildingPart
    private var changes: AnyCancellable?
    private var renaming: String?
    private var draft = ""
    var view: NSView { part.view }

    init(model: WorkspaceModel) {
        self.model = model
        part = SettingsRebuildingPart(signature: { [] as [String] }) { NSView() }
        part.rebuild = { [weak self] in self?.build() ?? NSView() }
        changes = model.remoteInstaller.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refresh() } }
        }
        refresh()
    }

    private var last: [String]?

    func refresh() {
        let rows = model.remoteRowSnapshots()
        let next = rows.map { String(describing: $0) } + [String(describing: model.remoteInstaller.jobs.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }), renaming ?? ""]
        guard next != last else { return }
        last = next
        rest(rows)
    }

    private var rows: [RemoteRowSnapshot] = []
    private func rest(_ rows: [RemoteRowSnapshot]) {
        self.rows = rows
        part.refresh(force: true)
    }

    private func build() -> NSView {
        SettingsBodyCounter.remotes += 1
        let model = model
        var items: [NSView] = []
        if rows.isEmpty {
            items.append(SettingsKit.caption("Open Texo on another Mac, or sign in with texo login on Linux using the same account.", vertical: SettingsKit.Metrics.rowVerticalPadding))
        }
        for (index, row) in rows.enumerated() {
            if index > 0 { items.append(ToolKit.divider()) }
            let name = row.remote.name
            let label = row.label
            let view = RemoteRowView(remote: row.remote, label: label, job: model.remoteInstaller.jobs[name],
                toggle: { Task { await model.setRemoteConnected(!row.remote.state.isUp, name: name) } },
                remove: {
                    guard ConfirmSheet.ask(L10n.tr("Remove remote machine “%@”?", label),
                                           detail: "Disconnects and removes this machine and its tabs from the sidebar. Re-add it to use it again.",
                                           action: "Remove") else { return }
                    Task { await model.removeRemote(name) }
                },
                install: { model.installRemoteCore(name) },
                rename: { [weak self] in
                    self?.renaming = name
                    self?.draft = label
                    self?.refresh()
                })
            items.append(SettingsKit.padded(view, vertical: SettingsKit.Metrics.rowVerticalPadding))
            if renaming == name {
                items.append(ToolKit.divider())
                items += renameField(name)
            }
        }
        return SettingsKit.card("Remote Machines", items: items, footer: [
            "Same-account machines connect directly when possible and fall back to an encrypted relay. Keep target machines awake.",
            "Machine names sync across your devices. Mac and standalone Core update independently.",
        ].joined(separator: "\n"))
    }

    private func renameField(_ name: String) -> [NSView] {
        let (box, field) = SettingsKit.field(draft, placeholder: "Study Mac", width: 260, id: "remote.rename")
        field.onChange = { [weak self] in self?.draft = $0 }
        field.onSubmit = { [weak self] in self?.commitRename(name) }
        let cancel = ToolKit.button("Cancel") { [weak self] in
            self?.renaming = nil
            self?.draft = ""
            self?.refresh()
        }
        let save = ToolKit.button("Save", .primary) { [weak self] in self?.commitRename(name) }
        DispatchQueue.main.async { [weak field] in field?.window?.makeFirstResponder(field) }
        return [ToolKit.row("Name", detail: "Other devices show this name. Leave empty to restore the default.", control: box),
                SettingsKit.padded(ToolKit.hstack([ToolKit.spacer(), cancel, save], spacing: 8), vertical: SettingsKit.Metrics.rowVerticalPadding)]
    }

    private func commitRename(_ name: String) {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        renaming = nil
        draft = ""
        model.setRemoteDisplayName(trimmed.isEmpty ? nil : trimmed, for: name)
        refresh()
    }
}

///
@MainActor
final class RemoteRowView: NSView {
    init(remote: Remote, label: String, job: RemoteCoreInstaller.Job?, toggle: @escaping () -> Void,
         remove: @escaping () -> Void, install: @escaping () -> Void, rename: @escaping () -> Void) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let color: NSColor
        let detail: String
        var buttons: [NSView] = []
        let short = label == remote.name ? "" : "\(remote.name) · "
        if remote.isSelf {
            color = NativePanePalette.mutedText
            detail = short + L10n.tr("This Mac · same-account devices can connect via relay")
        } else {
            switch remote.state {
            case .up: color = SidebarInk.statePassed
            case .connecting: color = SidebarInk.stateBusy
            case .down: color = NativePanePalette.mutedText
            case .failed: color = SidebarInk.stateFailed
            }
            let address = remote.isRelay ? L10n.tr("Account Connection") : remote.host
            switch remote.state {
            case let .up(build, _, _):
                let product = remote.host.hasPrefix("relay:mac-") ? L10n.tr("Mac App") : "Core"
                detail = short + L10n.tr("%@ · Connected · %@ %@", address, product, build ?? L10n.tr("Unknown version"))
            case .connecting: detail = short + L10n.tr("%@ · Connecting…", address)
            case .down: detail = short + L10n.tr("%@ · Disconnected", address)
            case let .failed(message): detail = short + "\(address) · \(message)"
            }
            if job?.phase == .running {
                buttons.append(SettingsSections.spinner())
            } else if let title = Self.installTitle(remote, job: job) {
                let button = ToolKit.button(title, action: install)
                button.toolTip = L10n.tr(remote.host.hasPrefix("relay:mac-")
                    ? "Checks the Mac release channel and installs updates while keeping running sessions; restores the previous version on failure."
                    : "Checks the remote platform and installs the released Core, keeping accounts and sessions; reconnects and verifies the version afterward.")
                buttons.append(button)
            }
        }
        buttons.append(ToolKit.button("Rename", action: rename))
        if !remote.isSelf {
            buttons.append(ToolKit.button(remote.state.isUp ? "Disconnect" : "Connect", action: toggle))
            buttons.append(ToolKit.button("Remove…", action: remove))
        }
        var lines: [NSView] = [ToolKit.label(label), ToolKit.label(detail, size: MacType.secondary, color: NativePanePalette.mutedText, wraps: true)]
        if let job, !remote.isSelf { lines.append(Self.status(job)) }
        let texts = ToolKit.vstack(lines, spacing: 2)
        let dot = ToolKit.Dot(color, diameter: 7)
        let actions = ToolKit.hstack(buttons, spacing: 8)
        actions.setHuggingPriority(.required, for: .horizontal)
        for view in [dot, texts, actions] as [NSView] { addSubview(view) }
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: leadingAnchor),
            dot.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            texts.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 8),
            texts.topAnchor.constraint(equalTo: topAnchor),
            texts.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            actions.leadingAnchor.constraint(equalTo: texts.trailingAnchor, constant: 12),
            actions.trailingAnchor.constraint(equalTo: trailingAnchor),
            actions.topAnchor.constraint(equalTo: topAnchor, constant: -6),
            actions.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            heightAnchor.constraint(greaterThanOrEqualTo: texts.heightAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    static func installTitle(_ remote: Remote, job: RemoteCoreInstaller.Job?) -> String? {
        if remote.host.hasPrefix("relay:mac-") {
            return remote.state.isUp ? (job?.phase == .failed ? "Retry Update" : "Update Mac App") : nil
        }
        if remote.isRelay {
            return remote.state.isUp ? (job?.phase == .failed ? "Retry Update" : "Update Core") : nil
        }
        return nil
    }

    static func status(_ job: RemoteCoreInstaller.Job) -> NSView {
        switch job.phase {
        case .running:
            let line = ToolKit.label(job.latest, size: MacType.secondary, color: NativePanePalette.mutedText)
            line.lineBreakMode = .byTruncatingMiddle
            return line
        case .succeeded:
            return ToolKit.label(job.latest, size: MacType.secondary, color: SidebarInk.statePassed)
        case .failed:
            let line = ToolKit.label(job.tail.joined(separator: "\n"), color: SidebarInk.stateFailed, wraps: true,
                                     font: .monospacedSystemFont(ofSize: MacType.secondary, weight: .regular))
            line.isSelectable = true
            return line
        }
    }
}
