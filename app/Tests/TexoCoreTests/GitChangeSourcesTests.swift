import Darwin
import Foundation
import Testing
@testable import TexoCore

@Suite(.serialized) struct GitChangeSourcesTests {
    @Test func includesCwdAndIndependentTouchedDirectories() {
        let sources = GitChangeSources(directory: "/workspace", touched: [
            "/workspace/.work/任务/repo/文件.swift", "/workspace/.work/任务/repo/另一个.swift",
            "/elsewhere/测试.md", "/elsewhere/测试.md",
        ])
        #expect(sources.directories == ["/workspace", "/workspace/.work/任务/repo", "/elsewhere"])
        var resolved: [String] = []
        let missing = sources.unresolvedRepositories(repositoryForDirectory: {
            resolved.append($0); return $0
        }, changedPaths: { _ in [] })
        #expect(missing == ["/workspace/.work/任务/repo", "/elsewhere"])
        #expect(resolved.count == 2)
    }

    @Test func statusAndOwnershipAreResolvedAgainWithoutReparsingPaths() {
        let sources = GitChangeSources(directory: nil, touched: ["/repo/nested/文件.swift"])
        #expect(sources.unresolvedRepositories(repositoryForDirectory: { _ in "/repo" },
            changedPaths: { _ in ["nested/文件.swift"] }).isEmpty)
        #expect(sources.unresolvedRepositories(repositoryForDirectory: { _ in "/repo" },
            changedPaths: { _ in [] }) == ["/repo"])
        #expect(sources.unresolvedRepositories(repositoryForDirectory: { _ in "/repo/nested" },
            changedPaths: { _ in [] }) == ["/repo/nested"])
        #expect(sources.unresolvedRepositories(repositoryForDirectory: { _ in nil },
            changedPaths: { _ in [] }).isEmpty)
        #expect(sources.unresolvedRepositories(repositoryForDirectory: { _ in "" },
            changedPaths: { _ in [] }).isEmpty)
        #expect(sources.unresolvedRepositories(repositoryForDirectory: { _ in "/rep" },
            changedPaths: { _ in [] }).isEmpty)
        // Same path on another machine can have a different status snapshot.
        #expect(sources.unresolvedRepositories(repositoryForDirectory: { _ in "/repo" },
            changedPaths: { _ in ["unrelated"] }) == ["/repo"])
    }

    @Test func multipleDirectoriesProduceOneHistoryQueryPerRepository() {
        let sources = GitChangeSources(directory: "/repo", touched: [
            "/repo/a/one", "/repo/b/two", "/other/three", "/repo-other/four",
        ])
        let roots = ["/repo/a": "/repo", "/repo/b": "/repo", "/other": "/other", "/repo-other": "/repo"]
        let result = sources.unresolvedRepositories(repositoryForDirectory: { roots[$0] },
            changedPaths: { $0 == "/other" ? ["three"] : [] })
        #expect(result == ["/repo"])
        let empty = GitChangeSources(directory: nil, touched: [])
        #expect(empty.directories.isEmpty)
        #expect(empty.unresolvedRepositories(repositoryForDirectory: { _ in nil }, changedPaths: { _ in [] }).isEmpty)
    }

    private func cpu() -> Double {
        var time = timespec(); clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
    }

    @Test func repeatedRefreshComparison() {
        let repos: [String] = (0..<4).map { "/工作区/仓库-\($0)" }
        let relativePaths: [String] = (0..<400).map { "目录/文件-\($0).swift" }
        var status: [String: [String]] = [:]
        var roots: [String: String] = [:]
        for repo in repos { status[repo] = relativePaths; roots[repo + "/目录"] = repo }
        var touched: [[String]] = []
        for i in 0..<12 {
            let prefix = repos[i % 4] + "/"
            let files: [String] = relativePaths.suffix(200).map { prefix + $0 }
            touched.append(files)
        }
        let sources = touched.map { GitChangeSources(directory: nil, touched: $0) }
        var oldQueries = 0, newQueries = 0, oldComparisons = 0
        let oldStart = cpu()
        for _ in 0..<4 {
            for files in touched {
                var required: Set<String> = []
                for path in files {
                    let directory = (path as NSString).deletingLastPathComponent
                    guard let repo = roots[directory], path.hasPrefix(repo + "/") else { continue }
                    let explained = status[repo]?.contains { candidate in
                        oldComparisons += 1; return candidate == String(path.dropFirst(repo.count + 1))
                    } ?? false
                    if !explained { required.insert(repo) }
                }
                oldQueries += required.count
            }
        }
        let oldMS = (cpu() - oldStart) * 1000
        let newStart = cpu()
        for _ in 0..<4 {
            // Include rebuilding the fresh status membership indexes in the timing.
            let changed = status.mapValues(Set.init)
            for input in sources {
                newQueries += input.unresolvedRepositories(repositoryForDirectory: { roots[$0] },
                    changedPaths: { changed[$0] ?? [] }).count
            }
        }
        let newMS = (cpu() - newStart) * 1000
        #expect(oldQueries == 0 && newQueries == oldQueries)
        #expect(oldComparisons == 2_884_800)
        print("METRIC git-source-refresh sessions=12 touchedPerSession=200 rounds=4 oldComparisons=\(oldComparisons) oldCPUMS=\(oldMS) newCPUMS=\(newMS)")
    }
}
