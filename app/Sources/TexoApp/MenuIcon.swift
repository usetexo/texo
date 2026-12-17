import AppKit
import SwiftUI
import TexoCore

///
@MainActor
enum InstalledAppIcon {
    private static var cache: [String: NSImage?] = [:]

    static func image(_ bundleIdentifier: String) -> NSImage? {
        if let cached = cache[bundleIdentifier] { return cached }
        let icon = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
            .map { NSWorkspace.shared.icon(forFile: $0.path) }
        cache[bundleIdentifier] = icon
        return icon
    }
}

enum MenuIcon: Hashable {
    ///
    case agent(Agent, inApp: Bool)
    case symbol(String)
    case utility(Utility)

    enum Agent: String, CaseIterable {
        case ctxAgent = "texo-agent"
        case claude, codex, opencode, deepseek, kimi, grok, antigravity, minimax
    }

    static func session(program: String, kind: SessionKind) -> MenuIcon? {
        guard let agent = Agent(rawValue: program) else { return nil }
        switch kind {
        case .terminal:
            return .agent(agent, inApp: false)
        case let .agentStream(command, _, _, _):
            let interactive = agent == .claude && command.contains("claude-tmux-app")
            return .agent(agent, inApp: !interactive)
        default:
            return nil
        }
    }

    var isAgentTUI: Bool {
        if case .agent(_, inApp: false) = self { return true }
        return false
    }

    static let folder = MenuIcon.utility(.folder)
    static let textFile = MenuIcon.utility(.textFile)
    static let group = MenuIcon.utility(.group)
    static let shell = MenuIcon.utility(.terminal)
    static let web = MenuIcon.utility(.web)
    static let remote = MenuIcon.utility(.server)

    enum Utility: Hashable {
        case terminal, web, server, folder, textFile, group
    }

    private static let canvas: CGFloat = 16

    @MainActor
    private static var cache: [MenuIcon: NSImage] = [:]

    @MainActor
    private static var terminalCache: [MenuIcon: (base: NSImage, image: NSImage)] = [:]

    /// Menu and tab images must fit inside 16 points. Sidebar rows have room to
    /// hang the same badge outside the logo, so they draw it after the base image.
    @MainActor
    var image: NSImage? {
        guard let base = baseImage else { return nil }
        guard isAgentTUI else { return base }
        if let hit = Self.terminalCache[self], hit.base === base { return hit.image }
        let image = NSImage(size: NSSize(width: Self.canvas, height: Self.canvas), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let icon = CGRect(x: rect.minX, y: rect.minY, width: rect.width - 3, height: rect.height - 3)
            base.draw(in: icon, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                      hints: [.interpolation: NSImageInterpolation.high.rawValue])
            drawTerminalBadge(at: CGPoint(x: rect.maxX - 9.5, y: rect.maxY - 7.5),
                              backdrop: SidebarInk.sidebar, context: ctx)
            return true
        }
        image.cacheMode = .never
        image.isTemplate = false
        Self.terminalCache[self] = (base, image)
        return image
    }

