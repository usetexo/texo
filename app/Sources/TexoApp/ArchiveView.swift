import AppKit
import TexoCore
import SwiftUI

@MainActor
enum ArchiveWindow {
    private static var window: NSWindow?

    static func show(model: WorkspaceModel) {
        if let window { window.makeKeyAndOrderFront(nil); return }
        let created = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
                               styleMask: [.titled, .closable, .miniaturizable, .resizable],
                               backing: .buffered, defer: false)
        created.title = "Archive"
        created.isReleasedWhenClosed = false
        created.minSize = NSSize(width: 760, height: 460)
        created.contentViewController = NSHostingController(rootView:
            ArchiveView(model: model))
        created.center()
        window = created
        created.makeKeyAndOrderFront(nil)
    }
}

enum ArchiveHistoryError: LocalizedError {
    case disconnected
    var errorDescription: String? { "Not connected to the local core yet; try again shortly." }
}

struct ArchiveView: View {
    let model: WorkspaceModel
    let initialSelection: String?
    @StateObject private var presentation: ArchiveViewModel

    init(model: WorkspaceModel, initialSelection: String? = nil) {
        self.model = model
        self.initialSelection = initialSelection
        _presentation = StateObject(wrappedValue: ArchiveViewModel(model: model))
    }
    @State private var search = ""
    @State private var selection: String?
    @State private var confirmingDelete = false
    @State private var documentAnchor = MenuAnchor()

    static func matching(_ sessions: [Session], query: String) -> [Session] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return sessions.filter {
            query.isEmpty || [$0.title, $0.contentTitle ?? "", $0.task ?? "", $0.id]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    private var rows: [Session] { Self.matching(presentation.snapshot.sessions, query: search) }
    private var selected: Session? { presentation.snapshot.sessions.first { $0.id == selection } }
    private func title(_ session: Session) -> String { session.task ?? session.contentTitle ?? session.title }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Archive").font(.title2.bold())
                Text(L10n.tr("%lld items", presentation.snapshot.sessions.count))
                    .font(.caption).foregroundStyle(AppTheme.mutedText)
                TextField("Search titles or tab IDs", text: $search).textFieldStyle(.roundedBorder)
                List(selection: $selection) {
                    ForEach(rows) { session in
                        VStack(alignment: .leading, spacing: DesignTokens.Space.tight) {
                            Text(title(session)).lineLimit(2)
                            if let workspace = presentation.snapshot.workspaceNames[session.id] {
                                Text(workspace).font(.caption).foregroundStyle(AppTheme.mutedText)
                            }
                        }
                        .padding(.vertical, DesignTokens.Space.tight).tag(session.id)
                    }
                }
                .listStyle(.sidebar)
                if rows.isEmpty {
                    Text(L10n.tr(search.isEmpty ? "No archived tabs" : "No matching archived tabs"))
                        .font(.caption).foregroundStyle(AppTheme.mutedText)
                }
            }
            .padding(16).frame(width: 290)
            Divider()
            if let session = selected {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
                            Text(title(session)).font(.title3.bold()).textSelection(.enabled)
                            Text(session.id).font(.caption.monospaced()).foregroundStyle(AppTheme.mutedText)
                            if presentation.snapshot.pending.contains(session.id) {
                                Text("Archived on this Mac; syncs when connected. The remote process isn't confirmed stopped.")
                                    .font(.caption).foregroundStyle(AppTheme.mutedText)
                            }
                        }
                        Spacer()
                        WorkspaceFeedbackButton(model: model, window: model.activeWindow,
                            session: session.id, allWorkspaces: true)
                        let documents = presentation.snapshot.documents[session.id] ?? []
                        if !documents.isEmpty {
                            Button {
                                documentAnchor.popUp(SnapshotMenu(of: ArchiveDocumentMenu.make(documents: documents) { document in
                                    model.openAgentDocument(document, of: session.id, in: model.activeWindow)
                                }))
                            } label: {
                                Text(L10n.tr("Documents %lld", documents.count))
                            }
                            .buttonStyle(.plain)
                            .background(MenuAnchorView(anchor: documentAnchor))
                            .help("View files saved with this archived session")
                        }
                        Button("Restore Tab") { Task { await model.restoreArchived(session: session.id) } }
                            .buttonStyle(.borderedProminent)
                            .disabled(session.origin == nil && !presentation.snapshot.connected)
                        Button { confirmingDelete = true } label: { Image(systemName: "trash") }
                            .help("Delete Tab Record")
                            .disabled(!presentation.snapshot.connectedSources.contains(session.origin?.name ?? ""))
                    }
                    let note = presentation.snapshot.notes[session.id] ?? ""
                    if !note.isEmpty { Text(note).foregroundStyle(AppTheme.mutedText).textSelection(.enabled) }
                    Divider()
                    ArchiveHistoryView(model: model, session: session).id(session.id)
                }
                .padding(DesignTokens.Space.large).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ContentUnavailableView("Select an archived tab", systemImage: "archivebox",
                    description: Text("Archive records are stored on this Mac; restoring returns the tab to the workspace and sync."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { if selection == nil { selection = initialSelection } }
        .background(AppTheme.sidebar)
        .confirmSheet(
            isPresented: $confirmingDelete, title: "Delete this archived tab?",
            message: "It is removed from Texo and cannot be recovered from the archive.", action: "Delete"
        ) {
            if let id = selection { Task { await model.close(session: id) } }
        }
        .onChange(of: presentation.snapshot.ids) { _, ids in
            if let selection, !ids.contains(selection) { self.selection = nil }
        }
    }
}

