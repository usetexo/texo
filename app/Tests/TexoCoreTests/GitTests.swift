import Foundation
import Testing

@testable import TexoCore

@Suite("git 输出解析")
struct GitTests {
    private func z(_ entries: [String]) -> String {
        entries.joined(separator: "\0") + "\0"
    }

    @Test("常见的几种状态都认得出")
    func statuses() {
        let files = Git.parseStatus(z([
            " M src/host.rs",
            "A  new.rs",
            " D gone.rs",
            "?? untracked.rs",
        ]))
        #expect(files.map(\.path) == ["src/host.rs", "new.rs", "gone.rs", "untracked.rs"])
        #expect(files.map(\.status) == [.modified, .added, .deleted, .untracked])
    }

    @Test("暂存过又改了的取工作区那一侧")
    func indexAndWorktreeDisagree() {
        let files = Git.parseStatus(z(["MM src/host.rs"]))
        #expect(files.first?.status == .modified)
    }

    @Test("重命名要跳过后面那个旧路径字段")
    func renames() {
        let files = Git.parseStatus(z(["R  new/name.rs", "old/name.rs", " M other.rs"]))
        #expect(files.map(\.path) == ["new/name.rs", "other.rs"])
        #expect(files.first?.status == .renamed)
    }

    @Test("路径里有空格和中文也不会被切坏")
    func awkwardPaths() {
        let files = Git.parseStatus(z([" M src/我的 文件.rs", "?? a b/c d.txt"]))
        #expect(files.map(\.path) == ["src/我的 文件.rs", "a b/c d.txt"])
    }

    @Test("空输出就是没有改动")
    func empty() {
        #expect(Git.parseStatus("").isEmpty)
        #expect(Git.parseStatus("\0").isEmpty)
    }

    @Test("坏行跳过，不会崩")
    func garbage() {
        #expect(Git.parseStatus(z(["x", "", "??ok.rs"])).isEmpty)
    }

    @Test("numstat 解出增删行数")
    func numstat() {
        let counts = Git.parseNumstat("42\t8\tsrc/host.rs\n3\t1\tsrc/screen.rs\n")
        #expect(counts["src/host.rs"]?.added == 42)
        #expect(counts["src/host.rs"]?.removed == 8)
        #expect(counts["src/screen.rs"]?.removed == 1)
    }

    @Test("二进制文件不给数字，而不是给 0")
    func binaryFiles() {
        let counts = Git.parseNumstat("-\t-\timage.png\n")
        #expect(counts["image.png"] != nil)
        #expect(counts["image.png"]?.added == nil)
        #expect(counts["image.png"]?.removed == nil)
    }

    @Test("同一个文件在多个提交里的增删要加起来，不是取最后一次")
    func numstatTotalsAccumulateAcrossCommits() {
        let totals = Git.parseNumstatTotals("3\t1\tsrc/app.rs\n10\t0\tsrc/app.rs\n2\t2\tREADME.md\n")
        #expect(totals["src/app.rs"]?.added == 13)
        #expect(totals["src/app.rs"]?.removed == 1)
        #expect(totals["README.md"]?.added == 2)
    }

    @Test("有一次是二进制，整条就不给数字")
    func aBinaryRevisionPoisonsTheWholeTotal() {
        let totals = Git.parseNumstatTotals("5\t1\tlogo.png\n-\t-\tlogo.png\n")
        #expect(totals["logo.png"] != nil, "文件本身仍然算「提交过」")
        #expect(totals["logo.png"]?.added == nil)
        #expect(totals["logo.png"]?.removed == nil)
    }

    @Test("numstat 里的重命名跳过，不影响列表本身")
    func numstatRenames() {
        let counts = Git.parseNumstat("1\t1\tsrc/{a => b}.rs\n5\t0\tclean.rs\n")
        #expect(counts["clean.rs"]?.added == 5)
        #expect(counts.count == 1)
    }
}

private func runGit(_ args: [String], in dir: String) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    p.arguments = args
    p.currentDirectoryURL = URL(fileURLWithPath: dir)
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    var env = ProcessInfo.processInfo.environment
    env["GIT_AUTHOR_NAME"] = "t"; env["GIT_AUTHOR_EMAIL"] = "t@t"
    env["GIT_COMMITTER_NAME"] = "t"; env["GIT_COMMITTER_EMAIL"] = "t@t"
    p.environment = env
    try p.run()
    p.waitUntilExit()
}

