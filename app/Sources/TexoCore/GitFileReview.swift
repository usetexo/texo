import Foundation

/// Explicit, file-scoped review actions on the original execution machine.
/// The displayed Git patch is checked again before a write; an unknown outcome
/// is surfaced for inspection and is never automatically replayed.
public enum GitFileReview {
    public enum Operation: Sendable { case restore; case commit(String) }
    public struct Failure: LocalizedError {
        public let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
    public static func perform(_ operation: Operation, file: FileChange, cwd: String,
                               reviewedPatch: String, on client: any GitRunning) async throws {
        guard file.repoRoot == cwd, !(file.path as NSString).isAbsolutePath,
              !file.path.split(separator: "/").contains(".."), !file.path.isEmpty,
              file.status != .renamed, !reviewedPatch.isEmpty else {
            throw Failure("请先审阅该文件在原仓库中的完整 Git 差异。")
        }
        let current = await Git.patch(of: file, in: cwd, context: 3, on: client)
        guard current == reviewedPatch else { throw Failure("文件已变化，请刷新 Diff 后重新审阅。") }
        func run(_ args: [String]) async throws {
            let result = try await client.runGit(["--literal-pathspecs"] + args, in: cwd)
            guard result.code == 0, !result.truncated else { throw Failure("Git 操作未确认完成，请检查原机器仓库状态后继续。") }
        }
        switch operation {
        case .restore:
            guard file.status != .untracked, file.status != .unmanaged else { throw Failure("未跟踪文件没有 HEAD 基线。") }
            try await run(["restore", "--source=HEAD", "--staged", "--worktree", "--", file.path])
        case let .commit(message):
            guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure("请输入提交说明。") }
            if file.status == .untracked { try await run(["add", "--", file.path]) }
            try await run(["commit", "--only", "-m", message, "--", file.path])
        }
    }

    /// Push the current branch to `origin` on the original execution machine.
    public static func push(in cwd: String, on client: any GitRunning) async throws {
        let head = try await client.runGit(["rev-parse", "--abbrev-ref", "HEAD"], in: cwd)
        let branch = head.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard head.code == 0, !branch.isEmpty, branch != "HEAD" else {
            throw Failure("当前处于游离 HEAD 状态，请先切换到具名分支后再推送。")
        }
        let pushed = try await client.runGit(["push", "-u", "origin", branch], in: cwd)
        guard pushed.code == 0, !pushed.truncated else {
            throw Failure("推送分支 \(branch) 失败，请检查远端权限与网络状态。")
        }
    }

    /// Create a GitHub Pull Request in the local repository using `gh pr create`.
    public static func createPR(title: String, body: String, in cwd: String) async throws -> String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { throw Failure("请输入 PR 标题。") }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                process.arguments = ["gh", "pr", "create", "--title", trimmedTitle, "--body", body]
                process.currentDirectoryURL = URL(fileURLWithPath: cwd)
                let out = Pipe()
                let err = Pipe()
                process.standardOutput = out
                process.standardError = err
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: Failure("无法启动 gh CLI：\(error.localizedDescription)"))
                    return
                }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                let errData = err.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let stdout = String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let stderr = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if process.terminationStatus == 0 {
                    continuation.resume(returning: stdout)
                } else if stderr.contains("No such file") || stderr.contains("not found") {
                    continuation.resume(throwing: Failure("未检测到 GitHub CLI (gh)，请先安装并登录。"))
                } else {
                    continuation.resume(throwing: Failure(stderr.isEmpty ? "创建 PR 失败（退出码 \(process.terminationStatus)）。" : stderr))
                }
            }
        }
    }
}

/// Per-session isolated Git worktree creation on the target execution machine.
public enum GitWorktree {
    public struct Failure: LocalizedError {
        public let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// Create a new sibling worktree `<parent>/.texo-worktrees/<repo>-<id>` on branch `texo/<id>`.
    public static func create(in directory: String, on client: any GitRunning) async throws -> String {
        let top = try await client.runGit(["rev-parse", "--show-toplevel"], in: directory)
        let repoRoot = top.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard top.code == 0, !repoRoot.isEmpty else {
            throw Failure("当前目录不是 Git 仓库，无法创建独立 Worktree。")
        }
        let repoURL = URL(fileURLWithPath: repoRoot)
        let repoName = repoURL.lastPathComponent.isEmpty ? "repo" : repoURL.lastPathComponent
        let shortID = String(UUID().uuidString.prefix(6)).lowercased()
        let branch = "texo/\(shortID)"
        let worktreeRoot = repoURL.deletingLastPathComponent().appendingPathComponent(".texo-worktrees")
        let worktreePath = worktreeRoot.appendingPathComponent("\(repoName)-\(shortID)").path
        let added = try await client.runGit(["worktree", "add", "-b", branch, worktreePath], in: repoRoot)
        guard added.code == 0, !added.truncated else {
            throw Failure("创建 Git Worktree 失败，请检查仓库状态与磁盘权限。")
        }
        return worktreePath
    }
}