@MainActor
enum ArchiveDocumentMenu {
    static func make(documents: [AgentDocument], open: @escaping (AgentDocument) -> Void) -> NSMenu {
        let menu = TexoMenu.make()
        for document in documents {
            menu.addActionItem(title: document.isSaved ? document.title : L10n.tr("%@ (viewing)", document.title)) {
                open(document)
            }
        }
        return menu
    }
}

private struct ArchiveHistoryView: View {
    let model: WorkspaceModel
    let session: Session
    @State private var rows: [Row] = []
    @State private var loading = true
    @State private var error: String?
    struct Row: Identifiable { var id: Int; var role: String; var text: String }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Conversation Saved on This Mac").font(.headline)
            if loading { ProgressView() }
            else if let error { Text(error).foregroundStyle(AppTheme.mutedText).textSelection(.enabled) }
            else if rows.isEmpty {
                Text("No conversation preview available. Restore the tab to resume the original conversation.")
                    .foregroundStyle(AppTheme.mutedText)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: DesignTokens.Space.large) {
                        ForEach(rows) { row in
                            VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
                                Text(row.role).font(.caption.bold()).foregroundStyle(AppTheme.mutedText)
                                Text(row.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }.padding(.trailing, DesignTokens.Space.treeIndent)
                }
            }
            Spacer(minLength: 0)
        }
        .task {
            do {
                if case .agentStream = session.kind {
                    let messages = await AgentStreamModel.archivedMessages(sessionID: session.id, access: model.agentHistoryAccess(for: session))
                    guard !Task.isCancelled else { return }
                    rows = messages.enumerated().map { index, message in
                        Row(id: index, role: message.role == .user ? "You" : "Agent",
                            text: message.text + (message.tool.map { "\n\($0.name)：\($0.summary)\n\($0.output)" } ?? ""))
                    }
                } else {
                    let turns = try await model.archivedTranscript(session.id)
                    guard !Task.isCancelled else { return }
                    rows = turns.enumerated().map { index, turn in
                        Row(id: index, role: turn.role == "user" ? "You" : "Agent",
                            text: (turn.text ?? "") + (turn.tools ?? []).map { "\n\($0.name)：\($0.summary ?? "")" }.joined())
                    }
                }
            } catch { self.error = error.localizedDescription }
            loading = false
        }
    }
}
