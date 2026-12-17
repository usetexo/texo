import Foundation

/// AgentTools belongs to the original Native preference domain even when its
/// business-only executable is packaged under a different bundle identifier.
enum AgentToolPreferencesAuthority {
    static let nativeDomain = "com.usetexo.app"

    static func make(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        isProbe: Bool = ProcessInfo.processInfo.environment["TEXO_PROBE"] != nil,
        standard: () -> UserDefaults = { UserDefaults.standard },
        suite: (String) -> UserDefaults? = { UserDefaults(suiteName: $0) }
    ) -> UserDefaults? {
        // A probe must explicitly inject its controlled API object. HOME alone
        // does not isolate CFPreferences and must not select a real domain.
        guard !isProbe else { return nil }
        if bundleIdentifier == nativeDomain { return standard() }
        // No fallback to the helper's application domain if this is unavailable.
        return suite(nativeDomain)
    }

    /// Original shared/remote singletons also participate in Native probes.
    /// This is an explicit probe policy, never a production suite-error fallback.
    static func sharedDefaults() -> UserDefaults? {
        if ProcessInfo.processInfo.environment["TEXO_PROBE"] != nil {
            return AgentToolProbeDefaults()
        }
        return make()
    }
}

/// Complete heap-backed UserDefaults API used only with TEXO_PROBE. No original
/// or helper preference domain is read, copied, registered or written.
final class AgentToolProbeDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    init() {
        precondition(ProcessInfo.processInfo.environment["TEXO_PROBE"] != nil)
        super.init(suiteName: "texo-agent-tools-controlled-probe-" + UUID().uuidString)!
    }
    override func object(forKey key: String) -> Any? {
        lock.lock(); defer { lock.unlock() }; return values[key]
    }
    override func dictionary(forKey key: String) -> [String: Any]? {
        lock.lock(); defer { lock.unlock() }; return values[key] as? [String: Any]
    }
    override func set(_ value: Any?, forKey key: String) {
        lock.lock(); defer { lock.unlock() }; values[key] = value
    }
    override func removeObject(forKey key: String) {
        lock.lock(); defer { lock.unlock() }; values.removeValue(forKey: key)
    }
}