///
@Suite("git 真的出得了 patch，而且解得开")
struct GitDiffTests {
    private func withRepository(_ body: (String) async throws -> Void) async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("texo-git-diff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func git(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = dir
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            var env = ProcessInfo.processInfo.environment
            env["GIT_AUTHOR_NAME"] = "t"; env["GIT_AUTHOR_EMAIL"] = "t@t"
            env["GIT_COMMITTER_NAME"] = "t"; env["GIT_COMMITTER_EMAIL"] = "t@t"
            p.environment = env
            try p.run()
            p.waitUntilExit()
        }

        try git(["init", "-q", "."])
        try "a\nb\nc\n".write(to: dir.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        try git(["add", "."])
        try git(["commit", "-qm", "init"])
        try await body(dir.path)
    }

    @Test("改过的文件出的是完整 patch，不是只有一行统计")
    func aModifiedFileYieldsARealPatch() async throws {
        try await withRepository { repo in
            try "a\nB\nc\n".write(
                to: URL(fileURLWithPath: repo).appendingPathComponent("f.txt"),
                atomically: true, encoding: .utf8
            )
            let out = await Git.patch(
                of: FileChange(path: "f.txt", status: .modified), in: repo, context: 3, on: LocalGit()
            )
            #expect(out.contains("@@"), "没有块头 = 根本没出 patch")
            let parsed = UnifiedDiff.parse(out)
            #expect(parsed.count == 1)
            #expect(parsed[0].added == 1)
            #expect(parsed[0].removed == 1)
            let addedLines = parsed[0].hunks[0].lines.filter { $0.kind == .added }
            #expect(addedLines.contains(where: { $0.text.contains("B") }))
        }
    }

    @Test("未跟踪的新文件也出完整内容，不是只有一行统计")
    func anUntrackedFileYieldsItsWholeContent() async throws {
        try await withRepository { repo in
            try "新文件第一行\n新文件第二行\n".write(
                to: URL(fileURLWithPath: repo).appendingPathComponent("新的.txt"),
                atomically: true, encoding: .utf8
            )
            let out = await Git.patch(
                of: FileChange(path: "新的.txt", status: .untracked), in: repo, context: 3, on: LocalGit()
            )
            let parsed = UnifiedDiff.parse(out)
            #expect(parsed.first?.added == 2, "整份内容都该当成新增列出来")
            #expect(parsed.first?.hunks.first?.lines.first?.text == "新文件第一行")
        }
    }

    ///
    private func withRepositoryAndInnerCopy(
        _ body: (String, String) async throws -> Void
    ) async throws {
        try await withRepository { outer in
            try ".work/\n".write(toFile: outer + "/.gitignore", atomically: true, encoding: .utf8)
            try runGit(["add", ".gitignore"], in: outer)
            try runGit(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "ignore .work"], in: outer)
            try FileManager.default.createDirectory(
                atPath: outer + "/.work/task/proj", withIntermediateDirectories: true)
            let copy = outer + "/.work/task/proj"
            try runGit(["init", "-q", "."], in: copy)
            try "a\nb\n".write(toFile: copy + "/host.swift", atomically: true, encoding: .utf8)
            try runGit(["add", "."], in: copy)
            try runGit(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init"], in: copy)
            try "a\nB\n".write(toFile: copy + "/host.swift", atomically: true, encoding: .utf8)
            try await body(outer, copy)
        }
    }

    ///
    @Test("副本里只有绝对路径的改动，也能在它自己那个仓库里拿到基线")
    func anAbsolutePathChangeFindsItsBaselineInItsOwnRepository() async throws {
        try await withRepositoryAndInnerCopy { outer, copy in
            let file = copy + "/host.swift"
            let out = await Git.patch(
                of: FileChange(path: file, status: .unmanaged), in: outer, context: 3, on: LocalGit()
            )
            let parsed = UnifiedDiff.parse(out)
            #expect(parsed.count == 1, "没拿到基线时这里会是空的")
            #expect(parsed.first?.added == 1)
            #expect(parsed.first?.removed == 1)
        }
    }

