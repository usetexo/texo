import Foundation

/// A cached test executable must read fixtures from the currently verified tree,
/// rather than the absolute path of the release copy that first compiled it.
enum TestSources {
    static var root: URL {
        if let path = ProcessInfo.processInfo.environment["TEXO_TEST_SOURCE_ROOT"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
    static var directory: URL { root.appendingPathComponent("app/Tests/TexoCoreTests") }
}
