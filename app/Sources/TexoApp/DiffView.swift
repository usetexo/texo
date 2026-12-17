import AppKit
import TexoCore
import SwiftUI

///
///
@MainActor
final class DiffModel: ObservableObject {
    @Published private(set) var files: [UnifiedDiff.File] = []
    @Published private(set) var built = DiffRenderer.Built(body: NSAttributedString(), rows: [])
    @Published private(set) var emptyReason: String?
    @Published private(set) var context = 3

    @Published private(set) var reviewBusy = false
    @Published private(set) var reviewError: String?
    @Published private(set) var reviewNotice: String?
    private(set) var reviewedPatch = ""
    private let cwd: String
    private var showing: String?
    private let captureWebContent: Bool
    private var webText = ""
    private var webWhole: String?

    let client: (any GitRunning)?

    init(cwd: String, client: (any GitRunning)?, captureWebContent: Bool = false) {
        self.cwd = cwd
        self.client = client
        self.captureWebContent = captureWebContent
    }

    /// The same Git → whole-file reader, without preparing a pane,
    /// surface or shared GUI selection. A Web reply does not own the file.
    static func readForWeb(_ file: FileChange, cwd: String, session: String,
                           context: Int, client: any GitRunning) async throws -> [String: Any] {
        let model = DiffModel(cwd: cwd, client: client, captureWebContent: true)
        model.context = context
        await model.show(file, session: session)
        guard !Task.isCancelled,
              model.webText.utf8.count + (model.webWhole?.utf8.count ?? 0) <= 4 * 1024 * 1024
        else { throw CocoaError(.fileReadTooLarge) }
        return ["text": model.webText, "whole": model.webWhole as Any? ?? NSNull(),
                "source": model.source == .wholeFile ? "wholeFile" : "git",
                "binary": model.files.contains(where: \.isBinary), "context": context,
                "missing": !FileManager.default.fileExists(atPath: Git.absolutePath(of: file, fallbackCwd: cwd)),
                "emptyReason": model.emptyReason as Any? ?? NSNull()]
    }

    enum Source: Equatable {
        case git
        case wholeFile
    }

    @Published private(set) var source = Source.git

    func show(_ file: FileChange, session: String) async {
        if let showing, showing != session + "\u{0}" + file.path { context = 3; reviewError = nil }
        showing = session + "\u{0}" + file.path
        await reload(file, session: session)
    }

    ///
    func expand(_ file: FileChange, session: String) async {
        context = switch context {
        case ..<10: 25
        case ..<100: 200
        default: 100_000
        }
        await reload(file, session: session)
    }

    var canExpand: Bool { context < 100_000 }

    private func reload(_ file: FileChange, session: String) async {
        let absolute = Git.absolutePath(of: file, fallbackCwd: cwd)
        let current = FileManager.default.fileExists(atPath: absolute)
            ? URL(fileURLWithPath: absolute) : nil

        var text = ""
        var from = Source.git
        if let client {
            text = await Git.patch(of: file, in: cwd, context: context, on: client)
        }

        var parsed = UnifiedDiff.parse(text)
        if parsed.allSatisfy({ $0.hunks.isEmpty && !$0.isBinary }), let current {
            if let whole = wholeFile(at: current) {
                parsed = [whole]
                from = .wholeFile
            }
        }

        guard !Task.isCancelled, showing == session + "\u{0}" + file.path else { return }
        if captureWebContent {
            webText = text
            webWhole = from == .wholeFile
                ? parsed.first?.hunks.first?.lines.map(\.text).joined(separator: "\n") : nil
        }
        reviewedPatch = text
        files = parsed
        source = from
        built = DiffRenderer.build(parsed)
        emptyReason = parsed.isEmpty || parsed.allSatisfy { $0.hunks.isEmpty && !$0.isBinary }
            ? reason(for: file)
            : nil
    }

    func review(_ operation: GitFileReview.Operation, file: FileChange, session: String) async -> Bool {
        guard let client, source == .git, context == 3, !reviewBusy else { return false }
        let identity = showing
        reviewBusy = true; reviewError = nil
        defer { reviewBusy = false }
        do {
            try await GitFileReview.perform(operation, file: file, cwd: cwd, reviewedPatch: reviewedPatch, on: client)
            if showing == identity { await show(file, session: session) }
            return true
        } catch { if showing == identity { reviewError = error.localizedDescription }; return false }
    }

