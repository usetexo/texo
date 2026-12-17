import Foundation
import Testing

@testable import TexoCore

@Suite("侧栏里一个会话该显示哪些改动")
struct SessionChangesTests {
    private func session(
        _ id: String = "s", program: String = "zsh", touched: [String] = []
    ) -> Session {
        var s = Session(
            id: id,
            kind: .terminal(command: ["zsh"], cwd: "/repo/sub", env: [], login: false),
            title: id, renamed: false, contentTitle: nil,
            task: nil, foreground: program, state: .idle, liveness: .restorable,
            createdAt: 0, parent: nil, agent: nil
        )
        s.touched = touched
        return s
    }

    private func agent(touched: [String]) -> Session {
        session(program: "claude", touched: touched)
    }

    @Test("外部 App 的文件记录与 TUI 共用状态、提交和仓库归属规则")
    func externalRecordsMatchTUI() {
        let touched = ["/a/x.swift", "/b/x.swift", "/a/done.swift", "/a/reverted.swift", "/loose.txt"]
        let repos = ["/a/x.swift": "/a", "/b/x.swift": "/b", "/a/done.swift": "/a",
                     "/a/reverted.swift": "/a", "/loose.txt": ""]
        let dirty = ["/a": [FileChange(path: "x.swift", status: .modified, added: 2, removed: 1)],
                     "/b": [FileChange(path: "x.swift", status: .added, added: 3)]]
        let committed = ["/a": [FileChange(path: "done.swift", status: .committed, added: 4)]]
        let external = SessionChanges.visible(touched: touched, inDirectory: [], repoOfFile: repos,
                                              statusByRepo: dirty, committedByRepo: committed)
        let tui = SessionChanges.visible(for: agent(touched: touched), inDirectory: [], repoOfFile: repos,
                                         statusByRepo: dirty, committedByRepo: committed)
        #expect(external == tui)
        #expect(external.map(\.status) == [.modified, .added, .committed, .clean, .unmanaged])
        #expect(external.filter(\.isPending).count == 3)
        #expect(external.prefix(2).map(\.repoRoot) == ["/a", "/b"])
    }

    @Test("空的 App 文件记录不能退回整仓库改动")
    func emptyExternalRecordsStayEmpty() {
        let dirty = [FileChange(path: "someone-else.swift", status: .modified)]
        #expect(SessionChanges.visible(touched: [], inDirectory: dirty, repoOfFile: [:], statusByRepo: [:]).isEmpty)
        #expect(SessionChanges.visible(touched: nil, inDirectory: dirty, repoOfFile: [:], statusByRepo: [:]) == dirty)
    }

    @Test("agent 会话列的是它自己动过的文件，不是目录里所有的改动")
    func anAgentSeesOnlyWhatItTouched() {
        let dirty = [
            FileChange(path: "src/app.rs", status: .modified, added: 12, removed: 3),
            FileChange(path: "别人改的.md", status: .modified),
            FileChange(path: "build.log", status: .untracked),
        ]
        let files = SessionChanges.visible(
            for: agent(touched: ["/repo/src/app.rs"]),
            inDirectory: dirty,
            repoOfFile: ["/repo/src/app.rs": "/repo"],
            statusByRepo: ["/repo": dirty]
        )
        #expect(files.map(\.path) == ["src/app.rs"])
        #expect(files[0].status == .modified)
        #expect(files[0].added == 12)
        #expect(files[0].repoRoot == "/repo")
    }

    @Test("agent 在另一个仓库里改的文件，按那个仓库解，不按会话所在的仓库")
    func filesAreResolvedAgainstTheirOwnRepository() {
        let copy = "/ws/.work/任务/proj"
        let files = SessionChanges.visible(
            for: agent(touched: ["\(copy)/app/Sources/x.swift"]),
            inDirectory: [],
            repoOfFile: ["\(copy)/app/Sources/x.swift": copy],
            statusByRepo: [
                "/ws": [],
                copy: [FileChange(path: "app/Sources/x.swift", status: .modified, added: 9, removed: 1)],
            ]
        )
        #expect(files.map(\.path) == ["app/Sources/x.swift"])
        #expect(files[0].status == .modified, "不该退化成「没差异」")
        #expect(files[0].added == 9)
        #expect(files[0].repoRoot == copy)
    }

