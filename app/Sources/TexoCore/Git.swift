import Foundation

public struct FileChange: Identifiable, Equatable, Sendable {
    public enum Status: String, Sendable {
        case modified = "M"
        case added = "A"
        case deleted = "D"
        case renamed = "R"
        case untracked = "?"
        ///
        case committed = "✓"
        ///
        case clean = "·"
        ///
        case unmanaged = "unmanaged"

        ///
        public var symbol: String { self == .unmanaged ? "?" : rawValue }
    }

    public let path: String
    public let status: Status
    public var added: Int?
    public var removed: Int?
    ///
    public var repoRoot: String?

    public var id: String { path }

    ///
    public var isPending: Bool {
        switch status {
        case .committed, .clean: false
        default: true
        }
    }

    public init(
        path: String, status: Status, added: Int? = nil, removed: Int? = nil,
        repoRoot: String? = nil
    ) {
        self.path = path
        self.status = status
        self.added = added
        self.removed = removed
        self.repoRoot = repoRoot
    }
}

///
public protocol GitRunning: Sendable {
    func runGit(
        _ args: [String], in cwd: String
    ) async throws -> (stdout: String, code: Int32, truncated: Bool)
}

///
///
public struct LocalGit: GitRunning {
    public init() {}

    public func runGit(
        _ args: [String], in cwd: String
    ) async throws -> (stdout: String, code: Int32, truncated: Bool) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                process.arguments = args
                process.currentDirectoryURL = URL(fileURLWithPath: cwd)
                var env = ProcessInfo.processInfo.environment
                env["GIT_PAGER"] = "cat"
                env["GIT_OPTIONAL_LOCKS"] = "0"
                process.environment = env

                let out = Pipe()
                process.standardOutput = out
                process.standardError = FileHandle.nullDevice

                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: ("", -1, false))
                    return
                }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(
                    returning: (String(decoding: data, as: UTF8.self),
                                process.terminationStatus, false)
                )
            }
        }
    }
}

public enum Git {

    private struct RawStatusEntry: Decodable {
        let path: String
        let status: String
    }

    private struct RawNumstatEntry: Decodable {
        let added: Int?
        let removed: Int?
    }

    public static func parseStatus(_ raw: String) -> [FileChange] {
        let rows: [RawStatusEntry] = LayoutKernel.reduce("git_parse_status", ["raw": raw])
        return rows.compactMap { row in
            let status: FileChange.Status? = switch row.status {
            case "modified": .modified
            case "added": .added
            case "deleted": .deleted
            case "renamed": .renamed
            case "untracked": .untracked
            default: nil
            }
            return status.map { FileChange(path: row.path, status: $0) }
        }
    }

    ///
    public static func parseNumstat(_ raw: String) -> [String: (added: Int?, removed: Int?)] {
        let rows: [String: RawNumstatEntry] = LayoutKernel.reduce(
            "git_parse_numstat", ["raw": raw, "accumulate": false]
        )
        return rows.mapValues { ($0.added, $0.removed) }
    }

    ///
    ///
    public static func parseNumstatTotals(_ raw: String) -> [String: (added: Int?, removed: Int?)] {
        let rows: [String: RawNumstatEntry] = LayoutKernel.reduce(
            "git_parse_numstat", ["raw": raw, "accumulate": true]
        )
        return rows.mapValues { ($0.added, $0.removed) }
    }


    public static func changes(in cwd: String, on client: some GitRunning) async -> [FileChange] {
        guard let status = await run(["status", "--porcelain=v1", "-z"], in: cwd, on: client)
        else { return [] }
        var files = parseStatus(status)
        // A clean repository needs no second Git process for line counts.
        guard !files.isEmpty else { return [] }

        //
        if let numstat = await run(
            ["-c", "core.quotepath=false", "diff", "HEAD", "--numstat"], in: cwd, on: client
        ) {
            let counts = parseNumstat(numstat)
            for i in files.indices {
                if let c = counts[files[i].path] {
                    files[i].added = c.added
                    files[i].removed = c.removed
                }
            }
        }
        return files
    }