    func pushBranch(repoRoot: String) async {
        guard let client, !reviewBusy else { return }
        reviewBusy = true; reviewError = nil; reviewNotice = nil
        defer { reviewBusy = false }
        do {
            try await GitFileReview.push(in: repoRoot, on: client)
            reviewNotice = L10n.tr("Pushed the current branch to origin")
        } catch {
            reviewError = error.localizedDescription
        }
    }

    func createPullRequest(title: String, body: String, repoRoot: String) async -> Bool {
        guard !reviewBusy else { return false }
        reviewBusy = true; reviewError = nil; reviewNotice = nil
        defer { reviewBusy = false }
        do {
            let url = try await GitFileReview.createPR(title: title, body: body, in: repoRoot)
            reviewNotice = url.isEmpty ? L10n.tr("Pull request created") : L10n.tr("Pull request created: %@", url)
            return true
        } catch {
            reviewError = error.localizedDescription
            return false
        }
    }

    ///
    private func wholeFile(at url: URL) -> UnifiedDiff.File? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !lines.isEmpty else { return nil }
        var file = UnifiedDiff.File()
        file.newPath = url.path
        file.hunks = [UnifiedDiff.Hunk(
            oldStart: 1, oldCount: lines.count, newStart: 1, newCount: lines.count,
            heading: "",
            lines: lines.enumerated().map { i, text in
                .init(kind: .context, text: text, oldNumber: i + 1, newNumber: i + 1)
            }
        )]
        return file
    }

    private func reason(for file: FileChange) -> String {
        let absolute = Git.absolutePath(of: file, fallbackCwd: cwd)
        if !FileManager.default.fileExists(atPath: absolute) {
            return L10n.tr("The file no longer exists on disk. It may have been deleted, or its working copy may have been removed.")
        }
        if file.repoRoot == nil {
            return L10n.tr("No Git diff or file contents are available. The agent manages checkpoints and recovery.")
        }
        return L10n.tr("Git has no diff for this file. It may be ignored by .gitignore")
            + L10n.tr(" or it may never have been committed.")
    }
}

struct DiffView: View {
    @ObservedObject var model: DiffModel
    let file: FileChange
    let cwd: String
    let session: String