    @Test("一轮里同时改了两个仓库，各归各的，相对路径不串")
    func twoRepositoriesInOneTurnDoNotCollide() {
        let files = SessionChanges.visible(
            for: agent(touched: ["/a/README.md", "/b/README.md"]),
            inDirectory: [],
            repoOfFile: ["/a/README.md": "/a", "/b/README.md": "/b"],
            statusByRepo: [
                "/a": [FileChange(path: "README.md", status: .modified, added: 1, removed: 0)],
                "/b": [FileChange(path: "README.md", status: .added, added: 50, removed: 0)],
            ]
        )
        #expect(files.map(\.status) == [.modified, .added])
        #expect(files.map(\.repoRoot) == ["/a", "/b"])
    }

    @Test("agent 动过、但 git 已经看不见的文件仍然在列，标成没差异")
    func aCommittedFileStaysOnTheList() {
        let files = SessionChanges.visible(
            for: agent(touched: ["/repo/src/done.rs"]),
            inDirectory: [],
            repoOfFile: ["/repo/src/done.rs": "/repo"],
            statusByRepo: ["/repo": []]
        )
        #expect(files.map(\.path) == ["src/done.rs"])
        #expect(files[0].status == .clean)
        #expect(files[0].repoRoot == "/repo", "仍然要说清是哪个仓库，不然 diff 无处可跑")
    }

    @Test("自己提交了的标成 ✓ 并带上行数，改回去了的才是 ·")
    func committedIsNotTheSameAsRevertedEvenThoughGitSaysNothing() {
        let files = SessionChanges.visible(
            for: agent(touched: ["/repo/done.rs", "/repo/undone.rs"]),
            inDirectory: [],
            repoOfFile: ["/repo/done.rs": "/repo", "/repo/undone.rs": "/repo"],
            statusByRepo: ["/repo": []],
            committedByRepo: [
                "/repo": [FileChange(path: "done.rs", status: .committed, added: 42, removed: 7)],
            ]
        )
        #expect(files.map(\.status) == [.committed, .clean])
        #expect(files[0].added == 42, "行数从那几个提交里加出来 —— 那是唯一的规模信息")
        #expect(files[0].repoRoot == "/repo")
        #expect(files.allSatisfy { !$0.isPending }, "两个都不再等人看")
    }

    @Test("提交完又接着改的，看的是工作区那份，不是历史")
    func uncommittedWorkWinsOverHistory() {
        let files = SessionChanges.visible(
            for: agent(touched: ["/repo/a.rs"]),
            inDirectory: [],
            repoOfFile: ["/repo/a.rs": "/repo"],
            statusByRepo: ["/repo": [FileChange(path: "a.rs", status: .modified, added: 3, removed: 1)]],
            committedByRepo: [
                "/repo": [FileChange(path: "a.rs", status: .committed, added: 42, removed: 7)],
            ]
        )
        #expect(files.map(\.status) == [.modified])
        #expect(files[0].added == 3)
        #expect(files[0].isPending)
    }

    @Test("两个仓库的历史各归各的，相对路径不串")
    func historyIsIndexedPerRepositoryToo() {
        let files = SessionChanges.visible(
            for: agent(touched: ["/a/README.md", "/b/README.md"]),
            inDirectory: [],
            repoOfFile: ["/a/README.md": "/a", "/b/README.md": "/b"],
            statusByRepo: ["/a": [], "/b": []],
            committedByRepo: [
                "/a": [FileChange(path: "README.md", status: .committed, added: 1, removed: 0)],
                "/b": [],
            ]
        )
        #expect(files.map(\.status) == [.committed, .clean])
        #expect(files.map(\.repoRoot) == ["/a", "/b"])
    }

    @Test("行尾那个数字和展开的行数永远是同一批东西")
    func theBadgeAndTheRowsCannotDisagree() {
        let files = SessionChanges.visible(
            for: agent(touched: (1 ... 7).map { "/repo/f\($0).rs" }),
            inDirectory: [],
            repoOfFile: Dictionary(uniqueKeysWithValues: (1 ... 7).map { ("/repo/f\($0).rs", "/repo") }),
            statusByRepo: ["/repo": []]
        )
        #expect(files.count == 7, "干净目录也要摊得出这 7 行")
    }

    @Test("不在任何仓库里的文件照样列出来，而且算「等你看」，不算「没差异」")
    func filesOutsideAnyRepositoryAreStillListed() {
        //
        let files = SessionChanges.visible(
            for: agent(touched: ["/etc/hosts"]),
            inDirectory: [], repoOfFile: ["/etc/hosts": ""], statusByRepo: [:]
        )
        #expect(files.map(\.path) == ["/etc/hosts"], "显示绝对路径，因为没有可相对的根")
        #expect(files[0].status == .unmanaged)
        #expect(files[0].isPending, "没有 git 不等于没东西看")
        #expect(files[0].repoRoot == nil)
    }

