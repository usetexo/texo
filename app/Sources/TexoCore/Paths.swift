import Foundation

public enum Paths {
    ///
    public static let sunPathMax = 104

    public static func normalizeHomeName(_ raw: String?) -> String {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.contains("/"),
              trimmed != ".",
              trimmed != ".."
        else { return ".texo" }
        return trimmed
    }

    public static func bundleDefaultHomeName(_ bundle: Bundle = .main) -> String {
        normalizeHomeName(bundle.object(forInfoDictionaryKey: "TexoDefaultHomeName") as? String)
    }

    public static func root(
        texoHome: String? = nil,
        home: String? = nil,
        defaultHomeName: String? = nil
    ) -> String {
        if let texoHome, !texoHome.isEmpty { return texoHome }
        let leaf = normalizeHomeName(defaultHomeName)
        let home = home ?? "/tmp"
        return home.isEmpty ? "/tmp/\(leaf)" : "\(home)/\(leaf)"
    }

    public static func root() -> String {
        root(
            texoHome: ProcessInfo.processInfo.environment["TEXO_HOME"],
            home: ProcessInfo.processInfo.environment["HOME"],
            defaultHomeName: bundleDefaultHomeName()
        )
    }

    /// Run the shared Rust migration before constructing writable Models.
    public static func prepareDataRoot() throws {
        struct Result: Decodable { var backup: String? }
        _ = try LayoutKernel.call("prepare_data_root", [:], as: Result.self)
    }

    ///
    ///
    ///
    public static func misplacedRootComplaint() -> String? {
        misplacedRootComplaint(
            requiresExplicitHome: Bundle.main
                .object(forInfoDictionaryKey: "TexoRequiresExplicitHome") as? Bool == true,
            environment: ProcessInfo.processInfo.environment
        )
    }

    public static func misplacedRootComplaint(
        requiresExplicitHome: Bool,
        environment: [String: String]
    ) -> String? {
        guard requiresExplicitHome else { return nil }
        if let home = environment["TEXO_HOME"], !home.isEmpty { return nil }
        return """
            这是开发版，但它没拿到 TEXO_HOME —— 再跑下去会连上**正式版**的 broker，\
            侧边栏里是正式版的会话，布局也会被这份进程改写。

            八成是从 Spotlight / Dock / `open` 启动的：那条路不传环境变量。\
            请先 export TEXO_HOME，再直接运行可执行文件。
            """
    }

    public static func runDir() -> String { "\(root())/run" }
    public static func brokerSocket() -> String { "\(runDir())/broker.sock" }
    public static func logDir() -> String { "\(root())/log" }

    public static func check(socketPath: String) -> String? {
        let bytes = socketPath.utf8.count
        guard bytes >= sunPathMax else { return nil }
        return "socket 路径 \(bytes) 字节，超过 sun_path 上限 \(sunPathMax)：\(socketPath)"
    }
}