    ///
    ///
    ///
    ///
    public static func committed(
        in repo: String, since: UInt64, on client: some GitRunning, revision: String = "HEAD"
    ) async -> [FileChange] {
        await committedSnapshot(in: repo, since: since, on: client, revision: revision) ?? []
    }

    /// Nil means unavailable/truncated, not a successful empty history.
    public static func committedSnapshot(
        in repo: String, since: UInt64, on client: some GitRunning, revision: String
    ) async -> [FileChange]? {
        // Git treats bare @0/@1 as approximate dates; an explicit raw timezone
        // keeps every Unix timestamp, including epoch zero, immutable.
        let args = [
            "-c", "core.pager=cat", "-c", "core.quotepath=false",
            "log", "--since=@\(since) +0000", "--numstat", "--no-renames",
            "--no-color", "--pretty=format:", revision,
        ]
        guard let raw = await run(args, in: repo, on: client, allowingTruncated: false) else { return nil }
        return parseNumstatTotals(raw)
            .map { FileChange(path: $0.key, status: .committed, added: $0.value.added,
                              removed: $0.value.removed) }
            .sorted { $0.path < $1.path }
    }

    /// Cheap immutable history identity; failed/unborn HEADs are never cached.
    public static func head(in repo: String, on client: some GitRunning) async -> String? {
        guard let raw = await run(["rev-parse", "--verify", "HEAD"], in: repo, on: client, allowingTruncated: false) else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard [40, 64].contains(value.utf8.count),
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        return value
    }

    ///
    ///
    public static func patch(
        of file: FileChange, in cwd: String, context: Int, on client: some GitRunning
    ) async -> String {
        let common = [
            "-c", "core.pager=cat",
            "diff", "--no-color", "--patch", "--unified=\(max(context, 0))",
        ]
        //
        //
        let target = await baseline(of: file, in: cwd, on: client)
        let args: [String] = if file.status == .untracked {
            common + ["--no-index", "--", "/dev/null",
                      (target.repo as NSString).appendingPathComponent(target.path)]
        } else {
            common + ["HEAD", "--", ":(top,literal)" + target.path]
        }
        let patch = await run(args, in: target.repo, on: client, ignoringExitCode: true) ?? ""
        if !patch.isEmpty { return patch }

        //
        let history = [
            "-c", "core.pager=cat",
            "log", "-1", "--patch", "--no-color", "--unified=\(max(context, 0))",
            "--", ":(top,literal)" + target.path,
        ]
        return await run(history, in: target.repo, on: client, ignoringExitCode: true) ?? ""
    }