    @State private var copied = false
    @State private var reviewAction: String?
    @State private var commitMessage = ""
    @State private var prTitle = ""
    @State private var prBody = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            if let error = model.reviewError {
                Text(error).font(.caption).foregroundStyle(AppTheme.stateWaiting).textSelection(.enabled).padding(8)
            }
            if let notice = model.reviewNotice {
                Text(notice).font(.caption).foregroundStyle(AppTheme.statePassed).textSelection(.enabled).padding(8)
            }
            Rectangle().fill(AppTheme.hairline).frame(height: 1)
            if let reason = model.emptyReason {
                empty(reason)
            } else {
                DiffTextView(
                    built: model.built,
                    expand: model.canExpand ? { Task { await model.expand(file, session: session) } } : nil,
                    copyReference: copyReference,
                    openInEditor: openInEditor
                )
            }
        }
        .sheet(isPresented: Binding(get: { reviewAction != nil }, set: { if !$0 { reviewAction = nil } })) {
            VStack(alignment: .leading, spacing: DesignTokens.Space.treeIndent) {
                Text(reviewAction == "commit" ? L10n.tr("Commit this file") : reviewAction == "pr" ? L10n.tr("Create pull request") : L10n.tr("Restore this file to HEAD")).font(.headline)
                Text(reviewAction == "pr" ? (file.repoRoot ?? cwd) : absolutePath).font(.caption.monospaced()).textSelection(.enabled)
                if reviewAction == "commit" {
                    TextField(L10n.tr("Commit message"), text: $commitMessage).frame(width: 440)
                } else if reviewAction == "pr" {
                    TextField(L10n.tr("Pull request title"), text: $prTitle).frame(width: 440)
                    TextField(L10n.tr("Pull request description (optional)"), text: $prBody, axis: .vertical).lineLimit(3...6).frame(width: 440)
                } else {
                    Text(L10n.tr("This will replace the working and staged versions of this file. Save any changes you want to keep."))
                }
                if let error = model.reviewError { Text(error).foregroundStyle(AppTheme.stateWaiting).font(.caption) }
                HStack {
                    Spacer()
                    Button("Cancel") { reviewAction = nil }.disabled(model.reviewBusy)
                    Button(reviewAction == "commit" ? L10n.tr("Commit") : reviewAction == "pr" ? L10n.tr("Create pull request") : L10n.tr("Confirm restore")) {
                        if reviewAction == "pr" {
                            let repo = file.repoRoot ?? cwd
                            Task { if await model.createPullRequest(title: prTitle, body: prBody, repoRoot: repo) { reviewAction = nil } }
                        } else {
                            let operation: GitFileReview.Operation = reviewAction == "commit" ? .commit(commitMessage) : .restore
                            Task { if await model.review(operation, file: file, session: session) { reviewAction = nil } }
                        }
                    }.disabled(model.reviewBusy
                        || (reviewAction == "commit" && commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        || (reviewAction == "pr" && prTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }.padding(20).frame(minWidth: 480)
        }
        .task(id: session + "\u{0}" + cwd + "\u{0}" + file.path) {
            await model.show(file, session: session)
        }
    }


    private var header: some View {
        HStack(spacing: DesignTokens.Space.small) {
            Text(absolutePath)
                .font(.system(size: MacType.caption, design: .monospaced))
                .foregroundStyle(AppTheme.mutedText)
                .lineLimit(1)
                .truncationMode(.head)
                .textSelection(.enabled)
                .help(absolutePath)

            Spacer(minLength: 8)

            Text(sourceLabel)
                .foregroundStyle(AppTheme.mutedText)
                .help(sourceHelp)

            if let file = model.files.first, !file.isBinary {
                Text("+\(file.added)").foregroundStyle(AppTheme.statePassed)
                Text("−\(file.removed)").foregroundStyle(AppTheme.stateFailed)
            }

            if model.source == .git, file.repoRoot != nil, file.isPending, file.status != .renamed {
                Button(L10n.tr("Commit…")) { reviewAction = "commit" }
                    .disabled(model.reviewBusy || model.context != 3)
                if file.status != .untracked && file.status != .unmanaged {
                    Button(L10n.tr("Restore…")) { reviewAction = "restore" }
                        .disabled(model.reviewBusy || model.context != 3)
                }
            }
            if let repoRoot = file.repoRoot {
                Button(L10n.tr("Push")) { Task { await model.pushBranch(repoRoot: repoRoot) } }
                    .disabled(model.reviewBusy)
                    .help(L10n.tr("Push the current branch to origin"))
                Button(L10n.tr("Create pull request…")) { reviewAction = "pr" }
                    .disabled(model.reviewBusy)
                    .help(L10n.tr("Create a pull request with gh"))
            }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(absolutePath, forType: .string)
                copied = true
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: MacType.footnote, weight: .medium))
                    .foregroundStyle(AppTheme.mutedText)
                    .frame(width: 22, height: 20)
            }
            .buttonStyle(.plain)
            .help(L10n.tr("Copy full path"))
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        }
        .font(.system(size: MacType.footnote, design: .monospaced))
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(AppTheme.surface)
    }

    private func empty(_ reason: String) -> some View {
        VStack(spacing: DesignTokens.Space.small) {
            Text(L10n.tr("No diff to display.")).foregroundStyle(AppTheme.text.opacity(0.7))
            Text(reason)
                .foregroundStyle(AppTheme.mutedText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .font(.system(size: MacType.secondary))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .textSelection(.enabled)
    }

    private var absolutePath: String { Git.absolutePath(of: file, fallbackCwd: cwd) }

    private var sourceLabel: String {
        switch model.source {
        case .git: L10n.tr("· Compared with the last commit")
        case .wholeFile: L10n.tr("· No baseline. Showing current file contents.")
        }
    }

    private var sourceHelp: String {
        switch model.source {
        case .git:
            L10n.tr("Compared with Git HEAD, including uncommitted changes")
                + L10n.tr(" from your working copy.")
        case .wholeFile:
            L10n.tr("No Git diff is available. Showing the current file. The agent manages checkpoints and recovery.")
        }
    }


    ///
    private func copyReference(_ row: Int) {
        guard let line = reference(at: row) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\(absolutePath):\(line)", forType: .string)
    }

    ///
    private func openInEditor(_ row: Int) {
        guard let line = reference(at: row) else { return }
        let path = absolutePath
        let vscode = URL(string: "vscode://file\(path):\(line)")
        if let vscode, NSWorkspace.shared.urlForApplication(toOpen: vscode) != nil {
            NSWorkspace.shared.open(vscode)
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    private func reference(at row: Int) -> Int? {
        let rows = model.built.rows
        guard row >= 0, row < rows.count else { return nil }
        return rows[row].reference
    }
}


/// A committed PR comparison uses its pinned hashes and the original Loop
/// machine. Working-tree commit/restore commands stay in the standard Diff.
