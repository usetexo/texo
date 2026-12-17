import TexoCore
import SwiftUI

///
///
@MainActor
final class RemoteDirectoryBrowser: ObservableObject {
    struct Crumb: Identifiable {
        let name: String
        let path: String
        var id: String { path }
    }

    @Published private(set) var listing: DirListing?
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    private var requestRevision = 0
    @Published var showHidden = false
    @Published var selected: String?

    let remote: String
    private let client: BrokerClient
    private let initial: String

    init(remote: String, client: BrokerClient, initial: String) {
        self.remote = remote
        self.client = client
        self.initial = initial
    }

    var path: String { listing?.path ?? initial }

    var pick: String? { selected ?? listing?.path }

    var canGoUp: Bool { listing?.parent != nil }

    var visible: [DirEntry] {
        (listing?.entries ?? []).filter { showHidden || !$0.hidden }
    }

    var breadcrumbs: [Crumb] {
        var crumbs = [Crumb(name: "/", path: "/")]
        var accumulated = ""
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            accumulated += "/" + part
            crumbs.append(Crumb(name: String(part), path: accumulated))
        }
        return crumbs
    }

    ///
    func start() async {
        await load(initial)
        if listing == nil, !initial.isEmpty {
            let stale = error
            await load("")
            if listing != nil { error = stale.map { L10n.tr("Could not open the previous path: %@", $0) } }
        }
    }

    func load(_ path: String) async {
        requestRevision += 1
        let revision = requestRevision
        loading = true
        defer { if revision == requestRevision { loading = false } }
        do {
            let value = try await client.listDir(path)
            guard revision == requestRevision else { return }
            listing = value
            selected = nil
            error = nil
        } catch let BrokerClient.ClientError.failed(message) {
            guard revision == requestRevision else { return }
            error = message
        } catch {
            guard revision == requestRevision, !FeedbackText.isCancellation(error) else { return }
            self.error = "\(error)"
        }
    }

    func goUp() async {
        guard let parent = listing?.parent else { return }
        await load(parent)
    }

    func goHome() async { await load("") }

    func enter(_ entry: DirEntry) async { await load(entry.path) }
}

struct RemoteDirectoryPicker: View {
    @StateObject private var browser: RemoteDirectoryBrowser
    let ownerName: String
    let machineName: String
    let bound: Bool
    let onPick: (String?) -> Void
    var purpose: WorkspaceModel.RemoteCwdPick.Purpose = .bind

    @Environment(\.dismiss) private var dismiss
    @State private var typed = ""