    @Test("仓库根还没问到时不至于把每一行都算错")
    func withoutARepoRootPathsAreLeftAlone() {
        let files = SessionChanges.visible(
            for: agent(touched: ["/repo/src/app.rs"]),
            inDirectory: [FileChange(path: "src/app.rs", status: .modified)],
            repoOfFile: [:],
            statusByRepo: ["/repo": [FileChange(path: "src/app.rs", status: .modified)]]
        )
        #expect(files.map(\.path) == ["/repo/src/app.rs"])
        #expect(files[0].status == .clean)
        #expect(!files[0].isPending)
    }

    @Test("提交掉的不计进行尾那个数字，但行还在")
    func committedRowsStayButStopCountingAsPending() {
        let files = SessionChanges.visible(
            for: agent(touched: ["/repo/a.rs", "/repo/b.rs", "/etc/hosts"]),
            inDirectory: [],
            repoOfFile: ["/repo/a.rs": "/repo", "/repo/b.rs": "/repo", "/etc/hosts": ""],
            statusByRepo: ["/repo": [FileChange(path: "a.rs", status: .modified)]]
        )
        #expect(files.count == 3, "三行都在 —— 提交掉的那行不能消失")
        #expect(files.map(\.status) == [.modified, .clean, .unmanaged])
        #expect(files.filter(\.isPending).map(\.path) == ["a.rs", "/etc/hosts"])
    }

    @Test("那份副本被删掉之后，那几行就不该再挂在那儿")
    func rowsDisappearWithTheTreeTheyPointedAt() {
        let gone = "/ws/.work/已删掉的任务/proj"
        let files = SessionChanges.visible(
            for: agent(touched: ["\(gone)/app/x.swift", "\(gone)/app/y.swift"]),
            inDirectory: [], repoOfFile: [:], statusByRepo: ["/ws": []],
            missingDirs: ["\(gone)/app"]
        )
        #expect(files.isEmpty)
    }

    @Test("恢复到正式仓库的提交记录在任务副本清理后仍可展开")
    func recoveredPublishedPathsSurviveTaskCopyCleanup() {
        let gone = "/ws/.work/done/proj/app/x.swift"
        let published = "/ws/proj/app/x.swift"
        let files = SessionChanges.visible(
            for: agent(touched: [published, gone]), inDirectory: [],
            repoOfFile: [published: "/ws/proj"], statusByRepo: ["/ws/proj": []],
            missingDirs: ["/ws/.work/done/proj/app"],
            committedByRepo: ["/ws/proj": [FileChange(path: "app/x.swift", status: .committed, added: 8, removed: 2)]]
        )
        #expect(files.count == 1, "列表必须保留已提交的真实文件")
        #expect(files[0].path == "app/x.swift")
        #expect(files[0].status == .committed)
        #expect(files[0].repoRoot == "/ws/proj", "点开差异使用仍存在的仓库")
        #expect(files[0].added == 8)
    }

    @Test("agent 自己删掉的文件仍然在列 —— 那个仓库还在，还报着 D")
    func aFileTheAgentDeletedIsStillAChange() {
        let files = SessionChanges.visible(
            for: agent(touched: ["/repo/gone/x.swift"]),
            inDirectory: [],
            repoOfFile: [:],
            statusByRepo: ["/repo": [FileChange(path: "gone/x.swift", status: .deleted)]],
            missingDirs: ["/repo/gone"]
        )
        #expect(files.map(\.path) == ["gone/x.swift"])
        #expect(files[0].status == .deleted)
        #expect(files[0].repoRoot == "/repo")
    }

    @Test("目录还在、只是不归任何仓库管的文件，照样留着")
    func aFileOutsideAnyRepoButStillOnDiskStays() {
        let files = SessionChanges.visible(
            for: agent(touched: ["/etc/hosts"]),
            inDirectory: [], repoOfFile: [:], statusByRepo: [:], missingDirs: []
        )
        #expect(files.map(\.path) == ["/etc/hosts"])
    }

    @Test("shell 会话没有上报，看的还是目录里有什么")
    func aPlainShellFallsBackToTheDirectory() {
        let dirty = [FileChange(path: "src/app.rs", status: .modified)]
        let files = SessionChanges.visible(
            for: session(), inDirectory: dirty, repoOfFile: [:], statusByRepo: ["/repo": dirty]
        )
        #expect(files.map(\.path) == ["src/app.rs"])
    }
}
