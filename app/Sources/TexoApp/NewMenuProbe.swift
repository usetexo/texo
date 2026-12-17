import AppKit
import TexoCore
import Foundation
import SwiftUI

/// `TEXO_PROBE=newmenu app/.build/debug/Context`
enum NewMenuProbe {
    typealias Program = WorkspaceModel.NewSessionProgram
    @MainActor static let iconPairs: [(Program, Program)] = Program.defaultAgentOrder.compactMap { panel in
        panel.tuiPartner.map { (panel, $0) }
    }

    @MainActor
    static func iconSession(_ entry: Program) throws -> Session {
        let fields: [String: Any] = [
            "id": entry.rawValue, "title": entry.label, "state": "idle", "liveness": "restorable",
            "created_at": 0, "kind": entry.streamsEvents ? "agent_stream" : "terminal",
            "cwd": "/tmp", "command": entry.command(),
        ]
        return try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ pass: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            let tail = detail()
            print(pass ? "✓ \(what)" : "✗ \(what)" + (tail.isEmpty ? "" : " —— \(tail)"))
            if !pass { ok = false }
        }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }
        ok = AgentPaneProbe.ctxAgentCheck() && ok


        let all = WorkspaceModel.NewSessionProgram.allCases
        let selectableAgents = WorkspaceModel.NewSessionProgram.agents()
        check(selectableAgents.count == 18, "texo agent、Claude、Codex、OpenCode 及面板、DeepSeek 等都能挑", "\(selectableAgents.count)")
        check(!selectableAgents.contains(.shell), "裸终端不在里面 —— 它不会搜也不会跑命令")
        check(
            selectableAgents.allSatisfy { !$0.command().isEmpty && $0.needsLoginShell },
            "所有 agent 都要走登录 shell，否则 app 那份 launchd PATH 里根本没有它们"
        )
        check(
            selectableAgents.map(\.rawValue) == ["ctxAgent", "claudePanel", "claudeInteractive", "codex", "codexPanel", "opencode", "opencodePanel", "deepseek", "kimi", "grokPanel", "antigravity", "antigravityPanel", "ctxAgentTui", "kimiTui", "grokTui", "deepseekTui", "minimaxTui", "minimax"],
            "共用的 Agent 清单保留顺序与完整入口",
            selectableAgents.map(\.rawValue).joined(separator: ",")
        )
        let menuGroups = WorkspaceModel.NewSessionProgram.menuGroups()
        let grouped = menuGroups.flatMap { $0 }
        check(Set(grouped) == Set(all) && grouped.count == all.count, "每个新建入口恰好出现一次")
        check(menuGroups[0].filter(\.isClaude) == [.claudePanel] && menuGroups[1].filter(\.isClaude) == [.claudeInteractive],
              "Claude 界面版和终端版分别在 Agent 和 Agent TUI")
        check(grouped.filter(\.isClaude).map(\.label) == ["Claude", "Claude TUI"], "独立入口名称可区分")
        check(OnboardingCard.program(for: "claude") == .claudePanel, "首次引导使用 Claude 界面版")
        check(WelcomeView.quickStarts.contains(.program(.claudePanel))
              && WelcomeView.quickStarts.contains(.program(.claudeInteractive)), "首页提供两种 Claude 入口")
        let ctxAgent = WorkspaceModel.NewSessionProgram.ctxAgent
        check(ctxAgent.command().count == 2
              && (ctxAgent.command().first! as NSString).lastPathComponent == "texo-agent"
              && ctxAgent.command().last == "--stdio"
              && ctxAgent.command(prompt: "hello") == ctxAgent.command() + ["--prompt", "hello"]
              && ctxAgent.streamsEvents && ctxAgent.needsLoginShell,
              "texo agent 启动独立事件流程序，提示词与配置各走自己的入口")

        let antigravity = WorkspaceModel.NewSessionProgram.antigravityPanel
        check(antigravity.command().last == "antigravity-app" && antigravity.streamsEvents
              && antigravity.needsLoginShell && !antigravity.hostedInTmux,
              "Antigravity 面板使用 ACP 事件流")
        check(WorkspaceModel.NewSessionProgram.antigravity.command(prompt: "hello") == ["agy", "--prompt-interactive", "hello"],
              "Antigravity TUI 使用交互提示词参数")
        let kimi = WorkspaceModel.NewSessionProgram.kimi
        check(kimi.command().last == "kimi-app"
              && kimi.command(prompt: "hello").suffix(2) == ["kimi-app", "hello"]
              && kimi.streamsEvents && kimi.needsLoginShell,
              "Kimi Code 使用独立 ACP 面板并保留初始提示词")

        let grok = WorkspaceModel.NewSessionProgram.grokPanel
        check(grok.command().last == "grok-app" && grok.streamsEvents
              && all.contains(.grokTui),
              "Grok 有面板和 TUI 入口")
        for (program, backend) in [(WorkspaceModel.NewSessionProgram.kimiTui, "kimi-tui"), (.grokTui, "grok-tui"), (.deepseekTui, "deepseek-tui"), (.minimaxTui, "minimax-tui")] {
            check(!program.streamsEvents && program.command(prompt: "-hello").suffix(3) == [backend, "--", "-hello"],
                  "\(program.label) 通过终端启动并按原文传入首条消息")
        }

        let claude = Program.claudeInteractive
        check(claude.command() == ["claude"] && claude.command(prompt: "hello") == ["claude", "hello"]
              && !claude.streamsEvents && !claude.hostedInTmux && claude.needsLoginShell,
              "Claude TUI 直接在终端运行 claude 并保留提示词")
        let panel = Program.claudePanel
        check(panel.command().last == "claude-app"
              && panel.command(prompt: "hello").suffix(2) == ["claude-app", "hello"]
              && panel.streamsEvents && !panel.hostedInTmux && panel.needsLoginShell,
              "Claude 界面版保留提示词并走事件流")
        let legacy = Data(#"{"claudeAgentsEnabled":false,"claudeLaunchMode":"tmux","claudeBackend":"raw_terminal"}"#.utf8)
        do { try legacy.write(to: home.appendingPathComponent("settings.json"), options: .atomic) }
        catch { check(false, "写入隔离的旧设置样本", error.localizedDescription); return false }
        let model = WorkspaceModel()
        defer { model.omnibar.dismiss(); model.stop() }
        var layout = SidebarLayout()
        let folder = layout.addFolder(name: "甲")
        layout.setCwd("/tmp/menu-project", for: folder)
        model.layout = layout
        let window = model.activeWindow

        func creationMenu(folder: String?) -> NSMenu {
            let menu = SnapshotMenu(of: SidebarNativeMenus.creationMenu(
                model: model, folder: folder, window: window))
            menu.update()
            ProbeSupport.settle(0.1)
            return menu
        }
        let native = creationMenu(folder: folder)
        let expectedTitles = BuildEdition.current == .internal
            ? [L10n.tr("New…"), L10n.tr("New Dispatch Task…")] : [L10n.tr("New…")]
        check(native.items.map(\.title) == expectedTitles && native.items.first?.submenu == nil,
              "分组新建菜单只在开发版显示派单任务",
              "\(native.items.map(\.title))")
        check(native.items.first?.image != nil, "新建入口保留加号图标")
        check(native.items.allSatisfy { $0.image != nil },
              "新建菜单保留区分新建类型的图标")
        native.performActionForItem(at: 0)
        check(model.omnibar.window == nil, "菜单动作退出后再展示面板")
        ProbeSupport.settle(0.3)
        let groups = model.omnibar.current?.creationGroups ?? []
        check(groups.first { $0.title == "Agent" }?.choices.contains(.program(.minimax)) == true
              && groups.first { $0.title == "Agent TUI" }?.choices.contains(.program(.minimaxTui)) == true
              && WorkspaceModel.NewSessionProgram.minimax.command(prompt: "-hello").suffix(3) == ["minimax-app", "--", "-hello"]
              && WorkspaceModel.NewSessionProgram.minimax.streamsEvents,
              "新建面板分别提供 MiniMax Code 原生对话和官方 TUI，首条提示词按原文传递")
        check(model.omnibar.current?.creation == .program(.claudePanel)
              && model.omnibar.current?.folder == folder
              && model.omnibar.current?.directory == "/tmp/menu-project",
              "分组右键打开与加号相同的面板，继承分组和目录")
        check(model.sessions.isEmpty, "打开面板尚未创建会话")
        check(groups.first { $0.title == "Agent" }?.choices.contains(.program(.claudePanel)) == true
              && groups.first { $0.title == "Agent TUI" }?.choices.contains(.program(.claudeInteractive)) == true,
              "旧原始终端偏好不影响新建面板的两个 Claude 入口")
        model.omnibar.dismiss()
        let rootMenu = creationMenu(folder: nil)
        rootMenu.performActionForItem(at: 0)
        ProbeSupport.settle(0.3)
        check(model.omnibar.current != nil && model.omnibar.current?.folder == nil,
              "空白处右键新建落到临时内容")
        model.omnibar.dismiss()


        func inkRatio(_ image: NSImage) -> Double {
            let side = 32
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ) else { return 0 }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
            NSGraphicsContext.restoreGraphicsState()
            var lit = 0
            for x in 0..<side {
                for y in 0..<side where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 {
                    lit += 1
                }
            }
            return Double(lit) / Double(side * side)
        }

        let cases: [(String, MenuIcon)] = [
            ("texo agent", .agent(.ctxAgent, inApp: true)),
            ("Claude TUI", WorkspaceModel.NewSessionProgram.claudeInteractive.icon),
            ("Claude", WorkspaceModel.NewSessionProgram.claudePanel.icon),
            ("Codex", .agent(.codex, inApp: true)),
            ("Codex TUI", .agent(.codex, inApp: false)),
            ("OpenCode", .agent(.opencode, inApp: true)),
            ("OpenCode TUI", .agent(.opencode, inApp: false)),
            ("DeepSeek", .agent(.deepseek, inApp: true)),
            ("Kimi Code", .agent(.kimi, inApp: true)),
            ("Grok Build", .agent(.grok, inApp: true)),
            ("Antigravity", .agent(.antigravity, inApp: true)),
            ("MiniMax Code", .agent(.minimax, inApp: true)),
            ("终端", .shell), ("网页", .web), ("远端", .remote),
            ("打开文件夹", .folder), ("打开文本或 Markdown 文件", .textFile), ("分组", .group),
        ]
        for (name, icon) in cases {
            guard let image = icon.image else {
                check(false, "\(name) 有图标", "拿到 nil")
                continue
            }
            let ratio = inkRatio(image)
            check(ratio > 0.02, "\(name) 的图标真画出来了", "不透明像素 \(Int(ratio * 100))%")
        }

        for (name, icon) in [("终端", MenuIcon.shell), ("网页", .web), ("服务器", .remote),
                             ("文件夹", .folder), ("文本或 Markdown 文件", .textFile), ("分组", .group)] {
            check(icon.image?.isTemplate == false, "\(name) 保留自身颜色，不被菜单染色")
            check(icon.image.map(inkRatio) ?? 1 < 0.7, "\(name) 图标保持透明留白，没有大块底板")
        }

        if Bundle.main.bundleIdentifier == nil {
            print("· texo agent 那枚在真 app 里是 texo 自己的图标；这里没有 bundle，"
                + "画的是退路那枚 SF Symbol —— 这一枚只有装起来才看得到")
        }

        let store = AgentIconStore.shared
        store.start()
        check(ProbeSupport.waitFor(timeout: 16) { store.finished }, "图标加载结束")
        let expectIcons = ProcessInfo.processInfo.environment["TEXO_PROBE_ICON_CACHE"] != nil
        var silhouettes = Set<Data>()
        for agent in MenuIcon.Agent.allCases where agent != .ctxAgent {
            guard let glyph = AgentGlyph.glyph(for: agent) else {
                check(false, "缺少图标来源 " + agent.rawValue)
                continue
            }
            check(glyph.light.decode(Data("invalid".utf8)) == nil, glyph.name + " 拒绝未校验的图标")
            let icon = MenuIcon.agent(agent, inApp: false).image
            let ratio = icon.map(inkRatio) ?? 0
            check(ratio > 0.04 && ratio < 0.9, glyph.name + " 图标可见且有留白")
            if let pixels = icon?.tiffRepresentation { silhouettes.insert(pixels) }
        }
        check(store.images.count == (expectIcons ? 8 : 0), "品牌图标加载数量", String(store.images.count))
        check(silhouettes.count == 8, "八个 Agent 的图标都不同")
        let agents: [(String, MenuIcon.Agent, String)] = [
            ("Claude", .claude, "com.anthropic.claudefordesktop"),
            ("OpenCode", .opencode, "ai.opencode.desktop"),
        ]
        for (name, agent, bundle) in agents {
            guard InstalledAppIcon.image(bundle) != nil else {
                print("· \(name) 那个 app 没装在这台机器上，跳过后两条")
                continue
            }
            let inApp = MenuIcon.agent(agent, inApp: true)
            let ratio = inApp.image.map(inkRatio) ?? 0
            check(
                ratio > 0.6, "\(name) 界面版画的是它自己 app 的图标",
                "不透明像素只有 \(Int(ratio * 100))%，可能未显示已安装应用图标"
            )
            let cli = MenuIcon.agent(agent, inApp: false)
            check(
                inApp.image?.tiffRepresentation != cli.image?.tiffRepresentation,
                "\(name) 的界面版和终端版是两枚不同的图标"
            )
        }

        func sessionImage(_ program: String, _ kind: SessionKind) -> NSImage? {
            let renderer = ImageRenderer(content: SessionIcon(program: program, kind: kind, favicon: nil))
            renderer.scale = 4
            return renderer.nsImage
        }
        func nativeIcon(_ session: Session) -> Data? {
            NSImage(size: NSSize(width: 21, height: 20), flipped: true) { _ in
                guard let context = NSGraphicsContext.current?.cgContext else { return false }
                let icon = CGRect(x: 0, y: 0, width: 16, height: 16)
                SidebarGlyphs.drawSessionIcon(session, favicon: nil, in: icon, context: context)
                return true
            }.tiffRepresentation
        }
        do {
            let shell = try iconSession(.shell)
            let shellPixels = nativeIcon(shell)
            let shellTab = sessionImage(shell.brandProgram, shell.kind)?.tiffRepresentation
            check(iconPairs.count == MenuIcon.Agent.allCases.count, "每个 Agent 都覆盖界面与终端入口")
            for (panel, tui) in iconPairs {
                let terminal = try iconSession(tui)
                let reference = try iconSession(panel)
                for (entry, session) in [(panel, reference), (tui, terminal)] {
                    check(MenuIcon.session(program: session.brandProgram, kind: session.kind) == entry.icon,
                          "\(entry.label) 的新建入口与会话使用同一图标")
                }
                check(!panel.icon.isAgentTUI && tui.icon.isAgentTUI, "仅 TUI 显示终端角标 · " + tui.label)
                if expectIcons {
                    check(panel.icon.baseImage?.tiffRepresentation == tui.icon.baseImage?.tiffRepresentation,
                          "面板和 TUI 共享同一品牌主图 · " + panel.label)
                    if panel == .codexPanel {
                        check(panel.icon.baseImage === store.images[.codex], "Codex 使用校验后的原图，不借用 ChatGPT 图标")
                    }
                }
                check(panel.icon.image?.tiffRepresentation != tui.icon.image?.tiffRepresentation,
                      "新建入口可区分同一 Agent 的两种模式 · " + panel.label)
                let pixels = nativeIcon(terminal)
                let filled = nativeIcon(reference)
                check(pixels != nil && filled != nil && pixels != filled && pixels != shellPixels && filled != shellPixels,
                      "\(tui.label) 的原生侧栏图标符合面板与终端区分规则")
                let tab = sessionImage(terminal.brandProgram, terminal.kind)?.tiffRepresentation
                let other = sessionImage(reference.brandProgram, reference.kind)?.tiffRepresentation
                check(tab != nil && other != nil && tab != other && tab != shellTab && other != shellTab,
                      "\(tui.label) 的标签页图标符合面板与终端区分规则")
            }
        } catch {
            check(false, "解码图标测试会话", error.localizedDescription)
        }
        for program in ["claude", "codex", "opencode"] {
            let panel = sessionImage(program, .agentStream(command: [], cwd: "/tmp", env: [], login: false))
            let terminal = sessionImage(program, .terminal(command: [], cwd: "/tmp", env: [], login: false))
            check(panel.map(inkRatio) ?? 0 > 0.02, "\(program) 对话 tab 图标可见")
            check(terminal.map(inkRatio) ?? 0 > 0.02, "\(program) TUI tab 图标可见")
            let agent: MenuIcon.Agent = program == "claude" ? .claude : (program == "codex" ? .codex : .opencode)
            if let bundle = agents.first(where: { $0.1 == agent })?.2, InstalledAppIcon.image(bundle) != nil {
                check(panel?.tiffRepresentation != terminal?.tiffRepresentation,
                      "\(program) 对话 tab 和 TUI tab 图标不同")
                let menuImage = MenuIcon.agent(agent, inApp: true).image
                check(abs((panel.map(inkRatio) ?? 0) - (menuImage.map(inkRatio) ?? 0)) < 0.1,
                      "\(program) 对话 tab 使用菜单里的 App 图标")
            }
        }

        let tabPreview = VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                SessionIcon(program: "texo-agent", kind: .agentStream(command: [], cwd: "", env: [], login: false), favicon: nil)
                Text("texo agent").frame(width: 90, alignment: .leading)
                if let icon = WorkspaceModel.NewSessionProgram.ctxAgent.icon.image { Image(nsImage: icon) }
                Text("texo agent 菜单")
            }
            HStack(spacing: 12) {
                SessionIcon(program: "claude", kind: .terminal(command: ["claude"], cwd: "", env: [], login: true), favicon: nil)
                Text("Claude TUI").frame(width: 90, alignment: .leading)
                if let icon = WorkspaceModel.NewSessionProgram.claudeInteractive.icon.image { Image(nsImage: icon) }
                Text("Claude TUI 菜单")
            }
            ForEach(["claude", "codex", "opencode"], id: \.self) { program in
                HStack(spacing: 12) {
                    SessionIcon(program: program, kind: .agentStream(command: [], cwd: "", env: [], login: false), favicon: nil)
                    Text(program).frame(width: 90, alignment: .leading)
                    SessionIcon(program: program, kind: .terminal(command: [], cwd: "", env: [], login: false), favicon: nil)
                    Text("\(program) TUI")
                }
            }
            Divider()
            HStack(spacing: 12) {
                WorkspaceUtilityIcon(utility: .group)
                Text("分组展开").frame(width: 90, alignment: .leading)
                WorkspaceUtilityIcon(utility: .group, groupOpen: false)
                Text("分组收起")
            }
            HStack(spacing: 12) {
                if let icon = MenuIcon.folder.image { Image(nsImage: icon) }
                Text("菜单文件夹").frame(width: 90, alignment: .leading)
                SessionIcon(program: "", kind: .file(path: "/tmp"), favicon: nil)
                Text("侧栏文件夹")
            }
        }.font(.system(size: 13)).foregroundStyle(.white).padding(16).background(AppTheme.canvas)
        let tabRenderer = ImageRenderer(content: tabPreview)
        tabRenderer.scale = 3
        if let tiff = tabRenderer.nsImage?.tiffRepresentation,
           let data = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: "/tmp/compact-tab-icons.png"))
        }


        let shot = shoot(menu: native)
        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-newmenu.png"
        if let shot {
            try? shot.write(to: URL(fileURLWithPath: path))
            print("✓ 菜单画在 \(path)")
        } else {
            check(false, "画得出菜单的样子")
        }

        let sheet = swatch(cases)
        let sheetPath = ProcessInfo.processInfo.environment["TEXO_SHOT_ICONS"]
            ?? "/tmp/texo-newmenu-icons.png"
        if let sheet {
            try? sheet.write(to: URL(fileURLWithPath: sheetPath))
            print("✓ 图标体检画在 \(sheetPath)")
        } else {
            check(false, "画得出图标体检")
        }

        return ok
    }

    ///
    @MainActor
    private static func tinted(_ image: NSImage) -> NSImage {
        guard image.isTemplate else { return image }
        return NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            NSColor(calibratedWhite: 1, alpha: 0.92).set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }

    ///
    @MainActor
    private static func shoot(menu: NSMenu) -> Data? {
        let width: CGFloat = 260
        let rowHeight: CGFloat = 24
        let separatorHeight: CGFloat = 11
        let padding: CGFloat = 6
        let height = menu.items.reduce(padding * 2) { total, item in
            total + (item.isSeparatorItem ? separatorHeight : rowHeight)
        }
        let size = NSSize(width: width, height: height)
        let image = NSImage(size: size, flipped: true) { _ in
            NSColor(AppTheme.canvas).setFill()
            NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 9, yRadius: 9).fill()
            var y = padding
            for item in menu.items {
                if item.isSeparatorItem {
                    NSColor(calibratedWhite: 1, alpha: 0.14).setFill()
                    NSRect(x: 11, y: y + separatorHeight / 2, width: width - 22, height: 1).fill()
                    y += separatorHeight
                    continue
                }
                if let image = item.image {
                    tinted(image).draw(in: NSRect(x: 13, y: y + 4, width: 16, height: 16))
                }
                item.title.draw(
                    at: NSPoint(x: 38, y: y + 4),
                    withAttributes: [
                        .font: NSFont.systemFont(ofSize: 13),
                        .foregroundColor: NSColor(calibratedWhite: 1, alpha: 0.92),
                    ]
                )
                if item.submenu != nil {
                    "›".draw(at: NSPoint(x: width - 24, y: y + 2), withAttributes: [
                        .font: NSFont.systemFont(ofSize: 16),
                        .foregroundColor: NSColor(calibratedWhite: 1, alpha: 0.7),
                    ])
                }
                y += rowHeight
            }
            return true
        }
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    ///
    @MainActor
    private static func swatch(_ cases: [(String, MenuIcon)]) -> Data? {
        let rowHeight: CGFloat = 72
        let width: CGFloat = 420
        let size = NSSize(width: width, height: rowHeight * CGFloat(cases.count) + 24)
        let image = NSImage(size: size, flipped: true) { _ in
            NSColor(calibratedWhite: 0.17, alpha: 1).setFill()
            NSRect(origin: .zero, size: size).fill()
            var y: CGFloat = 12
            for (name, icon) in cases {
                guard let image = icon.image else { continue }
                let big = tinted(image)
                big.draw(in: NSRect(x: 20, y: y + 4, width: 64, height: 64))
                tinted(image).draw(in: NSRect(x: 104, y: y + 28, width: 16, height: 16))
                name.draw(
                    at: NSPoint(x: 140, y: y + 22),
                    withAttributes: [
                        .font: NSFont.systemFont(ofSize: 15),
                        .foregroundColor: NSColor(calibratedWhite: 1, alpha: 0.92),
                    ]
                )
                let origin = image.isTemplate ? "SF Symbol（模板色）" : "彩色图"
                origin.draw(
                    at: NSPoint(x: 140, y: y + 42),
                    withAttributes: [
                        .font: NSFont.systemFont(ofSize: 11),
                        .foregroundColor: NSColor(calibratedWhite: 1, alpha: 0.38),
                    ]
                )
                y += rowHeight
            }
            return true
        }
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}
