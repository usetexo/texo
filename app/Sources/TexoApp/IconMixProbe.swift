import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=iconmix app/.build/debug/Context
/// ```
///
///
///
///
enum IconMixProbe {
    enum Variant { case none, bar }

    private struct Row: View {
        let title: String
        let program: String
        let kind: SessionKind
        let favicon: FaviconStore.Icon?
        let variant: Variant

        private var isAgent: Bool {
            program == "claude" || program == "codex" || program == "deepseek"
        }
        private var brand: Color { AppTheme.text }

        var state: RowState = .plain
        enum RowState { case plain, selected, hovering }

        var body: some View {
            HStack(spacing: 8) {
                SessionIcon(program: program, kind: kind, favicon: favicon)
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(AppTheme.text.opacity(0.82))
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 7)
            .frame(width: 230, height: 31, alignment: .leading)
            .background {
                switch state {
                case .plain: Color.clear
                case .selected: RoundedRectangle(cornerRadius: 7).fill(AppTheme.surfaceSelected)
                case .hovering: RoundedRectangle(cornerRadius: 7).fill(AppTheme.surfaceHover)
                }
            }
            .overlay(alignment: .leading) {
                if case .bar = variant, isAgent {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(brand)
                        .frame(width: 2, height: 16)
                        .padding(.leading, 2)
                }
            }
        }
    }

    @MainActor
    private static func realFavicon(_ host: String) -> FaviconStore.Icon? {
        let path = (NSHomeDirectory() as NSString)
            .appendingPathComponent(".texo/favicons/\(host).png")
        guard let image = NSImage(contentsOfFile: path) else { return nil }
        image.size = NSSize(width: 16, height: 16)
        return FaviconStore.Icon(image: image, isFilledSquare: true)
    }

    @MainActor
    static func run() -> Bool {
        let rows: [(String, String, SessionKind, String?)] = [
            ("demo数据分析", "claude", .terminal(command: [], cwd: "", env: [], login: false), nil),
            ("Docs - Home", "", .web(url: "", profile: nil), "docs.example.com"),
            ("部署新版本staging", "codex", .terminal(command: [], cwd: "", env: [], login: false), nil),
            ("整理今日热门AI新闻", "codex", .agentStream(command: ["/Applications/Texo.app/Contents/MacOS/texo", "codex-app"], cwd: "", env: [], login: true), nil),
            ("帮我看播放列表", "texo-agent", .agentStream(command: ["/Applications/Texo.app/Contents/MacOS/texo-agent", "--stdio"], cwd: "", env: [], login: true), nil),
            ("整理会议纪要", "claude", .agentStream(command: ["/Applications/Texo.app/Contents/MacOS/texo", "claude-app"], cwd: "", env: [], login: true), nil),
            ("百度统计", "", .web(url: "", profile: nil), "baike.baidu.com"),
            ("阿里云-RAM用户登录", "", .web(url: "", profile: nil), "account.aliyun.com"),
            ("修复标题同步", "codex", .terminal(command: [], cwd: "", env: [], login: false), nil),
            ("zsh", "zsh", .terminal(command: [], cwd: "", env: [], login: false), nil),
            ("查游戏数据", "claude", .terminal(command: [], cwd: "", env: [], login: false), nil),
            ("ChatGPT 文档", "", .web(url: "", profile: nil), "learn.chatgpt.com"),
            ("整理今日的热门新闻", "deepseek", .agentStream(command: ["/Applications/Texo.app/Contents/MacOS/texo", "deepseek-app"], cwd: "", env: [], login: true), nil),
        ]
        let variants: [(String, Variant)] = [
            ("现状（裸标记）", .none),
            ("竖条：普通行", .bar),
            ("竖条：选中 / hover 态", .bar),
        ]
        func state(_ column: Int, _ index: Int) -> Row.RowState {
            guard column == 2 else { return .plain }
            return index % 3 == 0 ? .selected : (index % 3 == 1 ? .hovering : .plain)
        }

        let view = HStack(alignment: .top, spacing: 0) {
            ForEach(Array(variants.enumerated()), id: \.offset) { column, variant in
                VStack(alignment: .leading, spacing: 0) {
                    Text(variant.0)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AppTheme.mutedText)
                        .padding(.horizontal, 7)
                        .padding(.bottom, 8)
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        Row(
                            title: row.0, program: row.1, kind: row.2,
                            favicon: row.3.flatMap(realFavicon), variant: variant.1,
                            state: state(column, index)
                        )
                    }
                }
                .padding(.vertical, 14)
                .background(AppTheme.sidebar)
            }
        }

        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 230 * 3, height: 31 * 9 + 50)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.4))

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            print("✗ 画不出来")
            return false
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            print("✗ 编不出 PNG")
            return false
        }
        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-iconmix.png"
        try? data.write(to: URL(fileURLWithPath: path))
        print("✓ 三列并排画在 \(path)")
        return true
    }
}
