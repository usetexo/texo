import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=diricon app/.build/debug/Context
/// ```
///
///
///
///
///
enum DirIconProbe {

    private struct DirIconStyle {
        let name: String
        let symbol: String
        let size: CGFloat
    }

    private static let sidebarStyles: [DirIconStyle] = [
        .init(name: "改之前：10pt 灰线框", symbol: "folder", size: 10),
        .init(name: "现在：和分组同一个 FolderMark", symbol: "folder.fill", size: 13),
    ]

    private struct SidebarRow: View {
        let title: String
        let program: String
        let kind: SessionKind
        let favicon: FaviconStore.Icon?
        let style: DirIconStyle
        var depth: Int = 0
        var indent: CGFloat = 13

        private var isDir: Bool { if case .file = kind { return true } else { return false } }

        var body: some View {
            HStack(spacing: 8) {
                Group {
                    if isDir, style.symbol == "folder" {
                        Image(systemName: "folder")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(AppTheme.mutedText)
                    } else {
                        SessionIcon(program: program, kind: kind, favicon: favicon)
                    }
                }
                .frame(width: 16, height: 16)

                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(AppTheme.text.opacity(0.82))
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 7)
            .padding(.leading, CGFloat(depth) * indent)
            .frame(width: 250, height: RowView.rowHeight, alignment: .leading)
        }
    }


    private struct GroupStyle {
        let name: String
        let symbol: String?
        let symbolSize: CGFloat
        let symbolColor: Color
        let chevronColor: Color
        let nameColor: Color
        let nameWeight: Font.Weight
        var nameSize: CGFloat = 11
        var indent: CGFloat = 13
    }

    private static let groupStyles: [GroupStyle] = [
        .init(
            name: "上一版：分组浅蓝 / 目录标签页主色", symbol: "folder.fill",
            symbolSize: 11, symbolColor: AppTheme.mutedText, chevronColor: AppTheme.mutedText,
            nameColor: AppTheme.text.opacity(0.90), nameWeight: .semibold, nameSize: 13
        ),
        .init(
            name: "现在：同一个文件夹，只分开合", symbol: "folder.fill", symbolSize: 11,
            symbolColor: AppTheme.mutedText, chevronColor: AppTheme.mutedText,
            nameColor: AppTheme.text.opacity(0.90), nameWeight: .semibold, nameSize: 13
        ),
    ]

    private struct GroupRow: View {
        let name: String
        let bound: String?
        let style: GroupStyle
        var renaming = false
        var collapsed = false
        var depth = 0

        var body: some View {
            HStack(spacing: 6) {
                if style.symbol == nil {
                    Image(systemName: "chevron.down")
                        .foregroundStyle(style.chevronColor)
                        .font(.system(size: 8, weight: .bold))
                        .frame(width: 10)
                }

                if style.symbol != nil {
                    GroupMark(size: 13, open: !collapsed)
                }

                if renaming {
                    Text(name)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .padding(.horizontal, 1)
                        .background(AppTheme.accent.opacity(0.55))
                } else {
                    Text(name)
                        .font(.system(size: style.nameSize, weight: style.nameWeight))
                        .foregroundStyle(style.nameColor)
                        .lineLimit(1)
                }

                if let bound {
                    Text(bound)
                        .font(.system(size: 9))
                        .foregroundStyle(AppTheme.faintText)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 7)
            .padding(.leading, CGFloat(depth) * style.indent)
            .frame(width: 250, height: RowView.rowHeight, alignment: .leading)
        }
    }


    private struct EntryStyle {
        let name: String
        let symbol: String
        let size: CGFloat
        var fileSymbol = "doc.text"
        var fileSize: CGFloat = 11
    }

    private static let entryStyles: [EntryStyle] = [
        .init(name: "改之前：两个都是 11pt 线框", symbol: "folder", size: 11),
        .init(
            name: "现在：都实心，目录 12 / 文件 12.5", symbol: "folder.fill", size: 12,
            fileSymbol: "doc.text.fill", fileSize: 12.5
        ),
    ]

    private struct EntryRowMock: View {
        let name: String
        let isDir: Bool
        let hidden: Bool
        let size: String
        let style: EntryStyle

