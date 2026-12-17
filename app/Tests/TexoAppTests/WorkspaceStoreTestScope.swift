import Foundation
import Testing
import TexoCore
@testable import TexoApp

/// The serial Core runner gives suites one process. A case that creates a
/// `WorkspaceModel` needs its own store files and its own single-writer lease,
/// including across awaits: a model kept alive by a view or a task from an
/// earlier suite still holds the ambient root's layout lease, so the next
/// model would be a permanently standby replica and every save would fail.
///
/// Process-wide services may retain the path they first opened. Keep each
/// case's files valid until the test runner exits, just like its outer home.
struct WorkspaceStoreTestScope: SuiteTrait, TestTrait, TestScoping {
    private static let directory: URL = {
        let base = URL(fileURLWithPath: "/tmp").appendingPathComponent("texo-ws-" + UUID().uuidString)
        atexit { try? FileManager.default.removeItem(at: WorkspaceStoreTestScope.directory) }
        return base
    }()

    var isRecursive: Bool { true }

    func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
        !test.isSuite && testCase == nil ? self : nil
    }

    func provideScope(for test: Test, testCase: Test.Case?,
                      performing body: @Sendable () async throws -> Void) async throws {
        try #require(WorkspacePersistence.waitForPendingIO(timeout: 10))
        let root = Self.directory.appendingPathComponent(String(UUID().uuidString.prefix(16)))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let previous = getenv("TEXO_HOME").map { String(cString: $0) }
        try #require(setenv("TEXO_HOME", root.path, 1) == 0)
        defer {
            #expect(WorkspacePersistence.waitForPendingIO(timeout: 10))
            if let previous {
                setenv("TEXO_HOME", previous, 1)
            } else {
                unsetenv("TEXO_HOME")
            }
        }
        try await body()
    }
}