    ///
    @Test("仓库根和会话目录不是同一个时，按仓库根问基线")
    func aKnownRepositoryRootWinsOverTheSessionDirectory() async throws {
        try await withRepositoryAndInnerCopy { outer, copy in
            let out = await Git.patch(
                of: FileChange(path: "host.swift", status: .modified, repoRoot: copy),
                in: outer, context: 3, on: LocalGit()
            )
            let parsed = UnifiedDiff.parse(out)
            #expect(parsed.first?.added == 1)
            #expect(parsed.first?.removed == 1)
        }
    }

    @Test("agent 改完自己提交了：退一步显示最后那个提交的完整 patch")    func aCommittedChangeFallsBackToItsCommit() async throws {
        try await withRepository { repo in
            let file = URL(fileURLWithPath: repo).appendingPathComponent("f.txt")
            try "a\n提交进去的那一行\nc\n".write(to: file, atomically: true, encoding: .utf8)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qam", "改了一下"]
            p.currentDirectoryURL = URL(fileURLWithPath: repo)
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()

            let out = await Git.patch(
                of: FileChange(path: "f.txt", status: .clean), in: repo, context: 3, on: LocalGit()
            )
            let parsed = UnifiedDiff.parse(out)
            let lines = parsed.first?.hunks.first?.lines ?? []
            #expect(lines.contains(where: { $0.text.contains("提交进去的那一行") }))
        }
    }