        var body: some View {
            HStack(spacing: 8) {
                Group {
                    if isDir, style.symbol == "folder.fill" {
                        GroupMark(size: 13, open: false)
                    } else {
                        Image(systemName: isDir ? style.symbol : style.fileSymbol)
                            .font(.system(size: isDir ? style.size : style.fileSize))
                            .foregroundStyle(isDir ? AppTheme.accent : Color.secondary)
                    }
                }
                .frame(width: 14)

                Text(name)
                    .foregroundStyle(hidden ? Color.secondary : Color.primary)

                Spacer(minLength: 8)

                if !isDir {
                    Text(size).foregroundStyle(.tertiary).monospacedDigit()
                }
                Text("08-29 14:02")
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                    .frame(width: 82, alignment: .trailing)
            }
            .font(.system(size: 12))
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(width: 320, alignment: .leading)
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

    private static let term = SessionKind.terminal(command: [], cwd: "", env: [], login: false)

    @MainActor
    static func run() -> Bool {
        let sidebarRows: [(String, String, SessionKind, String?)] = [
            ("demo数据分析", "claude", term, nil),
            ("workspace", "", .file(path: ""), nil),
            ("Docs - Home", "", .web(url: "", profile: nil), "docs.example.com"),
            ("Deploy staging release", "codex", term, nil),
            ("texo", "", .file(path: ""), nil),
            ("阿里云-RAM用户登录", "", .web(url: "", profile: nil), "account.aliyun.com"),
            ("zsh", "zsh", term, nil),
            ("小红书", "", .file(path: ""), nil),
            ("ChatGPT 文档", "", .web(url: "", profile: nil), "learn.chatgpt.com"),
            ("整理今日的热门新闻", "deepseek", .agentStream(command: [], cwd: "", env: [], login: true), nil),
        ]

        func header(_ text: String) -> some View {
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AppTheme.mutedText)
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
        }

        func title(_ text: String) -> some View {
            Text(text)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(AppTheme.text)
                .padding(.horizontal, 10)
                .padding(.top, 14)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
        }

        let sizes: [CGFloat] = [13, 15, 16]
        let view = VStack(alignment: .leading, spacing: 0) {
            title("文件夹画多宽：和 favicon（16）、厂商标记（13–15）摆一起比")
            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(sizes.enumerated()), id: \.offset) { _, width in
                    VStack(alignment: .leading, spacing: 0) {
                        header("宽 \(Int(width)) 点")
                        ForEach(Array(sidebarRows.enumerated()), id: \.offset) { _, row in
                            HStack(spacing: 8) {
                                Group {
                                    if case .file = row.2 {
                                        FolderMark(size: width, open: false)
                                    } else {
                                        SessionIcon(
                                            program: row.1, kind: row.2,
                                            favicon: row.3.flatMap(realFavicon)
                                        )
                                    }
                                }
                                .frame(width: 16, height: 16)
                                Text(row.0)
                                    .font(.system(size: 13))
                                    .foregroundStyle(AppTheme.text.opacity(0.82))
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 7)
                            .frame(width: 250, height: RowView.rowHeight, alignment: .leading)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 10)
                    .background(AppTheme.sidebar)
                }
            }
        }
        .background(AppTheme.canvas)
        .preferredColorScheme(.dark)

        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 750, height: 300)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.5))

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            print("✗ 画不出来")
            return false
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            print("✗ 编不出 PNG")
            return false
        }
        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-diricon.png"
        try? data.write(to: URL(fileURLWithPath: path))
        print("✓ 三块面板各两列（改之前 / 现在）画在 \(path)（\(rep.pixelsWide)×\(rep.pixelsHigh)）")
        return true
    }
}

///
/// ```sh
/// TEXO_PROBE=groupmark app/.build/debug/Context
/// ```
///
///
enum GroupMarkProbe {
    @MainActor
    static func run() -> Bool {
        let view = VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text("摊开").frame(width: 170, alignment: .leading)
                Text("收起").frame(width: 170, alignment: .leading)
                Text("对照：真目录会话")
            }
            .font(.system(size: 10))
            .foregroundStyle(AppTheme.text.opacity(0.45))
            .padding(.horizontal, 7)
            .padding(.bottom, 8)

            row(background: nil)
            row(background: AppTheme.accent.opacity(0.22))
            row(background: AppTheme.text.opacity(0.08))

            Text("18 点（看形状细节，实际用的是 16）")
                .font(.system(size: 10))
                .foregroundStyle(AppTheme.text.opacity(0.45))
                .padding(.horizontal, 7)
                .padding(.top, 10)
                .padding(.bottom, 6)
            row(background: nil, size: 18)
        }
        .padding(.vertical, 12)
        .frame(width: 620, alignment: .leading)
        .background(AppTheme.sidebar)
        .preferredColorScheme(.dark)

        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 620, height: 220)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.5))

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            print("✗ 画不出来"); return false
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            print("✗ 编不出 PNG"); return false
        }
        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-groupmark.png"
        try? data.write(to: URL(fileURLWithPath: path))
        print("✓ GroupMark 开 / 合 × 三种行背景画在 \(path)（\(rep.pixelsWide)×\(rep.pixelsHigh)）")
        return true
    }

    @MainActor @ViewBuilder
    private static func row(background: Color?, size: CGFloat = 16) -> some View {
        HStack(spacing: 0) {
            cell(AnyView(GroupMark(size: size, open: true)), "版本日志")
                .frame(width: 170, alignment: .leading)
            cell(AnyView(GroupMark(size: size, open: false)), "慢查询优化")
                .frame(width: 170, alignment: .leading)
            cell(AnyView(FolderMark(size: size, open: false)), "workspace", bold: false)
        }
        .padding(.horizontal, 7)
        .frame(height: RowView.rowHeight + 6, alignment: .leading)
        .background(background)
    }

    @ViewBuilder
    private static func cell(_ mark: AnyView, _ name: String, bold: Bool = true) -> some View {
        HStack(spacing: 6) {
            mark.frame(width: 18, height: 18)
            Text(name)
                .font(.system(size: 13, weight: bold ? .semibold : .regular))
                .foregroundStyle(AppTheme.text.opacity(bold ? 0.90 : 0.82))
        }
    }
}
