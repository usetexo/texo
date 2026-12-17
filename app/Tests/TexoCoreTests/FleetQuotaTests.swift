import Foundation
import Testing
@testable import TexoCore

@Suite("Fleet quota and review")
struct FleetQuotaTests {
    @Test func fleetReadsWalAndDoesNotCreateMissingDatabase() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try FleetSnapshot.read(root: root.path).resources.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        let store = try SQLiteCollections(url: root.appendingPathComponent("agent-resources.sqlite3"), kind: "texo-agent-resources-v1")
        let resource = #"{"machine":"worker","cwd":"/task","agent":"opencode","model":"fast","checked_at":1000,"installed":true,"active":2,"load_per_cpu":0.5,"memory_available_percent":50,"quota":{"windows":[{"id":"five_hour","remaining":60,"resets_at":2000}]}}"#
        try store.put("resources", "a", Data(resource.utf8))
        let snapshot = try FleetSnapshot.read(root: root.path)
        #expect(snapshot.resources.count == 1)
        #expect(snapshot.resources[0].fresh(at: 1059))
        #expect(!snapshot.resources[0].fresh(at: 1061))
        #expect(!snapshot.resources[0].fresh(at: 900))
        #expect(snapshot.resources[0].quota?.windows[0].label == "5h")
    }
    @Test func quotaLevelsFollowUsedShare() {
        #expect(FleetQuotaLevel.of(remaining: 58, fresh: true) == .normal)
        #expect(FleetQuotaLevel.of(remaining: 40, fresh: true) == .near)
        #expect(FleetQuotaLevel.of(remaining: 10.5, fresh: true) == .near)
        #expect(FleetQuotaLevel.of(remaining: 10, fresh: true) == .low)
        #expect(FleetQuotaLevel.of(remaining: -3, fresh: true) == .low)
        #expect(FleetQuotaLevel.of(remaining: 90, fresh: false) == .stale)
        #expect(FleetQuotaLevel.of(remaining: .nan, fresh: true) == .stale)
        #expect(FleetQuotaLevel.used(32) == 68)
        #expect(FleetQuotaLevel.near.note == "Near limit")
        #expect(FleetQuotaLevel.normal.note == nil)
    }
    @Test func reviewCommitsOnlySelectedFileAndRefusesChangedPatch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = LocalGit()
        func git(_ args: [String]) async throws -> String {
            let result = try await client.runGit(args, in: root.path)
            #expect(result.code == 0)
            return result.stdout
        }
        _ = try await git(["init", "-q"])
        _ = try await git(["config", "user.name", "Fixture"])
        _ = try await git(["config", "user.email", "fixture@example.test"])
        for name in ["a", "b"] { try "old\n".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        _ = try await git(["add", "."]); _ = try await git(["commit", "-qm", "initial"])
        for name in ["a", "b"] { try "new\n".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        _ = try await git(["add", "b"])
        let file = FileChange(path: "a", status: .modified, repoRoot: root.path)
        let patch = await Git.patch(of: file, in: root.path, context: 3, on: client)
        try await GitFileReview.perform(.commit("review a"), file: file, cwd: root.path, reviewedPatch: patch, on: client)
        #expect(try await git(["diff", "--cached", "--name-only"]).trimmingCharacters(in: .whitespacesAndNewlines) == "b")
        #expect(try await git(["show", "HEAD:b"]) == "old\n")
        try "third\n".write(to: root.appendingPathComponent("a"), atomically: true, encoding: .utf8)
        do {
            try await GitFileReview.perform(.restore, file: file, cwd: root.path, reviewedPatch: patch, on: client)
            Issue.record("stale review must refuse write")
        } catch { }
        let fresh = await Git.patch(of: file, in: root.path, context: 3, on: client)
        try await GitFileReview.perform(.restore, file: file, cwd: root.path, reviewedPatch: fresh, on: client)
        #expect(try String(contentsOf: root.appendingPathComponent("a"), encoding: .utf8) == "new\n")
        #expect(try await git(["diff", "--cached", "--name-only"]).trimmingCharacters(in: .whitespacesAndNewlines) == "b")
    }
}