    ///
    private func commit(in repo: String, message: String, at when: UInt64) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["commit", "-qam", message]
        p.currentDirectoryURL = URL(fileURLWithPath: repo)
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        env["GIT_AUTHOR_NAME"] = "t"; env["GIT_AUTHOR_EMAIL"] = "t@t"
        env["GIT_COMMITTER_NAME"] = "t"; env["GIT_COMMITTER_EMAIL"] = "t@t"
        env["GIT_AUTHOR_DATE"] = "@\(when) +0000"
        env["GIT_COMMITTER_DATE"] = "@\(when) +0000"
        p.environment = env
        try p.run(); p.waitUntilExit()
    }

    @Test("问得出「会话开始之后提交过什么」，行数按多次提交加起来")
    func committedSinceReportsWhatLandedDuringTheSession() async throws {
        try await withRepository { repo in
            let base = UInt64(Date().timeIntervalSince1970)
            let file = URL(fileURLWithPath: repo).appendingPathComponent("f.txt")

            try "a\nB\nc\n".write(to: file, atomically: true, encoding: .utf8)
            try commit(in: repo, message: "一", at: base + 3600)
            try "a\nB\nC\n".write(to: file, atomically: true, encoding: .utf8)
            try "x\ny\n".write(
                to: URL(fileURLWithPath: repo).appendingPathComponent("新增.txt"),
                atomically: true, encoding: .utf8
            )
            let add = Process()
            add.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            add.arguments = ["add", "."]
            add.currentDirectoryURL = URL(fileURLWithPath: repo)
            add.standardOutput = FileHandle.nullDevice
            add.standardError = FileHandle.nullDevice
            try add.run(); add.waitUntilExit()
            try commit(in: repo, message: "二", at: base + 7200)

            let files = await Git.committed(in: repo, since: base + 60, on: LocalGit())
            #expect(files.map(\.path) == ["f.txt", "新增.txt"], "定序 —— 这份结果每三秒重算一次")
            #expect(files.allSatisfy { $0.status == .committed })
            #expect(files[0].added == 2)
            #expect(files[0].removed == 2)
            #expect(files[1].added == 2)
        }
    }

    @Test("中文名的文件也报得出行数 —— git 默认会把它转义成八进制串")
    func nonAsciiPathsSurviveNumstat() async throws {
        try await withRepository { repo in
            let base = UInt64(Date().timeIntervalSince1970)
            try "一\n二\n".write(
                to: URL(fileURLWithPath: repo).appendingPathComponent("中文.txt"),
                atomically: true, encoding: .utf8
            )
            let add = Process()
            add.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            add.arguments = ["add", "."]
            add.currentDirectoryURL = URL(fileURLWithPath: repo)
            add.standardOutput = FileHandle.nullDevice
            add.standardError = FileHandle.nullDevice
            try add.run(); add.waitUntilExit()
            try commit(in: repo, message: "加个中文名的", at: base + 3600)

            let files = await Git.committed(in: repo, since: base + 60, on: LocalGit())
            #expect(files.map(\.path) == ["中文.txt"])
            #expect(files[0].added == 2)
        }
    }

    @Test("中文名的文件在改动列表里也带得出增删行数")
    func nonAsciiPathsAlsoKeepTheirCountsInTheChangeList() async throws {
        try await withRepository { repo in
            let file = URL(fileURLWithPath: repo).appendingPathComponent("中文.txt")
            try "一\n".write(to: file, atomically: true, encoding: .utf8)
            let add = Process()
            add.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            add.arguments = ["add", "."]
            add.currentDirectoryURL = URL(fileURLWithPath: repo)
            add.standardOutput = FileHandle.nullDevice
            add.standardError = FileHandle.nullDevice
            try add.run(); add.waitUntilExit()
            try commit(in: repo, message: "加个中文名的", at: UInt64(Date().timeIntervalSince1970))
            try "一\n二\n".write(to: file, atomically: true, encoding: .utf8)

            let files = await Git.changes(in: repo, on: LocalGit())
            let target = files.first { $0.path == "中文.txt" }
            #expect(target != nil, "状态那半本来就没问题（status -z 不转义）")
            #expect(target?.added == 1, "行数那半以前是静默丢失的")
        }
    }

    @Test("Unix 零时间包含旧提交，不能被 Git 解成当前时间")
    func epochZeroIncludesOldCommits() async throws {
        try await withRepository { repo in
            try "older\n".write(toFile: repo + "/f.txt", atomically: true, encoding: .utf8)
            try commit(in: repo, message: "old timestamp", at: 1_600_000_000)
            let files = await Git.committed(in: repo, since: 0, on: LocalGit())
            #expect(files.first?.added == 4)
            #expect(files.first?.removed == 3)
        }
    }

    @Test("历史查询绑定读到的 HEAD，不混入之后的提交")
    func pinnedHistorySurvivesHeadChanges() async throws {
        try await withRepository { repo in
            let head = try #require(await Git.head(in: repo, on: LocalGit()))
            let before = try #require(await Git.committedSnapshot(in: repo, since: 0, on: LocalGit(), revision: head))
            #expect(before.first?.added == 3)
            try "changed\n".write(toFile: repo + "/f.txt", atomically: true, encoding: .utf8)
            try commit(in: repo, message: "later commit", at: UInt64(Date().timeIntervalSince1970) + 1)
            #expect(await Git.head(in: repo, on: LocalGit()) != head)
            #expect(await Git.committedSnapshot(in: repo, since: 0, on: LocalGit(), revision: head) == before)
            #expect(await Git.committedSnapshot(in: repo, since: 0, on: LocalGit(), revision: "HEAD") != before)
        }
    }

    @Test("会话开始之前的提交不算它的")
    func historyBeforeTheSessionDoesNotCount() async throws {
        try await withRepository { repo in
            let file = URL(fileURLWithPath: repo).appendingPathComponent("f.txt")
            try "a\nB\nc\n".write(to: file, atomically: true, encoding: .utf8)
            let base = UInt64(Date().timeIntervalSince1970)
            try commit(in: repo, message: "会话开始之前就提交了", at: base + 3600)

            let files = await Git.committed(in: repo, since: base + 7200, on: LocalGit())
            #expect(files.isEmpty)
        }
    }
}


private actor CountingGit: GitRunning {
    var calls: [[String]] = []
    let status: String
    init(status: String) { self.status = status }
    func runGit(_ args: [String], in cwd: String) async throws -> (stdout: String, code: Int32, truncated: Bool) {
        calls.append(args)
        return (args.first == "status" ? status : "1\t0\tfile.swift\n", 0, false)
    }
}