    init(
        remote: String, client: BrokerClient, initial: String, ownerName: String,
        machineName: String? = nil,
        purpose: WorkspaceModel.RemoteCwdPick.Purpose = .bind,
        onPick: @escaping (String?) -> Void
    ) {
        self.purpose = purpose
        _browser = StateObject(
            wrappedValue: RemoteDirectoryBrowser(
                remote: remote, client: client, initial: initial
            )
        )
        self.ownerName = ownerName
        self.machineName = machineName ?? remote
        self.bound = !initial.isEmpty
        self.onPick = onPick
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            toolbar
            Divider()
            listing
            Divider()
            footer
        }
        .frame(width: 580, height: 500)
        .task { await browser.start() }
    }


    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: MacType.list, weight: .semibold))
            Text(.init(subtitle))
                .font(.system(size: MacType.caption))
                .foregroundStyle(AppTheme.mutedText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DesignTokens.Space.treeIndent)
        .padding(.vertical, DesignTokens.Space.small)
    }

    private var title: String {
        switch purpose {
        case .bind: L10n.tr("Directory for “%@” on %@", ownerName, machineName)
        case .beforeCreate: L10n.tr("Project “%@” has no directory on %@", ownerName, machineName)
        case .newProject: L10n.tr("Open a project on %@", machineName)
        }
    }

    private var subtitle: String {
        switch purpose {
        case .bind:
            L10n.tr("New remote sessions in this group start here. These folders are on %@.", machineName)
        case .beforeCreate:
            L10n.tr("Choose a folder to start the session on %@. Future sessions on %@ in this project will start here too. Cancel to skip creation.", machineName, machineName)
        case .newProject:
            L10n.tr("Choose a project folder on %@ to create a project with the same name. Future sessions on %@ in that project will start here.", machineName, machineName)
        }
    }

    private var confirmTitle: String {
        switch purpose {
        case .bind: L10n.tr("Use as project directory")
        case .beforeCreate: L10n.tr("Select and create")
        case .newProject: "Open Project"
        }
    }

    private var toolbar: some View {
        HStack(spacing: DesignTokens.Space.small) {
            LocalFeedbackButton(title: L10n.tr("Could not open directory"), error: browser.error)
            Button {
                Task { await browser.goUp() }
            } label: {
                Image(systemName: "chevron.up").font(.system(size: MacType.caption, weight: .semibold))
            }
            .buttonStyle(.plain)
            .disabled(!browser.canGoUp)
            .foregroundStyle(browser.canGoUp ? AppTheme.mutedText : AppTheme.faintText)
            .help("Go Up (⌘↑)")
            .keyboardShortcut(.upArrow, modifiers: .command)

            Button {
                Task { await browser.goHome() }
            } label: {
                Image(systemName: "house").font(.system(size: MacType.caption))
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppTheme.mutedText)
            .help(L10n.tr("Go to the user’s home directory on %@", machineName))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(Array(browser.breadcrumbs.enumerated()), id: \.element.id) { i, crumb in
                        if i > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: MacIcon.micro))
                                .foregroundStyle(AppTheme.faintText)
                        }
                        Button {
                            Task { await browser.load(crumb.path) }
                        } label: {
                            Text(crumb.name)
                                .font(.system(size: MacType.secondary))
                                .foregroundStyle(
                                    i == browser.breadcrumbs.count - 1 ? AppTheme.text : AppTheme.mutedText
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
            .defaultScrollAnchor(.trailing)

            if browser.loading {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, DesignTokens.Space.tight)
    }


    @ViewBuilder
    private var listing: some View {
        ZStack {
            List(browser.visible, selection: $browser.selected) { entry in
                HStack(spacing: 8) {
                    Image(systemName: "folder")
                        .font(.system(size: MacType.caption))
                        .foregroundStyle(AppTheme.accent)
                        .frame(width: 14)
                    Text(entry.name)
                        .foregroundStyle(entry.hidden ? AppTheme.mutedText : AppTheme.text)
                    Spacer(minLength: 0)
                }
                .font(.system(size: MacType.secondary))
                .lineLimit(1)
                .truncationMode(.middle)
                .contentShape(Rectangle())
                .tag(entry.path)
                .onTapGesture(count: 2) { Task { await browser.enter(entry) } }
            }
            .listStyle(.inset)
            .environment(\.defaultMinListRowHeight, 22)

            if browser.visible.isEmpty, !browser.loading {
                Text(emptyMessage)
                    .font(.system(size: MacType.secondary))
                    .foregroundStyle(AppTheme.mutedText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            if browser.listing?.truncated == true {
                Text(L10n.tr("Only part of this large directory is listed. Enter a path to jump to another folder."))
                    .font(.system(size: MacType.caption))
                    .foregroundStyle(AppTheme.mutedText)
                    .padding(.horizontal, DesignTokens.Space.treeIndent)
                    .padding(.vertical, DesignTokens.Space.tight)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppTheme.surfaceHover)
            }
        }
    }

    private var emptyMessage: String {
        if browser.listing == nil { return L10n.tr("Could not list this folder. Try another path or reconnect %@.", machineName) }
        if !browser.showHidden, browser.listing?.entries.isEmpty == false {
            return L10n.tr("Only hidden directories are available. Select Show hidden directories to see them.")
        }
        return L10n.tr("This folder has no subdirectories. You can select the folder itself.")
    }


    private var footer: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                TextField(L10n.tr("Enter a path and press Return"), text: $typed)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: MacType.caption))
                    .onSubmit {
                        let target = typed.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !target.isEmpty else { return }
                        Task { await browser.load(target) }
                    }
                Toggle(L10n.tr("Show hidden directories"), isOn: $browser.showHidden)
                    .toggleStyle(.checkbox)
                    .font(.system(size: MacType.caption))
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("Selected path"))
                        .font(.system(size: MacType.footnote))
                        .foregroundStyle(AppTheme.faintText)
                    Text(browser.pick ?? "—")
                        .font(.system(size: MacType.caption).monospaced())
                        .lineLimit(1)
                        .truncationMode(.head)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 8)

                if bound && purpose == .bind {
                    Button(L10n.tr("Unbind")) {
                        onPick(nil)
                        dismiss()
                    }
                    .help(L10n.tr("Remove this machine’s directory binding. Remote sessions will start in the user’s home directory."))
                }
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(confirmTitle) {
                    if let pick = browser.pick { onPick(pick) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(browser.pick == nil)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, DesignTokens.Space.small)
    }
}
