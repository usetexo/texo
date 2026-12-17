import Foundation

///
///
///
public enum MachineIdentity {
    /// Stable, short and unique even when two Macs have the same computer name.
    public static func relayName() -> String {
        relayName(id: id())
    }

    ///
    public static func relayName(id: String) -> String {
        "mac-" + String(id.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(12))
    }
    ///
    private static let cached = Lock()

    private final class Lock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?

        func get(_ make: () -> String) -> String {
            lock.lock()
            defer { lock.unlock() }
            if let value { return value }
            let fresh = make()
            value = fresh
            return fresh
        }
    }

    public static func id() -> String {
        cached.get { id(root: Paths.root()) }
    }

    static func id(root: String) -> String {
        let url = URL(fileURLWithPath: root).appendingPathComponent("machine-id")
        if let existing = try? String(contentsOf: url, encoding: .utf8) {
            let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        let fresh = UUID().uuidString.lowercased()
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? fresh.write(to: url, atomically: true, encoding: .utf8)
        return fresh
    }

    ///
    public static func name() -> String {
        if let computer = Host.current().localizedName, !computer.isEmpty { return computer }
        return ProcessInfo.processInfo.hostName
    }
}