    ///
    ///
    ///
    static func baseline(
        of file: FileChange, in cwd: String, on client: some GitRunning
    ) async -> (repo: String, path: String) {
        let repoRoot = file.repoRoot.flatMap { $0.isEmpty ? nil : $0 }
        guard (file.path as NSString).isAbsolutePath else {
            return (repoRoot ?? cwd, file.path)
        }
        //
        let directory = (file.path as NSString).deletingLastPathComponent
        guard let out = await run(
            ["rev-parse", "--show-toplevel", "--show-prefix"], in: directory, on: client
        ) else { return (repoRoot ?? cwd, file.path) }
        let lines = out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let top = lines.first, !top.isEmpty else { return (repoRoot ?? cwd, file.path) }
        let prefix = lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespaces) : ""
        return (top, prefix + (file.path as NSString).lastPathComponent)
    }

    ///
    ///
    public static func patch(from old: URL?, to new: URL?, context: Int) async -> String {
        let devNull = "/dev/null"
        let args = [
            "-c", "core.pager=cat",
            "diff", "--no-color", "--patch", "--unified=\(max(context, 0))",
            "--no-index", "--", old?.path ?? devNull, new?.path ?? devNull,
        ]
        //
        return await run(args, in: "/", on: LocalGit(), ignoringExitCode: true) ?? ""
    }

    public static func isRepository(_ cwd: String, on client: some GitRunning) async -> Bool {
        await run(["rev-parse", "--git-dir"], in: cwd, on: client) != nil
    }

    public static func root(of cwd: String, on client: some GitRunning) async -> String? {
        guard let out = await run(["rev-parse", "--show-toplevel"], in: cwd, on: client)
        else { return nil }
        let path = out
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    ///
    public static func absolutePath(of file: FileChange, fallbackCwd: String) -> String {
        if (file.path as NSString).isAbsolutePath { return file.path }
        let base = file.repoRoot ?? fallbackCwd
        return (base as NSString).appendingPathComponent(file.path)
    }

    ///
    public static func absolutePath(
        of file: FileChange, in cwd: String, on client: some GitRunning
    ) async -> String? {
        guard let root = await root(of: cwd, on: client) else { return nil }
        return (root as NSString).appendingPathComponent(file.path)
    }

    ///
    ///
    ///
    private static func run(
        _ args: [String], in cwd: String, on client: some GitRunning,
        ignoringExitCode: Bool = false, allowingTruncated: Bool = true
    ) async -> String? {
        guard let out = try? await client.runGit(args, in: cwd) else { return nil }
        return (ignoringExitCode || out.code == 0) && (allowingTruncated || !out.truncated)
            ? out.stdout : nil
    }

}

///
///
///
public enum SessionChanges {
    /// - Parameters:
    /// - Parameters:
    ///
    public static func visible(
        for session: Session,
        inDirectory: [FileChange],
        repoOfFile: [String: String],
        statusByRepo: [String: [FileChange]],
        missingDirs: Set<String> = [],
        committedByRepo: [String: [FileChange]] = [:]
    ) -> [FileChange] {
        visible(
            touched: session.isAgentSession ? session.touched : nil,
            inDirectory: inDirectory, repoOfFile: repoOfFile, statusByRepo: statusByRepo,
            missingDirs: missingDirs, committedByRepo: committedByRepo
        )
    }

    public static func visible(
        touched: [String]?,
        inDirectory: [FileChange],
        repoOfFile: [String: String],
        statusByRepo: [String: [FileChange]],
        missingDirs: Set<String> = [],
        committedByRepo: [String: [FileChange]] = [:]
    ) -> [FileChange] {
        guard let touched else { return inDirectory }

        func indexed(_ source: [String: [FileChange]]) -> [String: [String: FileChange]] {
            source.mapValues { changes in
                var table: [String: FileChange] = [:]
                for change in changes { table[change.path] = change }
                return table
            }
        }
        let byRepo = indexed(statusByRepo)
        let committed = indexed(committedByRepo)

        return touched.compactMap { absolute -> FileChange? in
            guard let repo = repoOfFile[absolute], !repo.isEmpty,
                  absolute.hasPrefix(repo + "/")
            else {
                let dir = (absolute as NSString).deletingLastPathComponent
                guard missingDirs.contains(dir) else {
                    return FileChange(
                        path: absolute,
                        status: repoOfFile[absolute] == "" ? .unmanaged : .clean
                    )
                }

                if let repo = statusByRepo.keys.first(where: { absolute.hasPrefix($0 + "/") }),
                   var change = byRepo[repo]?[String(absolute.dropFirst(repo.count + 1))]
                {
                    change.repoRoot = repo
                    return change
                }

                //
                //
                return nil
            }
            let relative = String(absolute.dropFirst(repo.count + 1))
            //
            var change = byRepo[repo]?[relative]
                ?? committed[repo]?[relative]
                ?? FileChange(path: relative, status: .clean)
            change.repoRoot = repo
            return change
        }
    }
}