    ///
    ///
    @MainActor
    private func drawTerminalBadge(at origin: CGPoint, backdrop: NSColor, context ctx: CGContext) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: origin.x, y: origin.y)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for (color, width) in [(backdrop, 4.5), (SidebarInk.text, 1.5)] as [(NSColor, CGFloat)] {
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(width)
            ctx.move(to: CGPoint(x: 1.75, y: 1.5))
            ctx.addLine(to: CGPoint(x: 4.25, y: 4))
            ctx.addLine(to: CGPoint(x: 1.75, y: 6.5))
            ctx.move(to: CGPoint(x: 5.75, y: 6.75))
            ctx.addLine(to: CGPoint(x: 8.75, y: 6.75))
            ctx.strokePath()
        }
    }

    @MainActor
    func drawSidebarIcon(in rect: CGRect, backdrop: NSColor, context ctx: CGContext) {
        baseImage?.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                        hints: [.interpolation: NSImageInterpolation.high.rawValue])
        guard isAgentTUI else { return }
        drawTerminalBadge(at: CGPoint(x: rect.maxX - 5.5, y: rect.maxY - 5), backdrop: backdrop, context: ctx)
    }

    /// Legacy sidebar rows use the same drawing code, with one point around the stroke.
    @MainActor
    func sidebarBadge(backdrop: NSColor) -> NSImage {
        let badge = NSImage(size: NSSize(width: 12, height: 10), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            drawTerminalBadge(at: CGPoint(x: rect.maxX - 10.5, y: rect.maxY - 9), backdrop: backdrop, context: ctx)
            return true
        }
        badge.cacheMode = .never
        return badge
    }

    @MainActor
    var baseImage: NSImage? {
        if case let .agent(agent, _) = self, agent != .ctxAgent,
           bundleIdentifier.flatMap({ InstalledAppIcon.image($0) }) == nil {
            let store = AgentIconStore.shared
            store.start()
            if let image = store.images[agent] { return image }
        }
        if let hit = Self.cache[self] { return hit }
        guard let made = render() else { return nil }
        Self.cache[self] = made
        return made
    }

    /// Resolve the brand independently of the launch mode. The macOS identifier
    /// com.openai.codex can resolve to ChatGPT.app, so use the verified Codex artwork.
    private var bundleIdentifier: String? {
        guard case let .agent(agent, _) = self else { return nil }
        switch agent {
        case .claude: return "com.anthropic.claudefordesktop"
        case .opencode: return "ai.opencode.desktop"
        case .ctxAgent, .codex, .deepseek, .kimi, .grok, .antigravity, .minimax: return nil
        }
    }

    ///
    private var fallbackSymbol: String? {
        switch self {
        case .agent(.ctxAgent, _): "bubble.left.and.bubble.right"
        case let .symbol(name): name
        default: nil
        }
    }

    @MainActor
    private func render() -> NSImage? {
        if case .agent(.ctxAgent, _) = self,
           Bundle.main.bundleIdentifier != nil,
           let copy = NSApp.applicationIconImage?.copy() as? NSImage {
            copy.size = NSSize(width: Self.canvas, height: Self.canvas)
            copy.isTemplate = false
            return copy
        }
        if let bundleIdentifier, let installed = InstalledAppIcon.image(bundleIdentifier) {
            guard let copy = installed.copy() as? NSImage else { return nil }
            copy.size = NSSize(width: Self.canvas, height: Self.canvas)
            copy.isTemplate = false
            return copy
        }
        if case let .agent(agent, inApp) = self, let letters = AgentMonogram.letters(agent) {
            let image = NSImage(size: NSSize(width: Self.canvas, height: Self.canvas), flipped: true) { rect in
                guard let context = NSGraphicsContext.current?.cgContext else { return false }
                AgentMonogram.draw(letters, filled: inApp, in: rect, context: context)
                return true
            }
            image.cacheMode = .never
            return image
        }
        if let fallbackSymbol {
            let image = NSImage(systemSymbolName: fallbackSymbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: MacType.list, weight: .medium))
            image?.isTemplate = true
            return image
        }
        let renderer = ImageRenderer(content: markView)
        renderer.scale = 4
        guard let cgImage = renderer.cgImage else { return nil }
        let image = NSImage(
            cgImage: cgImage, size: NSSize(width: Self.canvas, height: Self.canvas)
        )
        image.isTemplate = false
        return image
    }

    @MainActor @ViewBuilder
    private var markView: some View {
        Group {
            switch self {
            case let .utility(utility):
                WorkspaceUtilityIcon(utility: utility)
            case .agent, .symbol: EmptyView()
            }
        }
        .frame(width: Self.canvas, height: Self.canvas)
    }
}

struct WorkspaceUtilityIcon: View {
    let utility: MenuIcon.Utility
    var groupOpen = true

    var body: some View {
        Group {
            switch utility {
            case .group:
                GroupMark(size: 16, open: groupOpen)
            case .folder:
                FolderMark(size: 16, open: false)
            case .textFile:
                Image(systemName: "doc.text")
                    .font(.system(size: MacType.list, weight: .medium))
                    .foregroundStyle(AppTheme.mutedText)
            case .terminal:
                Image(systemName: "terminal")
                    .font(.system(size: MacType.list, weight: .medium))
                    .foregroundStyle(AppTheme.mutedText)
            case .web:
                WebIcon.image(size: 16)
                    .foregroundStyle(AppTheme.accentSoft)
            case .server:
                Image(systemName: "server.rack")
                    .font(.system(size: MacType.list, weight: .medium))
                    .foregroundStyle(AppTheme.mutedText)
            }
        }
        .frame(width: 16, height: 16)
    }
}
