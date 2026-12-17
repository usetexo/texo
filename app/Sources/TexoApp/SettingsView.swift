import AppKit
import TexoCore
import SwiftUI

///
enum SettingsPage: String, CaseIterable, Identifiable {
    case general, sessions, texoAgent, web, archive, profiles, passwords, sync, remotes, about

    var id: String { rawValue }

    private static let lastViewedKey = "settingsLastPage"
    @MainActor static var lastViewed: SettingsPage {
        get {
            guard ProcessInfo.processInfo.environment["TEXO_PROBE"] == nil,
                  let raw = UserDefaults.standard.string(forKey: lastViewedKey) else { return .general }
            return SettingsPage(rawValue: raw) ?? .general
        }
        set {
            guard ProcessInfo.processInfo.environment["TEXO_PROBE"] == nil else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: lastViewedKey)
        }
    }

    var title: String {
        switch self {
        case .general: "General"
        case .sessions: "Agent"
        case .texoAgent: "Texo Agent"
        case .web: "Web"
        case .archive: "Archive"
        case .profiles: "Web Profiles"
        case .passwords: "Passwords"
        case .sync: "Sync & Machines"
        case .remotes: "Remote Machines"
        case .about: "About"
        }
    }

    static let sidebarPages = sidebarPages(for: .current)

    static func sidebarPages(for edition: BuildEdition) -> [SettingsPage] {
        let pages: [SettingsPage] = [.general, .sessions, .texoAgent, .web, .sync, .archive, .about]
        return pages.filter { $0.host(for: edition) == $0 }
    }

    var host: SettingsPage { host(for: .current) }

    func host(for edition: BuildEdition) -> SettingsPage {
        switch self {
        case .profiles, .passwords: .web
        case .sync, .remotes: edition == .internal ? .sync : .general
        default: self
        }
    }

    var swatch: Color {
        switch self {
        case .general: AppTheme.settingsSwatchGeneral
        case .sessions: AppTheme.settingsSwatchAgent
        case .texoAgent: AppTheme.settingsSwatchTexoAgent
        case .web, .profiles, .passwords: AppTheme.settingsSwatchWeb
        case .sync, .remotes: AppTheme.settingsSwatchSync
        case .archive: AppTheme.settingsSwatchArchive
        case .about: AppTheme.settingsSwatchAbout
        }
    }

    var symbolName: String {
        switch self {
        case .general: "gearshape.fill"
        case .sessions: "cpu"
        case .texoAgent: "sparkles"
        case .web, .profiles, .passwords: "globe"
        case .sync, .remotes: "arrow.triangle.2.circlepath"
        case .archive: "archivebox.fill"
        case .about: "info.circle.fill"
        }
    }

    var keywords: [String] {
        switch self {
        case .general: ["通用", "外观", "主题", "浅色", "深色", "跟随系统", "语言", "中文", "english", "电源", "休眠", "睡眠", "锁屏", "sleep", "隔离", "worktree", "cow", "沙箱", "appearance", "theme", "light", "dark", "floating", "language", "power", "isolation"]
        case .sessions: ["claude", "oauth", "bedrock", "vertex", "本机鉴权", "codex", "opencode", "deepseek", "kimi", "grok", "antigravity", "agy", "minimax", "mcode", "命令行", "升级", "安装", "cli", "agent"]
        case .texoAgent: ["texo agent", "auto 审核", "auto review", "api key", "模型", "接口", "endpoint", "远端", "opencode", "kimi", "千帆", "review", "api", "model"]
        case .web: ["默认页面", "新标签页", "画中画", "视频", "内存", "回收", "web", "home", "picture", "idle", "profile", "password", "身份", "密码"]
        case .archive: ["归档", "存档", "archive", "恢复"]
        case .profiles: ["身份", "cookie", "账号", "隔离", "profile"]
        case .passwords: ["密码", "账号", "登录", "自动填充", "password"]
        case .sync: ["同步", "恢复卡", "主密码", "服务器", "登录", "注册", "标签页", "侧边栏", "远端", "机器", "core", "升级", "手机", "sync", "machine", "remote", "recovery", "network"]
        case .remotes: ["远端", "服务器", "core", "升级", "手机", "账号", "机器", "remote"]
        case .about: ["版本", "更新", "下载", "安装", "core", "构建", "sha", "统计", "隐私", "崩溃", "诊断", "doctor", "about", "version", "update", "diagnostics", "analytics"]
        }
    }

    func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return true }
        return title.lowercased().contains(q) || keywords.contains { $0.contains(q) || q.contains($0) }
    }
}

///
struct SettingsView: View {
    let model: WorkspaceModel
    var expandSync = false
    var page: SettingsPage? = nil

    init(model: WorkspaceModel, expandSync: Bool = false, page: SettingsPage? = nil) {
        self.model = model
        self.expandSync = expandSync
        self.page = page
    }

    var body: some View {
        SettingsRootRepresentable(model: model, expandSync: expandSync, page: page)
            .ignoresSafeArea(.container, edges: .top)
    }
}

private struct SettingsRootRepresentable: NSViewRepresentable {
    let model: WorkspaceModel
    var expandSync: Bool
    var page: SettingsPage?

    func makeNSView(context: Context) -> SettingsRootView {
        SettingsRootView(model: model, expandSync: expandSync, page: page)
    }

    func updateNSView(_ view: SettingsRootView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SettingsRootView, context: Context) -> CGSize? {
        let minimum = SettingsKit.Metrics.windowMinSize, ideal = SettingsKit.Metrics.windowDefaultSize
        return CGSize(width: max(minimum.width, proposal.width ?? ideal.width),
                      height: max(minimum.height, proposal.height ?? ideal.height))
    }
}


struct SettingsChoiceMenu<Value: Hashable>: View {
    struct Option: Identifiable {
        let value: Value
        let title: String
        var enabled = true
        var id: String { title }
    }

    @Binding var selection: Value
    let options: [Option]
    var width: CGFloat? = nil
    @State private var anchor = MenuAnchor()

    private var current: String { L10n.tr(options.first { $0.value == selection }?.title ?? "Select…") }

    var body: some View {
        Button {
            anchor.popUp(SnapshotMenu(of: menu()))
        } label: {
            HStack(spacing: 4) {
                Text(current).lineLimit(1).truncationMode(.middle)
                Text("▾").foregroundStyle(AppTheme.mutedText)
            }
            .font(.system(size: MacType.secondary))
            .foregroundStyle(AppTheme.text)
            .padding(.horizontal, DesignTokens.Space.treeIndent)
            .frame(width: width, height: 26)
            .overlay(Capsule().strokeBorder(AppTheme.hairline))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: width == nil, vertical: true)
        .background(MenuAnchorView(anchor: anchor))
        .accessibilityValue(current)
    }

    private func menu() -> NSMenu {
        let menu = TexoMenu.make()
        for option in options {
            menu.addActionItem(
                title: L10n.tr(option.title),
                checked: option.value == selection,
                enabled: option.enabled
            ) {
                selection = option.value
            }
        }
        return menu
    }
}

/// See [`WorkspaceModel.remoteRowSnapshots`].
///
struct RemoteRowSnapshot: Equatable {
    var remote: Remote
    var label: String
    var mismatch: String?
}

///
@MainActor
enum SettingsBodyCounter {
    static var page = 0
    static var remotes = 0
}