@Suite("Git refresh process budget")
struct GitRefreshTests {
    @Test func cleanRepositoryDoesNotSpawnDiff() async {
        let runner = CountingGit(status: "")
        let files = await Git.changes(in: "/repo", on: runner)
        #expect(files.isEmpty)
        #expect(await runner.calls.count == 1)
    }
    @Test func dirtyRepositoryStillIncludesLineCounts() async {
        let runner = CountingGit(status: " M file.swift\0")
        let files = await Git.changes(in: "/repo", on: runner)
        #expect(files.first?.added == 1)
        #expect(await runner.calls.count == 2)
    }
    @Test func historyFailureIsDistinctFromSuccessfulEmptyHistory() async {
        #expect(await Git.committedSnapshot(in: "/repo", since: 0,
            on: SnapshotGit(output: "", code: 1), revision: "HEAD") == nil)
        #expect(await Git.committedSnapshot(in: "/repo", since: 0,
            on: SnapshotGit(output: "", truncated: true), revision: "HEAD") == nil)
        #expect(await Git.committedSnapshot(in: "/repo", since: 0,
            on: SnapshotGit(output: ""), revision: "HEAD") == [])
    }
    @Test func headRequiresACompleteObjectIdentity() async {
        for value in [String(repeating: "a", count: 40), String(repeating: "b", count: 64)] {
            #expect(await Git.head(in: "/repo", on: SnapshotGit(output: value + "\n")) == value)
        }
        for value in ["HEAD", "fatal: unborn HEAD", "deadbeef", String(repeating: "g", count: 40)] {
            #expect(await Git.head(in: "/repo", on: SnapshotGit(output: value)) == nil)
        }
        #expect(await Git.head(in: "/repo", on: SnapshotGit(output: String(repeating: "a", count: 40), code: 1)) == nil)
    }
    @Test func truncatedHeadIsNotCachedEvenWhenItLooksLikeAnObjectID() async {
        #expect(await Git.head(in: "/repo", on: SnapshotGit(output: String(repeating: "a", count: 40), truncated: true)) == nil)
    }
    @Test func watchProtocolPreservesRepositoryPaths() throws {
        let request = BrokerRequest.watchGit(paths: ["/repo one", "/repo two"]).json(seq: 7)
        #expect(request["req"] as? String == "watch_git")
        #expect(request["paths"] as? [String] == ["/repo one", "/repo two"])
        guard case let .event(event) = try BrokerDecoder.decode(line: #"{"event":"git_changed","paths":["/repo one","/repo two"]}"#) else {
            Issue.record("Expected repository event"); return
        }
        #expect(event == .gitChanged(paths: ["/repo one", "/repo two"]))
    }
    @Test func worktreeCreateRejectsNonGitDirectory() async {
        do {
            _ = try await GitWorktree.create(in: "/tmp", on: SnapshotGit(output: "", code: 128))
            Issue.record("Expected non-git directory to fail")
        } catch {
            #expect(error.localizedDescription.contains("Git 仓库"))
        }
    }
    @Test func pushRejectsDetachedHead() async {
        do {
            try await GitFileReview.push(in: "/repo", on: SnapshotGit(output: "HEAD\n"))
            Issue.record("Expected detached HEAD to fail")
        } catch {
            #expect(error.localizedDescription.contains("游离 HEAD"))
        }
    }
    @Test func sessionCleanupIsolationProtocolRoundTrip() throws {
        let req = BrokerRequest.prepareIsolatedWorkspace(source: "/repo/demo", label: "task-1").json(seq: 9)
        #expect(req["req"] as? String == "session_cleanup")
        let control = req["control"] as? [String: Any]
        #expect(control?["op"] as? String == "prepare_isolated")
        #expect(control?["source"] as? String == "/repo/demo")
        #expect(control?["mode"] as? String == "cow")
        #expect(control?["label"] as? String == "task-1")

        let line = #"{"res":"session_cleanup","seq":9,"result":{"path":"/tmp/sandboxes/demo-123","managed":{"path":"/tmp/sandboxes/demo-123","kind":"isolated_workspace","source":"/repo/demo","isolation_mode":"cow"}}}"#
        guard case let .response(seq: 9, .sessionCleanup(data)) = try BrokerDecoder.decode(line: line) else {
            Issue.record("Expected sessionCleanup response"); return
        }
        let prepared = try JSONDecoder().decode(PreparedIsolation.self, from: data)
        #expect(prepared.path == "/tmp/sandboxes/demo-123")
        #expect(prepared.managed.isolationMode == .cow)
        #expect(prepared.managed.source == "/repo/demo")
    }
}

private struct SnapshotGit: GitRunning {
    let output: String
    var code: Int32 = 0
    var truncated = false
    func runGit(_ args: [String], in cwd: String) async throws -> (stdout: String, code: Int32, truncated: Bool) {
        (output, code, truncated)
    }
}
