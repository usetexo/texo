import AppKit
import CryptoKit
import ImageIO
import Observation

/// Verified local artwork for third-party agents (optional light/dark variants).
/// Strictly offline: never fetches icons over the network; missing icons fall
/// back to local monograms or system symbols in `MenuIcon`.
struct AgentGlyph: Sendable {
    let name: String
    let light: Asset
    let dark: Asset?

    private init(_ name: String, _ digest: String, _ darkDigest: String? = nil) {
        self.name = name
        light = Asset(digest: digest)
        dark = darkDigest.map { Asset(digest: $0) }
    }

    static func glyph(for agent: MenuIcon.Agent) -> AgentGlyph? {
        switch agent {
        case .ctxAgent: nil
        case .claude: AgentGlyph("Claude Code",
            "97b53fb85b3bf401ffeb8ee7c5ebad734ce9f6edc3038f242021c53bcc18e23d")
        case .codex: AgentGlyph("Codex",
            "fcea9ddbaafdca236a8380cef2ecd3342ecd9914a7b080873873cf45f415686d")
        case .opencode: AgentGlyph("OpenCode",
            "8dd736cfa2628863a6e008a134d2094da69727d7359caca5bd05fe322ab13905",
            "017ff9bc277303d042baa12017be114f876b045260603528f5a7beedfdd6c714")
        case .deepseek: AgentGlyph("DeepSeek",
            "f98596fd7802ca0c5290c498fec578fa823988646332ee36c43b7920dc4936eb")
        case .kimi: AgentGlyph("Kimi Code",
            "4e223a0e1f363d1caeddf21065e08d3f84f5a7acb199ec2463b6d8e45334f310",
            "fb460178c19cd28fc953fb446eb200b4050f4046eae3d84d1a15189eb50f717c")
        case .grok: AgentGlyph("Grok Build",
            "f10ec0b2322f9d65a973d3d48fcdc41270d8b123a5d36e2826dabf9dcefb0762",
            "dbd7bf8431752d3a1ad00f7b3b28df4ef5bd508cdb8583c3bd9f579936545fa0")
        case .antigravity: AgentGlyph("Antigravity",
            "ac20d11802a405491048957d68c84f7303ceaf682a95cf890263452ccdd97897")
        case .minimax: AgentGlyph("MiniMax Code",
            "9e596627348deb4030938a948243cc94e96cc1548d645ce4faf1de0e51b9043a")
        }
    }

    struct Asset: Sendable {
        let digest: String
        private static let maxBytes = 64 * 1024

        func decode(_ data: Data) -> CGImage? {
            guard data.count <= Self.maxBytes,
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest,
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            // Keep only the small, decoded bitmap. Avoid decoding a 640px PNG on each draw.
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 80,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }

        func load(from directory: URL) -> CGImage? {
            let file = directory.appendingPathComponent(digest)
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= Self.maxBytes,
                  let cached = try? Data(contentsOf: file) else { return nil }
            return decode(cached)
        }
    }

    struct Artwork: Sendable {
        let light: CGImage
        let dark: CGImage

        @MainActor
        func image(for agent: MenuIcon.Agent) -> NSImage {
            let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
                guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
                let appearance = NSAppearance.currentDrawing()
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ctx.saveGState()
                ctx.interpolationQuality = .high
                // Codex includes an edge-to-edge white tile. Match the installed app's optical size.
                let frame = agent == .codex ? rect.insetBy(dx: 1, dy: 1) : rect
                ctx.draw(isDark ? dark : light, in: frame)
                ctx.restoreGState()
                return true
            }
            image.cacheMode = .never
            image.isTemplate = false
            return image
        }
    }

    func load(from directory: URL) -> Artwork? {
        guard let primary = light.load(from: directory) else { return nil }
        if let dark {
            guard let alternate = dark.load(from: directory) else { return nil }
            return Artwork(light: primary, dark: alternate)
        }
        return Artwork(light: primary, dark: primary)
    }
}

/// Load verified local icons from disk once, strictly offline.
/// SwiftUI tabs observe the dictionary. AppKit rows only redraw when it changes.
@MainActor @Observable
final class AgentIconStore {
    static let shared = AgentIconStore()
    static let changed = Notification.Name("AgentIconStore.changed")
    private(set) var images: [MenuIcon.Agent: NSImage] = [:]
    private(set) var finished = false
    private var started = false

    static func localCacheDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        if environment["TEXO_PROBE"] != nil || environment["XCTestConfigurationFilePath"] != nil {
            guard let path = environment["TEXO_PROBE_ICON_CACHE"], !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path)
        }
        return URL.cachesDirectory
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "texo")
            .appendingPathComponent("agent-icons")
    }

    func start(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard !started else { return }
        started = true
        guard let directory = Self.localCacheDirectory(environment: environment),
              FileManager.default.fileExists(atPath: directory.path) else {
            finished = true
            return
        }
        Task {
            defer { finished = true }
            await loadLocal(from: directory)
        }
    }

    func loadLocal(from directory: URL) async {
        let loaded = await Task.detached(priority: .utility) {
            var results: [(MenuIcon.Agent, AgentGlyph.Artwork)] = []
            for agent in MenuIcon.Agent.allCases {
                guard let glyph = AgentGlyph.glyph(for: agent),
                      let artwork = glyph.load(from: directory) else { continue }
                results.append((agent, artwork))
            }
            return results
        }.value
        for (agent, artwork) in loaded {
            images[agent] = artwork.image(for: agent)
            NotificationCenter.default.post(name: Self.changed, object: agent.rawValue)
        }
    }
}
