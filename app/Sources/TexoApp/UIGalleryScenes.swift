import AppKit
import SwiftUI
import TexoCore

@MainActor
extension UIGallery {

    static func sidebarItems() -> [SidebarNativeItem] {
        [
            group("Texo Client", count: 5, priority: .high, status: .doing, tags: ["Client", "发布", "Backend"]),
            row(session("s1", "重构侧栏为纯 AppKit", "busy", tool: "claude"), depth: 1, changes: (4, 2)),
            row(session("s2", "Approve Access to Project Folder", "waiting", tool: "codex", why: "Approval Required"), depth: 1, bits: bits(attention: true)),
            row(session("s3", "修复 nginx 限流配置", tool: "codex"), depth: 1, selected: true),
            row(session("s4", "zsh", kind: .terminal), depth: 1),
            group("子分组", depth: 1, count: 1),
            row(session("s5", "发布 Android 候选", "busy", tool: "codex"), depth: 2, bits: bits(tags: ["发布"], status: .waiting)),
            group("SaaS 告警", collapsed: true, count: 3),
            group("NEXT", collapsed: true, count: 2, cwd: "/Users/demo/projects/next"),
            row(session("s6", "编译失败：Rust musl 链接", "exited", tool: "claude", code: 1),
                bits: bits(priority: .high, tags: ["Backend"])),
            row(session("s7", "整理设计文档", tool: "claude"), bits: bits(priority: .low, tags: ["设计", "Document"], status: .waiting)),
            row(session("s8", "SaaS 告警巡检", "scheduled", tool: "claude")),
            row(session("s9", "远端排查首屏缓慢", "busy", tool: "codex"), bits: bits(machine: "demo-agent", model: "gpt-6")),
            row(session("s10", "写回归测试", tool: "claude"), bits: bits(note: "下一步：补 down 脚本的回放")),
            row(session("s11", "派出 2 个子会话的重构", tool: "codex"), documents: 2),
            row(session("s12", "原机器断开的会话", tool: "claude"), bits: bits(interrupted: true)),
            row(session("s13", "右栏里开着的会话", tool: "codex"), pinned: true),
            row(session("s14", "迁移方案.md", kind: .fileAt("/Users/demo/迁移方案.md"))),
            row(session("s15", "Human Interface Guidelines",
                        kind: .webPage("https://developer.apple.com/design/human-interface-guidelines")),
                bits: bits(tags: ["Web"])),
        ]
    }

    static func groupEndItems() -> [SidebarNativeItem] {
        [
            group("Texo Client", count: 3),
            row(session("e1", "重构侧栏为纯 AppKit", "busy", tool: "claude"), depth: 1),
            row(session("e2", "修复 nginx 限流配置", tool: "codex"), depth: 1, selected: true),
            row(session("e3", "zsh", kind: .terminal), depth: 1),
            group("项目里的子分组", depth: 1, count: 1),
            row(session("e4", "发布 Android 候选", tool: "codex"), depth: 2),
            row(session("e5", "部署脚本回归", tool: "claude"), depth: 1),
            group("NEXT", count: 1, cwd: "/Users/demo/projects/next"),
            row(session("e6", "首屏缓慢排查", tool: "codex"), depth: 1),
            row(session("e7", "编译失败：Rust musl 链接", "exited", tool: "claude", code: 1)),
            row(session("e8", "整理设计文档", tool: "claude")),
            row(session("e9", "迁移方案.md", kind: .fileAt("/Users/demo/迁移方案.md"))),
        ]
    }

    static func treeItems(selected: String = "t5") -> [SidebarNativeItem] {
        typealias Guide = Tree.SessionGuide
        return [
            group("本周", count: 4),
            row(session("t1", "项目管理本周产品迭代规划", tool: "codex"), depth: 1, bits: bits(machine: "worker-a"),
                documents: 2, documentsExpanded: true, guides: [Guide(depth: 1, connection: .start)]),
            row(session("t2", "常规日志产品设计", tool: "codex"), depth: 2, selected: selected == "t2",
                bits: bits(note: "等 SDK 调整", machine: "worker-a"),
                documents: 3, changes: (11, 11), guides: [Guide(depth: 1, connection: .branch)]),
            row(session("t3", "指标与 Mono 存储收口", tool: "codex"), depth: 2, bits: bits(machine: "worker-a"),
                guides: [Guide(depth: 1, connection: .last)]),
            row(session("t4", "PROJ-792 Support exporting device metrics report"), depth: 1,
                bits: bits(model: "claude-opus-5-5"), documents: 1, documentsExpanded: true,
                guides: [Guide(depth: 1, connection: .start)]),
            row(session("t5", "PROJ-792 product spec [claude]"), depth: 2, selected: selected == "t5",
                bits: bits(model: "claude-opus-5-5"), guides: [Guide(depth: 1, connection: .last)]),
            row(session("t6", "PROJ-936 Device metrics dashboard"), depth: 1, bits: bits(model: "claude-opus-5-5")),
            row(session("t7", "worker-a 机器上的短标题", tool: "claude"), depth: 1, bits: bits(machine: "demo-agent", model: "gpt-6")),
        ]
    }

    static func deepTreeItems() -> [SidebarNativeItem] {
        typealias Guide = Tree.SessionGuide
        return [
            group("本周", count: 3),
            row(session("d1", "重构侧栏为纯 AppKit", "busy", tool: "claude"), depth: 1, documents: 2, documentsExpanded: true,
                guides: [Guide(depth: 1, connection: .start)]),
            row(session("d2", "拆出原生行视图", tool: "codex"), depth: 2, documents: 2, documentsExpanded: true,
                guides: [Guide(depth: 1, connection: .branch), Guide(depth: 2, connection: .start)]),
            row(session("d3", "行高与图标对齐", tool: "codex"), depth: 3,
                guides: [Guide(depth: 1, connection: .through), Guide(depth: 2, connection: .branch)]),
            row(session("d4", "分支线位置", tool: "claude"), depth: 3, selected: true,
                guides: [Guide(depth: 1, connection: .through), Guide(depth: 2, connection: .last)]),
            row(session("d5", "截图验收", tool: "codex"), depth: 2, bits: bits(note: "等出图"),
                guides: [Guide(depth: 1, connection: .last)]),
            row(session("d6", "补测试用例", tool: "claude"), depth: 1),
        ]
    }

    static func changeItems() -> [SidebarNativeItem] {
        [
            group("改动标记", count: 5),
            row(session("c1", "重构侧栏为纯 AppKit", "busy", tool: "claude"), depth: 1, changes: (4, 2)),
            row(session("c2", "接入额度卡片", tool: "codex"), depth: 1, changes: (4, 3), changesExpanded: true),
            changeRow(FileChange(path: "app/Sources/TexoApp/AnchoredCard.swift", status: .added, added: 157, removed: 0),
                      session: "c2", depth: 2),
            changeRow(FileChange(path: "app/Sources/TexoApp/NativeComposerPopovers.swift", status: .modified, added: 88, removed: 41),
                      session: "c2", depth: 2),
            changeRow(FileChange(path: "app/Sources/TexoApp/AppTheme.swift", status: .modified, added: 2, removed: 0),
                      session: "c2", depth: 2),
            changeRow(FileChange(path: "CHANGELOG.md", status: .committed, added: 6, removed: 0), session: "c2", depth: 2),
            row(session("c3", "修复 nginx 限流配置", tool: "codex"), depth: 1, changes: (3, 0)),
            row(session("c4", "只读调查：首屏缓慢", tool: "claude"), depth: 1),
            row(session("c5", "选中行上的标记", tool: "codex"), depth: 1, selected: true, changes: (2, 1)),
        ]
    }

    static func height(of item: SidebarNativeItem) -> CGFloat {
        switch item {
        case let .row(snapshot): SidebarNativeMetrics.height(for: snapshot)
        case .creation, .task: SidebarNativeMetrics.row
        case .footer: 40
        }
    }

    static func groupIndented(_ items: [SidebarNativeItem]) -> [SidebarNativeItem] {
        var folders: [Int] = []
        return items.map { item in
            guard case var .row(snapshot) = item else { return item }
            let row = snapshot.row
            while let last = folders.last, last >= row.depth { folders.removeLast() }
            if case .folder = row.node { folders.append(row.depth); return item }
            guard !folders.isEmpty, row.indent == row.depth else { return item }
            var moved = Tree.Row(node: row.node, depth: row.depth, indent: row.depth - 1,
                                 sessionAncestors: row.sessionAncestors, sessionGuides: row.sessionGuides)
            moved.memberCount = row.memberCount
            moved.attention = row.attention
            snapshot.row = moved
            return .row(snapshot)
        }
    }

    static func column(_ items: [SidebarNativeItem], width: CGFloat) -> (Column, [String: SidebarNativeRowView]) {
        let column = Column(frame: .zero)
        var rows: [String: SidebarNativeRowView] = [:]
        var y: CGFloat = 4
        for item in groupIndented(items) {
            let h = height(of: item)
            let view = SidebarNativeRowView(frame: NSRect(x: 0, y: y, width: width, height: h))
            column.addSubview(view)
            view.configure(item, extras: SidebarRowExtras())
            rows[item.id] = view
            y += h
        }
        column.frame = NSRect(x: 0, y: 0, width: width, height: y + 8)
        return (column, rows)
    }

    static func point(_ row: NSView, at local: CGPoint, enter: Bool) {
        guard let window = row.window,
              let event = NSEvent.mouseEvent(with: .mouseMoved, location: row.convert(local, to: nil), modifierFlags: [],
                                             timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                             eventNumber: 0, clickCount: 0, pressure: 0) else { return }
        if enter { row.mouseEntered(with: event) } else { row.mouseMoved(with: event) }
    }

    static var sidebarScenes: [Scene] {
        func shootColumn(_ shooter: Shooter, width: CGFloat, hover: ((([String: SidebarNativeRowView]) -> Void))? = nil) {
            let (view, rows) = column(sidebarItems(), width: width)
            let window = shooter.present(view, size: view.frame.size)
            ProbeSupport.settle(0.3)
            hover?(rows)
            ProbeSupport.settle(0.6)
            shooter.capture(window)
            window.orderOut(nil)
        }
        let group = "f:g-Texo 客户端"
        return [
            Scene(id: "sidebar-agents", area: "侧栏", title: "Agent 图标 · 界面版和终端版") { shooter in
                AgentIconStore.shared.start()
                _ = ProbeSupport.waitFor(timeout: 16) { AgentIconStore.shared.finished }
                let titles = [
                    "修复登录超时", "核对接口参数", "审查合并请求", "定位构建失败",
                    "优化首页加载", "整理测试数据", "检查同步状态", "还原页面布局",
                    "导出本月报表", "更新依赖版本", "排查网络连接", "补充单元测试",
                    "提取错误日志", "复核缓存策略", "调整侧栏间距", "验证回滚流程",
                ]
                let programs = NewMenuProbe.iconPairs.filter { $0.0 != .ctxAgent }.flatMap { [$0, $1] }
                let items = zip(programs, titles).map { entry, title in
                    var value = try! NewMenuProbe.iconSession(entry)
                    value.title = title
                    value.renamed = true
                    return row(value, selected: entry == .kimi)
                }
                for width in [240, 300] {
                    let (view, _) = column(items, width: CGFloat(width))
                    let window = shooter.present(view, size: view.frame.size)
                    shooter.capture(rows: view, suffix: String(width))
                    window.orderOut(nil)
                }
            },
            Scene(id: "sidebar-machine", area: "侧栏", title: "侧栏只显示执行机器：普通、选中和窄侧栏") { shooter in
                let items = [
                    row(session("m0", "排查 Claude 额度变化", tool: "codex"), bits: bits(machine: "worker-node")),
                    row(session("m1", "读取监控状态文件", "exited", code: 1),
                        bits: bits(machine: "demo-agent"), changes: (19, 19)),
                    row(session("m2", "读取监控审批规则", "exited", code: 1),
                        bits: bits(machine: "demo-agent"), changes: (19, 19)),
                    row(session("m3", "Read Git PR monitor config", "waiting", tool: "texo"),
                        bits: bits(machine: "demo-agent")),
                    row(session("m4", "检查运行日志", tool: "codex"), selected: true,
                        bits: bits(tags: ["发布"], machine: "build-mac", model: "openai/gpt-6")),
                    row(session("m5", "整理本机日志", tool: "codex"), bits: bits(model: "openai/gpt-6")),
                    row(session("m6", "同步构建产物", tool: "codex"),
                        bits: bits(machine: "mac-studio-build-worker-shanghai-02")),
                ]
                for width in [420, 240] {
                    let (view, rows) = column(items, width: CGFloat(width))
                    let window = shooter.present(view, size: view.frame.size)
                    shooter.capture(rows: view, suffix: String(width))
                    if width == 420, let row = rows["s:m3"] {
                        point(row, at: CGPoint(x: 100, y: row.bounds.midY), enter: true)
                        shooter.capture(rows: view, suffix: "hover")
                    }
                    window.orderOut(nil)
                }
            },
            Scene(id: "sidebar-rows", area: "侧栏", title: "侧栏各种行：分组、子分组、收起、项目、会话各状态、记号、新建、临时") { shooter in
                shootColumn(shooter, width: 264)
            },
            Scene(id: "sidebar-group-end", area: "侧栏", title: "展开的分组后面跟着最外层会话：组员和分组名对齐，分组在哪儿结束") { shooter in
                let (view, _) = column(groupEndItems(), width: 264)
                let window = shooter.present(view, size: view.frame.size)
                ProbeSupport.settle(0.6)
                shooter.capture(window)
                window.orderOut(nil)
            },
            Scene(id: "sidebar-narrow", area: "侧栏", title: "侧栏最窄 240：长标题截短、标签少画几枚记成 +N") { shooter in
                shootColumn(shooter, width: 240)
            },
            Scene(id: "sidebar-hover-group", area: "侧栏", title: "悬停分组头：底色、箭头变亮、数字换成「＋」") { shooter in
                shootColumn(shooter, width: 264) { rows in
                    if let row = rows[group] { point(row, at: CGPoint(x: row.bounds.width - 70, y: row.bounds.height - 14), enter: true) }
                }
            },
            Scene(id: "sidebar-hover-arrow", area: "侧栏", title: "悬停分组箭头（跟在分组名后面）：箭头底下垫一块小底") { shooter in
                shootColumn(shooter, width: 264) { rows in
                    guard let row = rows[group], let slot = row.disclosureSlotForProbe else { return }
                    point(row, at: CGPoint(x: slot.midX, y: slot.midY), enter: true)
                }
            },
            Scene(id: "sidebar-hover-session", area: "侧栏", title: "悬停会话行：底色、行尾换成归档按钮") { shooter in
                shootColumn(shooter, width: 264) { rows in
                    if let row = rows["s:s2"] { point(row, at: CGPoint(x: row.bounds.midX, y: 15), enter: true) }
                }
            },
            Scene(id: "sidebar-hover-children", area: "侧栏", title: "悬停带子会话的行的展开箭头（跟在标题后面）") { shooter in
                shootColumn(shooter, width: 264) { rows in
                    guard let row = rows["s:s11"], let slot = row.disclosureSlotForProbe else { return }
                    point(row, at: CGPoint(x: slot.midX, y: 15), enter: true)
                }
            },
            Scene(id: "sidebar-tree", area: "侧栏", title: "父会话展开：展开箭头、子会话缩进和分支线（├ └，不进子行）、机器名跟在标题后、备注、选中的子会话") { shooter in
                let (view, _) = column(treeItems(), width: 300)
                let window = shooter.present(view, size: view.frame.size)
                ProbeSupport.settle(0.6)
                shooter.capture(window)
                window.orderOut(nil)
            },
            Scene(id: "sidebar-changes", area: "侧栏", title: "会话行的改动标记：还有没提交的「2 ›」、展开后「⌄」和文件行、改过的都提交了「✓ ›」、没改过什么都不画、选中行上的标记") { shooter in
                let (view, _) = column(changeItems(), width: 300)
                let window = shooter.present(view, size: view.frame.size)
                ProbeSupport.settle(0.6)
                shooter.capture(window)
                window.orderOut(nil)
            },
            Scene(id: "sidebar-hover-changes", area: "侧栏", title: "悬停改动标记：底色深一档、字和箭头变亮") { shooter in
                let (view, rows) = column(changeItems(), width: 300)
                let window = shooter.present(view, size: view.frame.size)
                ProbeSupport.settle(0.3)
                if let row = rows["s:c1"], let mark = row.changeMarkRect {
                    point(row, at: CGPoint(x: mark.midX, y: mark.midY), enter: true)
                }
                ProbeSupport.settle(0.6)
                shooter.capture(window)
                window.orderOut(nil)
            },
            Scene(id: "sidebar-tree-deep", area: "侧栏", title: "两层子会话：父 → 子 → 孙，中间那层也展开，选中的是孙会话") { shooter in
                let (view, _) = column(deepTreeItems(), width: 300)
                let window = shooter.present(view, size: view.frame.size)
                ProbeSupport.settle(0.6)
                shooter.capture(window)
                window.orderOut(nil)
            },
            Scene(id: "sidebar-tree-selected-arrow", area: "侧栏", title: "父会话展开：选中的是带展开箭头的子会话（分支线停在选中竖条前）") { shooter in
                let (view, _) = column(treeItems(selected: "t2"), width: 300)
                let window = shooter.present(view, size: view.frame.size)
                ProbeSupport.settle(0.6)
                shooter.capture(window)
                window.orderOut(nil)
            },
            Scene(id: "sidebar-tree-hover", area: "侧栏", title: "父会话展开：悬停父行，下面紧挨着选中的子会话") { shooter in
                let (view, rows) = column(treeItems(), width: 300)
                let window = shooter.present(view, size: view.frame.size)
                ProbeSupport.settle(0.3)
                if let row = rows["s:t4"] { point(row, at: CGPoint(x: row.bounds.midX - 40, y: 15), enter: true) }
                ProbeSupport.settle(0.6)
                shooter.capture(window)
                window.orderOut(nil)
            },
        ]
    }


    static func approvalScene(_ id: String, _ title: String, width: CGFloat = 720, approval: AgentStreamApproval,
                              session: Bool = true, connected: Bool = true, source: String? = nil) -> Scene {
        Scene(id: id, area: "Conversation", title: title) { shooter in
            let card = NativeApprovalCardView(frame: .zero)
            @MainActor func configure() -> CGFloat {
                card.configure(
                    approval: approval, agentLabel: "Codex", style: .current, supportsSessionApproval: session,
                    connected: connected, remote: nil, cwd: projectDir, openURL: { _ in }, source: source, width: width
                ) { _ in }
            }
            let column = Column(frame: .zero)
            column.fill = NSColor(AppTheme.canvas)
            column.addSubview(card)
            @MainActor func place(_ h: CGFloat) {
                column.frame = NSRect(x: 0, y: 0, width: width + 40, height: h + 40)
                card.frame = NSRect(x: 20, y: 20, width: width, height: h)
                column.window?.setContentSize(column.frame.size)
            }
            place(configure())
            card.onIntrinsicHeightChanged = { MainActor.assumeIsolated { place(configure()) } }
            let window = shooter.present(column, size: column.frame.size)
            ProbeSupport.settle(0.4)
            place(configure())
            ProbeSupport.settle(0.2)
            shooter.capture(window)
            window.orderOut(nil)
        }
    }

    static func paneScene(_ id: String, _ title: String, size: NSSize, events: [String], composerOnly: Bool = false, agent: String = "codex") -> Scene {
        Scene(id: id, area: "Conversation", title: title) { shooter in
            let model = AgentStreamModel(probeSessionID: id, agentTool: agent, connection: Wire())
            for line in events { model.ingestForProbe(line) }
            let host: NSView = composerOnly
                ? NSHostingView(rootView: AgentComposerView(model: model, style: .current)
                    .frame(width: size.width, height: size.height, alignment: .bottom).background(AppTheme.canvas))
                : NSHostingView(rootView: AgentStreamView(model: model).frame(width: size.width, height: size.height))
            host.frame = NSRect(origin: .zero, size: size)
            let window = shooter.present(host, size: size)
            ProbeSupport.settle(1.0)
            shooter.capture(window)
            window.orderOut(nil)
            model.detach()
        }
    }

    static let started = [
        #"{"type":"session_started","seq":1,"cwd":"/Users/demo/projects/texo","capabilities":["prompt","images","model_select","cancel","steer"]}"#,
        #"{"type":"configuration_applied","seq":2,"model":"gpt-6-astra"}"#,
    ]

    static var stripScenes: [Scene] {
        let claude = AgentToolStatus(id: "claude", name: "Claude Code", installed: true, version: "2.1.280",
                                     latest: "2.1.281", updateAvailable: true)
        let codex = AgentToolStatus(id: "codex", name: "Codex", installed: true, version: "0.155.1", latest: "0.156.1",
                                    updateAvailable: true, upgradeCommand: "'/Users/u/.local/bin/codex' update")
        func tools(_ list: [AgentToolStatus], jobs: [String: AgentTools.Job] = [:]) -> AgentTools {
            let tools = AgentTools(ctx: URL(fileURLWithPath: "/nonexistent/texo"), preferences: AgentToolProbeDefaults())
            tools.stage(list, jobs: jobs)
            return tools
        }

        @MainActor func column(_ views: [NSView]) -> NSView {
            let stack = ToolKit.vstack(views, spacing: 14)
            let backdrop = StripBackdrop()
            backdrop.translatesAutoresizingMaskIntoConstraints = false
            backdrop.addSubview(stack)
            NSLayoutConstraint.activate([
                backdrop.widthAnchor.constraint(equalToConstant: 264),
                stack.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
                stack.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: 12),
                stack.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor, constant: -12),
            ])
            backdrop.layoutSubtreeIfNeeded()
            backdrop.frame.size = backdrop.fittingSize
            return backdrop
        }
        @MainActor func shoot(_ shooter: Shooter, _ view: NSView, after: (() -> Void)? = nil) {
            let window = shooter.present(view, size: view.frame.size)
            ProbeSupport.settle(0.3)
            after?()
            ProbeSupport.settle(0.4)
            shooter.capture(window)
            window.orderOut(nil)
        }
        return [
            Scene(id: "sidebar-strip-tools", area: "侧栏", title: "某家命令行：有新版两行、升级中、升好了、没升上去") { shooter in
                let running = AgentTools.Job(kind: .upgrade, phase: .running, latest: "==> Downloading Claude Code 2.1.281", tail: [])
                let done = AgentTools.Job(kind: .upgrade, phase: .succeeded, latest: "✓ Claude Code 已升到 2.1.281（原来 2.1.280）", tail: [])
                let failed = AgentTools.Job(kind: .upgrade, phase: .failed, latest: "", tail: [
                    "$ brew upgrade --cask claude-code@latest",
                    "Error: Download failed on Cask 'claude-code@latest' with message: Timeout was reached",
                ])
                shoot(shooter, column([
                    AgentToolsBarView(tools: tools([claude, codex])),
                    AgentToolsBarView(tools: tools([claude], jobs: ["claude": running])),
                    AgentToolsBarView(tools: tools([claude], jobs: ["claude": done])),
                    AgentToolsBarView(tools: tools([claude], jobs: ["claude": failed])),
                ]))
            },
        ]
    }

    final class StripBackdrop: NSView {
        override var isFlipped: Bool { true }
        override func draw(_ dirtyRect: NSRect) {
            SidebarInk.sidebar.setFill()
            bounds.fill()
        }
    }

    static var conversationScenes: [Scene] {
        let shell = AgentStreamApproval(id: "a1", callID: "c1", name: "shell",
            summary: #"psql "$STAGING_URL" -f migrations/0042_add_index.down.sql —— 只影响 staging · 可回放"#,
            allowedDecisions: ["allow_once", "allow_session", "deny"])
        let heredoc = AgentStreamApproval(id: "a2", callID: "c2", name: "shell",
            summary: "cd ~/projects/demo/.work && cat > /tmp/clean.sh <<'EOF'\nset -euo pipefail\nrm -rf $A/review-pr42\necho done\nEOF —— 批准后归档拉出来的副本，原件已推回 review 分支",
            allowedDecisions: ["allow_once", "deny"])
        let patch = AgentStreamApproval(id: "a3", callID: "c3", name: "apply_patch",
            summary: "修改 /etc/nginx/sites-enabled/demo.conf", allowedDecisions: ["allow_once", "allow_session", "deny"])
        let plan = AgentStreamApproval(id: "a4", callID: "c4", name: "exit_plan_mode",
            summary: "## 计划\n\n1. 给 `orders` 补回滚脚本\n2. 在 staging 跑 up → down → up\n3. 生产窗口内执行\n\n风险：索引重建期间写入会变慢。")
        var trust = AgentStreamApproval(id: "a5", callID: "c5", name: "workspace_trust", summary: projectDir)
        trust.workspacePath = projectDir
        let subagent = AgentStreamApproval(id: "a6", callID: "c6", name: "subagent_request",
            summary: "cargo test -p orders migrate::", allowedDecisions: ["allow_once", "deny"])
        let flowchart = started + [
            #"{"type":"turn_started","seq":3,"model":"gpt-6-astra"}"#,
            #"{"type":"assistant_message","seq":4,"item":"diagram","text":"目前的数据链路是：\n\n```mermaid\nflowchart LR\n    A[SDK] --> B[track-service]\n    B --> C[OSS]\n    C --> D[data-service]\n    D --> E[MongoDB]\n    E --> F[报告接口]\n```\n\n可以在测试环境增加一条独立的数据回放链路。"}"#,
            #"{"type":"turn_completed","seq":5}"#,
        ]
        let claudeLimit = [
            #"{"type":"session_started","seq":1,"agent":"claude","capabilities":["prompt","model_select"]}"#,
            #"{"type":"configuration_applied","seq":2,"model":"claude-opus-5-5"}"#,
            #"{"type":"turn_started","seq":3,"model":"claude-opus-5-5"}"#,
            #"{"type":"assistant_message","seq":4,"item":"terminal-limit","tmux_source":"transcript:limit","text":"You've hit your 5-hour limit · resets 5:10pm (America/New_York)"}"#,
            #"{"type":"turn_failed","seq":5,"message":"You've hit your 5-hour limit · resets 5:10pm (America/New_York)"}"#,
            #"{"type":"turn_completed","seq":6}"#,
        ]
        let transcript = started + [
            #"{"type":"user_message","seq":3,"text":"把 /watch 页的爬虫限流从按来源改成按并发，limit_conn 6。改完跑一遍 nginx -t。"}"#,
            #"{"type":"turn_started","seq":4,"model":"gpt-6-astra"}"#,
            #"{"type":"assistant_delta","seq":5,"text":"先看一下现在的限流配置，然后分三步改：\n\n- 把 `limit_req_zone` 换成 `limit_conn_zone`\n- 在 `location /watch` 里加 `limit_conn watch 6`\n- 改完验证语法\n\n"}"#,
            #"{"type":"tool_requested","seq":6,"call_id":"t1","name":"shell","summary":"grep -n 'limit_' /etc/nginx/sites-enabled/demo.conf"}"#,
            #"{"type":"tool_started","seq":7,"call_id":"t1"}"#,
            #"{"type":"tool_completed","seq":8,"call_id":"t1","success":true,"output":"12: limit_req_zone ...","display":"12: limit_req_zone ..."}"#,
            #"{"type":"tool_requested","seq":9,"call_id":"t2","name":"shell","summary":"nginx -t"}"#,
            #"{"type":"tool_started","seq":10,"call_id":"t2"}"#,
            #"{"type":"tool_completed","seq":11,"call_id":"t2","success":false,"output":"nginx: [emerg] unknown directive \"limit_conn\"","display":"nginx: [emerg] unknown directive \"limit_conn\""}"#,
            #"{"type":"assistant_delta","seq":12,"text":"`limit_conn` 模块没编进去，装的是 nginx-light。改用 nginx-extras：\n\n```nginx\nlimit_conn_zone $binary_remote_addr zone=watch:10m;\nlocation /watch { limit_conn watch 6; }\n```\n"}"#,
            #"{"type":"approval_required","seq":13,"approval_id":"p1","call_id":"t3","name":"shell","summary":"sudo apt-get install -y nginx-extras —— 会替换现有的 nginx-light 包","allowed_decisions":["allow_once","allow_session","deny"]}"#,
        ]
        return [
            approvalScene("approval-shell", "审批卡：运行命令（带说明、三颗按钮）", approval: shell),
            approvalScene("approval-multiline", "审批卡：多行命令、只能批准一次", approval: heredoc, session: false),
            approvalScene("approval-edit", "审批卡：修改文件", approval: patch),
            approvalScene("approval-plan", "审批卡：计划", approval: plan, session: false),
            approvalScene("approval-subagent", "审批卡：子 Agent 发来的", approval: subagent, session: false,
                          source: "来自子 Agent「写回归测试」"),
            approvalScene("approval-trust", "审批卡：信任这个工作区", approval: trust, session: false),
            approvalScene("approval-disconnected", "审批卡：没连上原机器（按钮变灰）", approval: shell, connected: false),
            approvalScene("approval-narrow", "审批卡：窄到 360", width: 360, approval: shell),
            paneScene("conversation", "对话：用户消息、正文、命令折叠行（含失败）、代码块、待批准", size: NSSize(width: 860, height: 900),
                      events: transcript),
            paneScene("conversation-flowchart", "对话中的 Mermaid 流程图", size: NSSize(width: 800, height: 460),
                      events: flowchart),
            paneScene("conversation-flowchart-narrow", "窄栏中横向滚动的流程图", size: NSSize(width: 380, height: 460),
                      events: flowchart),
            paneScene("conversation-limit", "对话：Claude 额度用尽", size: NSSize(width: 860, height: 340), events: claudeLimit, agent: "claude"),
            paneScene("conversation-limit-recovered", "Claude 恢复后继续回复", size: NSSize(width: 860, height: 420),
                      events: claudeLimit + [
                #"{"type":"user_message","seq":7,"text":"继续"}"#,
                #"{"type":"turn_started","seq":8}"#,
                #"{"type":"assistant_message","seq":9,"text":"下面是改前和改后的对照图。"}"#,
                #"{"type":"turn_completed","seq":10}"#,
            ], agent: "claude"),
            paneScene("conversation-browser", "对话：Codex 浏览器活动（新版 commentary、旧版无 phase 记录、正文里的指令原样）",
                      size: NSSize(width: 860, height: 420), events: [
                #"{"type":"session_started","seq":1,"agent":"codex","cwd":"/Users/demo/projects/texo","capabilities":["prompt"]}"#,
                #"{"type":"user_message","seq":2,"text":"打开符号管理编辑器，再找一下远端的 Claude 会话"}"#,
                #"{"type":"turn_started","seq":3,"model":"gpt-6-astra"}"#,
                #"{"type":"assistant_message","seq":4,"item":"m0","phase":"commentary","text":"我先在浏览器里打开编辑器。"}"#,
                #"{"type":"assistant_message","seq":5,"item":"c1","phase":"commentary","text":"::browser-complete{title=\"Opened symbol management editor\"}"}"#,
                #"{"type":"assistant_message","seq":6,"item":"msg_0a1b","text":"::browser-complete{title=\"Located remote Claude session\"}"}"#,
                #"{"type":"assistant_message","seq":7,"item":"a1","phase":"final_answer","text":"编辑器已打开，远端会话也找到了。指令原文是 `::browser-complete{title=\"…\"}`。"}"#,
                #"{"type":"turn_completed","seq":8}"#,
            ]),
            paneScene("composer-idle", "输入框：空闲", size: NSSize(width: 860, height: 150), events: started, composerOnly: true),
            paneScene("composer-busy", "输入框：在跑（停止键）", size: NSSize(width: 860, height: 150),
                      events: started + [#"{"type":"turn_started","seq":3,"model":"gpt-6-astra"}"#], composerOnly: true),
            paneScene("composer-go", "OpenCode Go · Auto", size: NSSize(width: 860, height: 150),
                      events: [
                          #"{"type":"session_started","seq":1,"agent":"texo-agent","capabilities":["prompt","model_select","permission_mode","permission_mode_live"]}"#,
                          #"{"type":"configuration_applied","seq":2,"model":"deepseek-v4.1-flash"}"#,
                          #"{"type":"permission_modes","seq":3,"modes":[{"id":"auto","name":"自动"}]}"#,
                          #"{"type":"permission_mode_selected","seq":4,"mode":"auto"}"#,
                      ], composerOnly: true),
            paneScene("composer-usage", "输入框：右下的额度圆环（用得最多的窗口用了 44%）", size: NSSize(width: 860, height: 150),
                      events: started + [
                          #"{"type":"rate_limit","seq":5,"replace":true,"supported":true,"plan":"team","windows":[{"id":"five_hour","label":"5 小时额度","utilization":0.04},{"id":"seven_day","label":"每周 · 所有模型","utilization":0.44}]}"#,
                          #"{"type":"context_usage","seq":6,"used_tokens":42600,"context_window":1000000}"#,
                      ], composerOnly: true),
        ]
    }


    static func toolWindowScene(_ id: String, _ title: String, windowTitle: String, size: NSSize,
                                content: @escaping () -> AnyView) -> Scene {
        Scene(id: id, area: "Utility Window", title: title) { shooter in
            let host = NSHostingView(rootView: content())
            host.frame = NSRect(origin: .zero, size: size)
            let window = shooter.present(host, size: size, title: windowTitle)
            ProbeSupport.settle(0.8)
            shooter.capture(window)
            window.orderOut(nil)
        }
    }

    static func appKitWindowScene(_ id: String, _ title: String, windowTitle: String, size: NSSize,
                                  content: @escaping @MainActor () -> NSView) -> Scene {
        Scene(id: id, area: "Utility Window", title: title) { shooter in
            let view = content()
            let window = ToolWindow.make(title: windowTitle, size: size, minSize: NSSize(width: 420, height: 420))
            window.isReleasedWhenClosed = false
            let controller = NSViewController()
            controller.view = view
            window.contentViewController = controller
            window.setContentSize(size)
            window.setFrameOrigin(NSPoint(x: 80, y: 80))
            window.orderFront(nil)
            ProbeSupport.settle(0.8)
            shooter.capture(window)
            window.orderOut(nil)
        }
    }

    static let fleetSample = FleetPresentation(
        machines: [
            .init(id: "local", name: "This Mac", online: true, sessions: 127, load: "CPU 负载/核 0.40 · 内存可用 52%"),
            .init(id: "worker-node", name: "worker-node", online: true, sessions: 5, load: "CPU 负载/核 0.85 · 内存可用 31%"),
            .init(id: "demo-agent", name: "demo-agent", online: true, sessions: 22, load: nil),
            .init(id: "ux", name: "ux", online: false, sessions: 0, load: nil),
        ],
        quotas: [
            .init(id: "q1", title: "Gemini · 5-Hour", used: 3, level: .normal, help: "",
                  machine: "local", agent: "Antigravity", detail: "Resets in 4 hr 12 min"),
            .init(id: "q2", title: "Gemini · Weekly", used: 71, level: .near, help: "",
                  machine: "local", agent: "Antigravity", detail: "Resets in 2 d 6 hr"),
            .init(id: "q3", title: "Claude/GPT · Weekly", used: 100, level: .low, help: "",
                  machine: "local", agent: "Antigravity", detail: "Resets in 3 d 1 hr"),
            .init(id: "q4", title: "本周", used: 93, level: .low, help: "",
                  machine: "local", agent: "Codex", detail: "Resets in 5 d 2 hr"),
            .init(id: "q5", title: "5 小时", used: 68, level: .stale, help: "",
                  machine: "worker-node", agent: "Claude", agentNote: "快照过期 · 3 小时前更新", detail: "1 小时 15 分后重置"),
            .init(id: "q6", title: "本周", used: 28, level: .stale, help: "",
                  machine: "worker-node", agent: "Claude", agentNote: "快照过期 · 3 小时前更新", detail: "4 天 9 小时后重置"),
        ],
        routes: [
            .init(id: "r1", title: "demo-agent · gpt-6", status: "已创建 k3f9", failed: false,
                  time: Date(timeIntervalSince1970: 1_796_500_000), help: ""),
            .init(id: "r2", title: "本机 · Claude", status: "创建失败", failed: true,
                  time: Date(timeIntervalSince1970: 1_796_499_000), help: ""),
        ])

    static func scheduleRow(_ id: String, _ title: String, _ subtitle: String, next: String, failed: Bool = false,
                            dimmed: Bool = false, loop: LoopState? = nil) -> ScheduledTasksListState.Row {
        .init(id: id, title: title, subtitle: subtitle, next: next, failed: failed, dimmed: dimmed, loopState: loop,
              help: "", error: failed ? "上次退出码 1" : nil, editable: true, enabled: !dimmed, completed: false,
              hasLastSession: true)
    }

    static func schedules(_ state: ScheduledTasksListState) -> NSView {
        let view = ScheduledTasksListView(frame: NSRect(x: 0, y: 0, width: 480, height: 600))
        view.apply(state)
        return view
    }

    static func editorScene(_ id: String, _ title: String, draft: ScheduleDraft) -> Scene {
        Scene(id: id, area: "Utility Window", title: title) { shooter in
            let client = ScheduleClient(binary: URL(fileURLWithPath: "/nonexistent/texo"), root: NSTemporaryDirectory())
            let presentation = ScheduledTasksViewModel(model: ScheduledTasksModel(client: client))
            presentation.draft = draft
            let controller = ScheduleEditorController(presentation: presentation,
                                                      workspaces: [.init(id: "w1", name: "设计验收")], initialDraft: draft)
            let window = ScheduleEditorController.window(for: controller)
            window.setFrameOrigin(NSPoint(x: 80, y: 80))
            window.orderFront(nil)
            ProbeSupport.settle(0.8)
            shooter.capture(window)
            window.orderOut(nil)
        }
    }

    static var windowScenes: [Scene] {
        let workspace = WorkspaceModel()
        workspace.ignoreSyncedWorkspaceLayoutForProbe = true
        var scenes = SettingsPage.sidebarPages.map { page in
            toolWindowScene("settings-\(page.rawValue)", "设置 · \(page.title)", windowTitle: "Settings",
                            size: NSSize(width: 740, height: 640)) {
                AnyView(SettingsView(model: workspace, page: page))
            }
        }
        scenes.append(appKitWindowScene("settings-about-update-ready", "设置 · 关于（更新已就绪与更新说明内联）",
                                      windowTitle: "Settings", size: NSSize(width: 680, height: 620)) {
            let updateModel = WorkspaceModel()
            updateModel.ignoreSyncedWorkspaceLayoutForProbe = true
            updateModel.appUpdate.stageForProbe(
                phase: .ready,
                release: MacAppUpdate.Release(
                    versionName: "2026.12.10",
                    versionCode: 1_796_900_000,
                    notes: "- 静默在后台下载与校验新版\n- 顶栏悬浮玻璃更新按钮，点击直接安装重启\n- 自动清理旧暂存包与多余回滚备份",
                    size: 192 * 1024 * 1024
                )
            )
            return SettingsRootView(model: updateModel, page: .about)
        })
        scenes += SettingsPage.sidebarPages.map { page in
            Scene(id: "settings-full-\(page.rawValue)", area: "Utility Window", title: "设置 · \(page.title)（整页）") { shooter in
                let size = NSSize(width: 740, height: 2400)
                let host = NSHostingView(rootView: AnyView(SettingsView(model: workspace, page: page)))
                host.frame = NSRect(origin: .zero, size: size)
                let window = shooter.present(host, size: size)
                ProbeSupport.settle(1.2)
                shooter.capture(window)
                window.orderOut(nil)
            }
        }
        @MainActor func scratchHost() -> (NSWindow, WindowState, WorkspaceWindowHost) {
            let owner = WindowState()
            let host = WorkspaceWindowHost()
            let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1000, height: 640),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            host.bindWindow(window, owner: UUID())
            window.makeKeyAndOrderFront(nil)
            return (window, owner, host)
        }
        scenes.append(Scene(id: "scratch-terminal", area: "Utility Window", title: "快捷终端（两个终端标签）") { shooter in
            let (window, owner, host) = scratchHost()
            let tool = FloatingTerminal()
            tool.onPromote = { _ in }
            tool.show(in: owner, host: host)
            tool.newTab()
            ProbeSupport.settle(1.2)
            if let panel = tool.window { shooter.capture(panel) }
            tool.discard()
            window.orderOut(nil)
        })
        scenes.append(Scene(id: "scratch-browser", area: "Utility Window", title: "Quick Browser") { shooter in
            let (window, owner, host) = scratchHost()
            let tool = FloatingBrowser()
            tool.show(in: owner, host: host, context: FloatingBrowserContext())
            ProbeSupport.settle(1.2)
            if let panel = tool.window { shooter.capture(panel) }
            tool.discard()
            window.orderOut(nil)
        })
        @MainActor func usageScene(_ shooter: Shooter, _ usage: AgentUsage, now: Date,
                                   model: String? = nil, displayName: String? = nil) {
            let content = NativeUsagePopoverController.makeContent(usage: usage, style: .current, now: now, onOpenAll: {})
            let cardSize = content.frame.size
            let width: CGFloat = cardSize.width + 80
            let height: CGFloat = cardSize.height + 8 + 70
            let host = Column(frame: NSRect(x: 0, y: 0, width: width, height: height))
            host.fill = SidebarInk.canvas
            let composer = NativeSurfaceView(frame: NSRect(x: 16, y: height - 58, width: width - 32, height: 46))
            composer.fillColor = NSColor(AppTheme.surface)
            composer.borderColor = NSColor(AppTheme.hairline)
            composer.borderWidth = 1
            composer.cornerRadius = 14
            host.addSubview(composer)
            let ring = NativeCustomButton(frame: NSRect(x: composer.frame.maxX - 10 - 26, y: composer.frame.minY + 10,
                                                        width: 26, height: 26))
            ring.iconImage = NativeUsagePopoverController.ring(fraction: usage.ringFraction(forModel: model, displayName: displayName))
            ring.shapeStyle = .rounded(MacRadius.medium)
            host.addSubview(ring)
            let window = shooter.present(host, size: host.frame.size)
            shooter.capture(window, suffix: "ring")
            ring.normalFill = NativePanePalette.resolve(.current).hover
            let controller = NSViewController()
            let root = AnchoredCard.Root(frame: NSRect(origin: .zero, size: cardSize))
            root.setContent(content)
            controller.view = root
            let card = AnchoredCard()
            card.show(controller, size: cardSize, anchor: ring, activate: false)
            ProbeSupport.settle(0.6)
            if let panel = card.panel {
                shooter.capture(stack: [window, panel], top: panel, region: window.frame)
            }
            card.close()
            window.orderOut(nil)
        }
        @MainActor func modelMenuScene(_ shooter: Shooter, agent: String = "codex", lines: [String]? = nil,
                                       chipTitle: String = "GPT-6 Astra  更高", height: CGFloat = 380) {
            let model = AgentStreamModel(probeSessionID: "gallery-model-menu-\(agent)", agentTool: agent, connection: Wire())
            for line in started + (lines ?? [
                #"{"type":"model_catalog","seq":3,"models":[{"id":"gpt-6-astra","name":"GPT-6 Astra","description":"最强，适合长任务","efforts":["low","medium","high","xhigh","ultra"],"default_effort":"high","images":true,"is_default":true},{"id":"gpt-6","name":"GPT-6","description":"","efforts":["low","medium","high","xhigh"],"default_effort":"medium","images":true,"is_default":false},{"id":"gpt-6-mini","name":"GPT-6 mini","description":"快、便宜","efforts":["low","medium","high"],"default_effort":"medium","images":true,"is_default":false},{"id":"gpt-6-nano","name":"GPT-6 nano","description":"","efforts":[],"default_effort":null,"images":false,"is_default":false}]}"#,
                #"{"type":"model_selected","seq":4,"model":"gpt-6-astra","effort":"xhigh"}"#,
            ]) { model.ingestForProbe(line) }
            let size = NSSize(width: 640, height: height)
            let host = Column(frame: NSRect(origin: .zero, size: size))
            host.fill = SidebarInk.canvas
            let chip = NativeCustomButton(frame: NSRect(x: 24, y: 16, width: 170, height: 26))
            chip.titleText = chipTitle
            chip.shapeStyle = .capsule
            chip.borderStroke = NSColor(AppTheme.hairline)
            chip.borderWidth = 1
            chip.horizontalPadding = 10
            host.addSubview(chip)
            let window = shooter.present(host, size: size)
            ProbeSupport.settle(0.4)
            for openEffort in [false, true] {
                let menu = AgentNativeMenus.modelAndEffortMenu(for: model)
                let down: (UInt16, Int) = (125, NSDownArrowFunctionKey)
                let right: (UInt16, Int) = (124, NSRightArrowFunctionKey)
                let keys = openEffort ? [down, right] : [down, down]
                let steps = MenuShot(menu: menu, keys: keys) {
                    shooter.capture(screen: window.frame, suffix: openEffort ? "effort" : "")
                }
                steps.schedule()
                menu.popUp(positioning: nil, at: NSPoint(x: chip.frame.minX, y: chip.frame.maxY + 4), in: host)
                ProbeSupport.settle(0.3)
            }
            window.orderOut(nil)
            model.detach()
        }
        scenes.append(Scene(id: "model-menu", area: "Conversation", title: "「模型与思考」菜单：一行一个模型、后面淡色写强度、当前那个打勾，悬停第二行；-effort 展开当前模型的强度子菜单") { shooter in
            modelMenuScene(shooter)
        })
        scenes.append(Scene(id: "model-menu-antigravity", area: "Conversation", title: "「模型与思考」菜单（Antigravity）：每个模型都写上档位、挂上自己的档位子菜单，编排器没有；悬停第二行；-effort 展开第一行（不是当前模型）的子菜单") { shooter in
            modelMenuScene(shooter, agent: "antigravity", lines: [
                #"{"type":"model_catalog","seq":3,"models":[{"id":"gemini-4-neon","name":"Gemini 4 Neon","efforts":["low","medium","high","xhigh"],"images":true,"is_default":false},{"id":"gemini-4-carbon","name":"Gemini 4 Carbon","efforts":["low","medium","high"],"images":true,"is_default":false},{"id":"gemini-4-hydrogen","name":"Gemini 4 Hydrogen","efforts":["low","medium","high","xhigh"],"default_effort":"high","images":true,"is_default":false},{"id":"gemini-pro-orchestrator-neon","name":"Orchestrator (Neon)","efforts":[],"images":true,"is_default":false},{"id":"gemini-pro-orchestrator","name":"Orchestrator (Carbon)","efforts":[],"images":true,"is_default":false},{"id":"claude-opus-5-5","name":"Claude Opus 5.5","efforts":["low","medium","high"],"images":true,"is_default":false},{"id":"claude-sonnet-5-5","name":"Claude Sonnet 5.5","efforts":["low","medium","high"],"images":true,"is_default":false}]}"#,
                #"{"type":"model_selected","seq":4,"model":"gemini-4-hydrogen","effort":"high"}"#,
            ], chipTitle: "Gemini 4 Hydrogen  高", height: 440)
        })
        scenes.append(Scene(id: "agent-inspector", area: "Conversation", title: "agent 面板右边的会话信息栏：右上角收起按钮；标题、状态点、机器 / 模型（面板正在用的 · 强度）/ 目录 / 改动 / 子会话，下面「首次输入」") { shooter in
            let model = AgentStreamModel(probeSessionID: "gallery-inspector", agentTool: "codex", connection: Wire())
            for line in started + [
                #"{"type":"model_catalog","seq":3,"models":[{"id":"gpt-6.2-astra","name":"GPT-6.2 Astra","efforts":["low","medium","high","xhigh"],"default_effort":"high","images":true,"is_default":true}]}"#,
                #"{"type":"model_selected","seq":4,"model":"gpt-6.2-astra","effort":"xhigh"}"#,
                #"{"type":"user_message","seq":5,"text":"把 WebGL SDK 的异常上报接进监控服务：\n1. 前端 window.onerror / unhandledrejection 都要收，带上 JS 堆栈的列号；\n2. 按设备和版本聚合，接口沿用 /exception/report；\n3. 补单测和一条端到端用例，改完先别合，等我看。"}"#,
                #"{"type":"turn_started","seq":6}"#,
                #"{"type":"assistant_delta","seq":7,"text":"先看一下现在的上报入口和聚合逻辑。"}"#,
                #"{"type":"turn_completed","seq":8}"#,
                #"{"type":"user_message","seq":9,"text":"顺便把 README 里的接入说明也更新一下。"}"#,
                #"{"type":"turn_started","seq":10}"#,
                #"{"type":"assistant_delta","seq":11,"text":"好，接入说明一起改。"}"#,
                #"{"type":"turn_completed","seq":12}"#,
            ] { model.ingestForProbe(line) }
            let size = NSSize(width: 1000, height: 600)
            let pane = AgentStreamPaneNSView(model: model)
            pane.frame = NSRect(origin: .zero, size: size)
            pane.inspectorCardOverride = SessionCardInfo(
                title: "WebGL SDK Exception Support",
                state: L10n.tr("Running") + " · exception/report.ts", status: .running,
                facts: [("Machine", "worker-a"), ("Directory", "~/projects/sample/workstation"), ("Changes", L10n.tr("Files: %lld", 13) + L10n.tr(", pending review: %lld", 2)),
                        ("Subsession / Files", L10n.tr("%lld items", 6))])
            model.paneGate.setVisible(true)
            let window = shooter.present(pane, size: size)
            pane.syncTranscriptAndOverlay()
            ProbeSupport.settle(1.0)
            shooter.capture(window)
            window.orderOut(nil)
            pane.stop()
            model.detach()
        })
        scenes.append(Scene(id: "agent-inspector-image", area: "Conversation", title: "信息栏「首次输入」是图片：解出来的摆缩略图（点了放大）、还没读出来的摆文件名占位；左边那条边可以拖宽度") { shooter in
            let size = NSSize(width: 300, height: 520)
            let inspector = AgentSessionInspectorView(frame: NSRect(origin: .zero, size: size))
            let shot = NSImage(size: NSSize(width: 480, height: 300))
            shot.lockFocus()
            NativePanePalette.surface.setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: 480, height: 300), xRadius: 10, yRadius: 10).fill()
            NSColor.systemBlue.setFill()
            NSBezierPath(ovalIn: NSRect(x: 60, y: 70, width: 160, height: 160)).fill()
            NSColor.systemOrange.setFill()
            NSBezierPath(roundedRect: NSRect(x: 250, y: 60, width: 170, height: 180), xRadius: MacRadius.large, yRadius: MacRadius.large).fill()
            shot.unlockFocus()
            inspector.imageProvider = { id in id == "att-1" ? shot : nil }
            inspector.apply(AgentInspectorContent(
                card: SessionCardInfo(title: "WebGL SDK Exception Support", state: L10n.tr("Running") + " · exception/report.ts", status: .running,
                                      facts: [("Machine", "worker-a"), ("Directory", "~/projects/sample/workstation"), ("Changes", L10n.tr("Files: %lld", 13) + L10n.tr(", pending review: %lld", 2))]),
                model: "GPT-6.2 Astra · 极高",
                context: "42.6k / 1M · 4%",
                firstPrompt: "",
                firstPromptImages: [.init(id: "att-1", name: "异常截图.png", ready: true),
                                    .init(id: "att-2", name: "远端机器上的那张.png", ready: false)]))
            let window = shooter.present(inspector, size: size)
            ProbeSupport.settle(0.6)
            shooter.capture(window)
            window.orderOut(nil)
        })
        scenes.append(Scene(id: "terminal-agent-inspector", area: "Conversation", title: "TUI Agent 会话右侧信息栏：无启动 prompt 时提示「终端会话不记录首次输入。」") { shooter in
            let size = NSSize(width: 280, height: 520)
            let inspector = AgentSessionInspectorView(frame: NSRect(origin: .zero, size: size))
            inspector.apply(AgentInspectorContent(
                card: SessionCardInfo(title: "MiniMax Code TUI", state: L10n.tr("Idle"), status: .paused,
                                      facts: [("Machine", L10n.tr("This Mac")), ("Directory", "~/.texo/sandboxes/workspace-sample"),
                                              ("Changes", L10n.tr("Files: %lld", 3))]),
                model: "M4",
                firstPrompt: nil,
                firstPromptUnavailable: "Terminal sessions don't record prompts."))
            let window = shooter.present(inspector, size: size)
            ProbeSupport.settle(0.6)
            shooter.capture(window)
            window.orderOut(nil)
        })
        let usageNow = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 22)) ?? Date()
        let at = usageNow.timeIntervalSince1970
        func usageWindow(_ id: String, _ label: String, _ utilization: Double, _ resetsAt: Double) -> [String: Any] {
            ["id": id, "label": label, "utilization": utilization, "resets_at": resetsAt]
        }
        scenes.append(Scene(id: "usage-popover", area: "Utility Window", title: "使用限额卡片：Team、5 小时 4%、每周 44%、上下文一行小字（没有箭头，浮在圆环上方）") { shooter in
            var usage = AgentUsage()
            let windows: [[String: Any]] = [
                usageWindow("five_hour", "5-Hour Limit", 0.04, at + 2.5 * 3600),
                usageWindow("seven_day", "Weekly · All Models", 0.44, at + 4.54 * 86400),
            ]
            let rateLimit: [String: Any] = [
                "type": "rate_limit", "replace": true, "supported": true,
                "plan": "team", "checked_at": at - 120, "windows": windows,
            ]
            let contextUsage: [String: Any] = ["type": "context_usage", "used_tokens": 42600, "context_window": 1_000_000]
            usage.ingest(rateLimit, seq: 1)
            usage.ingest(contextUsage, seq: 2)
            usageScene(shooter, usage, now: usageNow)
        })
        scenes.append(Scene(id: "usage-popover-go", area: "Utility Window", title: "OpenCode Go · Usage Limits") { shooter in
            var usage = AgentUsage()
            usage.ingest(["type": "rate_limit", "replace": true, "supported": true, "plan": "OpenCode Go",
                          "windows": [["id": "go/rolling", "label": "滚动额度", "utilization": 0.0, "resets_at": at + 3600],
                                      ["id": "go/weekly", "label": "每周额度", "utilization": 0.35, "resets_at": at + 86400],
                                      ["id": "go/monthly", "label": "每月额度", "utilization": 0.18, "resets_at": at + 30 * 86400]]],
                         seq: 1)
            usage.ingest(["type": "context_usage", "used_tokens": 113000, "context_window": 1_000_000], seq: 2)
            usageScene(shooter, usage, now: usageNow)
        })
        scenes.append(Scene(id: "usage-popover-high", area: "Utility Window", title: "使用限额卡片：快用完（琥珀 / 红）、三个窗口、提示一句") { shooter in
            var usage = AgentUsage()
            let windows: [[String: Any]] = [
                usageWindow("five_hour", "5-Hour Limit", 0.97, at + 40 * 60),
                usageWindow("seven_day", "Weekly · All Models", 0.83, at + 1.2 * 86400),
                usageWindow("seven_day_opus", "每周 · Opus", 0.31, at + 9 * 86400),
            ]
            let rateLimit: [String: Any] = [
                "type": "rate_limit", "replace": true, "supported": true,
                "plan": "max", "checked_at": at - 60,
                "message": "每周额度快用完了，超出部分按量计费。",
                "windows": windows,
            ]
            usage.ingest(rateLimit, seq: 1)
            usageScene(shooter, usage, now: usageNow)
        })
        scenes.append(Scene(id: "usage-popover-empty", area: "Utility Window", title: "使用限额卡片：正在查询、只有上下文 token 数") { shooter in
            var usage = AgentUsage()
            let rateLimit: [String: Any] = ["type": "rate_limit", "replace": true, "supported": true, "loading": true]
            let contextUsage: [String: Any] = ["type": "context_usage", "used_tokens": 83026]
            usage.ingest(rateLimit, seq: 1)
            usage.ingest(contextUsage, seq: 2)
            usageScene(shooter, usage, now: usageNow)
        })
        scenes.append(Scene(id: "usage-popover-antigravity", area: "Utility Window", title: "Antigravity 使用限额：选中 Orchestrator (Neon) 时圆环按 Gemini（37% 蓝）画，浮层里 Claude/GPT 周限（100% 红）仍可见") { shooter in
            var usage = AgentUsage()
            let windows: [[String: Any]] = [
                usageWindow("antigravity/gemini-5h", "Gemini · 5-Hour", 0.22, at + 1020),
                usageWindow("antigravity/gemini-weekly", "Gemini · Weekly", 0.37, at + 5.6 * 86400),
                usageWindow("antigravity/3p-weekly", "Claude/GPT · Weekly", 1.0, at + 6.5 * 86400),
            ]
            let rateLimit: [String: Any] = [
                "type": "rate_limit", "replace": true, "supported": true,
                "checked_at": at - 60, "windows": windows,
            ]
            let contextUsage: [String: Any] = ["type": "context_usage", "used_tokens": 0, "context_window": 1_000_000]
            usage.ingest(rateLimit, seq: 1)
            usage.ingest(contextUsage, seq: 2)
            usageScene(shooter, usage, now: usageNow, model: "gemini-pro-orchestrator-neon", displayName: "Orchestrator (Neon)")
        })
        @MainActor func peekScene(_ shooter: Shooter, suffix: String = "", show: (WebPeek) -> Void,
                                  ready: @escaping (WebPeek) -> Bool, fallback: (WebPeek) -> Void = { _ in }) {
            let size = NSSize(width: 1180, height: 720)
            let sidebar: CGFloat = 240
            let base = NSHostingView(rootView: GalleryPeekBackdropPage(sidebar: sidebar))
            base.frame = NSRect(origin: .zero, size: size)
            let window = shooter.present(base, size: size)
            let peek = WebPeek()
            peek.noteArea(NSRect(x: window.frame.minX + sidebar, y: window.frame.minY,
                                 width: size.width - sidebar, height: size.height))
            show(peek)
            _ = ProbeSupport.waitFor(timeout: 12) { ready(peek) }
            fallback(peek)
            ProbeSupport.settle(1.0)
            if let panel = peek.window {
                shooter.capture(stack: [window, peek.backdropWindow, panel].compactMap { $0 }, top: panel,
                                region: window.frame, suffix: suffix)
            }
            peek.close()
            ProbeSupport.settle(0.3)
            window.orderOut(nil)
        }
        scenes.append(Scene(id: "peek-web", area: "Utility Window", title: "点链接弹出的浮窗 · 网页（标题 + 整条链接 + 三颗键在标题栏上）") { shooter in
            let dir = ProbeSupport.probeScratch("gallery-peek")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let page = dir.appendingPathComponent("release-notes.html")
            try? """
            <meta charset=utf-8><title>发布说明 · 12 月</title>
            <body style="font:15px -apple-system;margin:40px 56px;color:#1d1d1f;background:#fff">
            <h1 style="font-size:28px">发布说明</h1><p>这是一张用来看浮窗样子的示例页面。</p>
            <ul><li>快捷终端和快捷浏览器分成两扇</li><li>侧栏临时区折叠到前 10 条</li><li>点链接弹出的浮窗换了一条标题栏</li></ul>
            </body>
            """.write(to: page, atomically: true, encoding: .utf8)
            peekScene(shooter, show: { $0.present(url: page.absoluteString, origin: WebPeek.Origin()) },
                      ready: { $0.headerView?.pageTitle != nil },
                      fallback: { peek in
                          if peek.headerView?.pageTitle == nil { peek.headerView?.setTitle("发布说明 · 12 月") }
                      })
        })
        scenes.append(Scene(id: "peek-file", area: "Utility Window", title: "点链接弹出的浮窗 · 本机 markdown 文件") { shooter in
            let dir = ProbeSupport.probeScratch("gallery-peek")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let note = dir.appendingPathComponent("调查记录.md")
            try? "# 调查记录\n\n网络卡顿出现在每天上午十点前后，持续约五分钟。\n\n- 路由器日志没有异常\n- 只影响有线连接\n".write(to: note, atomically: true, encoding: .utf8)
            peekScene(shooter, show: { $0.present(file: note.path, origin: WebPeek.Origin()) },
                      ready: { $0.browser?.viewing != nil })
        })
        if SettingsPage.sidebarPages.contains(.sync) {
            scenes.append(Scene(id: "settings-full-syncform", area: "Utility Window", title: "设置 · 同步（填了服务器、登录表单展开，整页）") { shooter in
                let model = WorkspaceModel()
                model.ignoreSyncedWorkspaceLayoutForProbe = true
                model.settings.syncServer = "https://sync.example.com"
                let size = NSSize(width: 740, height: 1500)
                let host = SettingsRootView(model: model, expandSync: true, page: .sync)
                host.frame = NSRect(origin: .zero, size: size)
                let window = shooter.present(host, size: size)
                ProbeSupport.settle(1.2)
                shooter.capture(window)
                window.orderOut(nil)
            })
        }
        scenes.append(Scene(id: "settings-full-webdata", area: "Utility Window", title: "设置 · 网页（有身份和密码，整页）") { shooter in
            let model = WorkspaceModel()
            model.ignoreSyncedWorkspaceLayoutForProbe = true
            _ = model.addWebProfile(name: "Work")
            _ = model.addWebProfile(name: "客户 A")
            let vault = WebCredentialVault.shared
            for (host, user) in [("github.com", "alice"), ("git.example.org", "demo"), ("mail.example.com", "ops@example.com")] {
                vault.saveForm(WebCredential(user: user, password: "fixture-" + user),
                               for: WebFormSite(profile: nil, scheme: "https", host: host, port: nil))
            }
            vault.blockForm(WebFormSite(profile: nil, scheme: "https", host: "bank.example.com", port: nil))
            let size = NSSize(width: 740, height: 2400)
            let host = NSHostingView(rootView: AnyView(SettingsView(model: model, page: .web)))
            host.frame = NSRect(origin: .zero, size: size)
            let window = shooter.present(host, size: size)
            ProbeSupport.settle(1.2)
            shooter.capture(window)
            window.orderOut(nil)
        })
        scenes.append(Scene(id: "settings-full-archivedata", area: "Utility Window", title: "设置 · 归档（有归档会话，整页）") { shooter in
            let model = WorkspaceModel()
            model.ignoreSyncedWorkspaceLayoutForProbe = true
            if var first = ProbeSupport.fakeSession(id: "arch-1", socket: "/tmp/gallery-arch.sock", pid: 1,
                                                    kind: .agentStream(), title: "修复侧栏分组对齐与拖拽边界",
                                                    createdAt: 1_765_320_000_000) {
                first.archived = true
                model.updateForProbe(first)
            }
            if var second = ProbeSupport.fakeSession(id: "arch-2", socket: "/tmp/gallery-arch.sock", pid: 2,
                                                     kind: .terminal, title: "检查 macOS 构建产物缓存命中",
                                                     createdAt: 1_765_233_600_000) {
                second.archived = true
                model.updateForProbe(second)
            }
            let size = NSSize(width: 740, height: 900)
            let host = NSHostingView(rootView: AnyView(SettingsView(model: model, page: .archive)))
            host.frame = NSRect(origin: .zero, size: size)
            let window = shooter.present(host, size: size)
            ProbeSupport.settle(1.2)
            shooter.capture(window)
            window.orderOut(nil)
        })
        scenes += [
            appKitWindowScene("fleet", "机器与额度：按机器分卡、卡内按 Agent 合并、四种额度档与用完、离线机器、路由决策", windowTitle: "Machines and Quotas",
                              size: NSSize(width: 480, height: 600)) {
                let view = FleetQuotaContentView(frame: NSRect(x: 0, y: 0, width: 480, height: 600))
                view.apply(fleetSample)
                return view
            },
            appKitWindowScene("fleet-idle", "机器与额度：没有活跃会话，Claude 历史读数与尚无读数", windowTitle: "Machines and Quotas",
                              size: NSSize(width: 480, height: 600)) {
                let view = FleetQuotaContentView(frame: NSRect(x: 0, y: 0, width: 480, height: 600))
                view.apply(FleetPresentation(machines: [
                    .init(id: "local", name: "This Mac", online: true, sessions: 0, load: nil),
                    .init(id: "worker-node", name: "worker-node", online: true, sessions: 0, load: nil),
                ], quotas: [
                    .init(id: "idle", title: "", used: nil, level: .stale, help: "",
                          machine: "local", agent: "Claude", agentNote: L10n.tr("Quota unknown")),
                    .init(id: "last-5h", title: L10n.tr("5 hours"), used: 38, level: .stale, help: "",
                          machine: "worker-node", agent: "Claude",
                          agentNote: [L10n.tr("Quota snapshot expired"), SharedQuotaModel.updatedAgo(7200)].joined(separator: " · "),
                          detail: L10n.tr("Window expired")),
                    .init(id: "last-week", title: L10n.tr("This week"), used: 20, level: .stale, help: "",
                          machine: "worker-node", agent: "Claude", detail: SharedQuotaModel.resetsIn(40000)),
                ]))
                return view
            },
            appKitWindowScene("fleet-empty", "机器与额度：还没有额度快照", windowTitle: "Machines and Quotas",
                              size: NSSize(width: 480, height: 600)) {
                let view = FleetQuotaContentView(frame: NSRect(x: 0, y: 0, width: 480, height: 600))
                view.apply(FleetPresentation(machines: [fleetSample.machines[0]]))
                return view
            },
            appKitWindowScene("schedules", "定时任务：失败、正常、停用、复用会话在跑", windowTitle: "Scheduled Tasks",
                              size: NSSize(width: 480, height: 600)) {
                schedules(ScheduledTasksListState(rows: [
                    scheduleRow("t1", "SaaS 告警巡检", "每 15 分钟 · 上次失败（退出码 1）", next: "14:45", failed: true),
                    scheduleRow("t2", "PR Monitor", "Hourly · demo-agent", next: "15:00"),
                    scheduleRow("t3", "周报草稿", "每周五 17:00 · 已停用", next: "周五", dimmed: true),
                    scheduleRow("t4", "发布巡检（复用会话）", "每 30 分钟 · 在跑", next: "15:30", loop: .running),
                ], loaded: true, timerActive: true, timerTitle: "On"))
            },
            appKitWindowScene("schedules-timer-off", "定时任务：系统定时器没开、还没有任务", windowTitle: "Scheduled Tasks",
                              size: NSSize(width: 480, height: 600)) {
                schedules(ScheduledTasksListState(rows: [], loaded: true, timerActive: false, timerTitle: "未开启"))
            },
            editorScene("schedules-editor", "定时任务编辑框：新建、Texo Agent（带权限）", draft: {
                var draft = ScheduleDraft(cwd: projectDir, workspace: "w1", now: Date(timeIntervalSince1970: 1_796_500_000))
                draft.title = "每天查看项目进展"
                draft.prompt = "看一下昨天合进 main 的改动，挑出需要我跟进的事，列成清单。"
                return draft
            }()),
            editorScene("schedules-editor-claude", "定时任务编辑框：Claude 界面版", draft: {
                var draft = ScheduleDraft(cwd: projectDir, workspace: "w1", now: Date(timeIntervalSince1970: 1_796_500_000))
                draft.agent = .claudeApp
                draft.title = "项目日报"
                draft.prompt = "整理今天的提交。"
                return draft
            }()),
            editorScene("schedules-editor-loop", "定时任务编辑框：复用会话、固定间隔、安全护栏", draft: {
                var draft = ScheduleDraft(cwd: projectDir, workspace: "", now: Date(timeIntervalSince1970: 1_796_500_000))
                draft.title = "发布巡检"
                draft.reuseLoop = true
                draft.frequency = .every
                draft.agent = .claude
                return draft
            }()),
            Scene(id: "confirm-archive-children", area: "Utility Window", title: "归档带子会话的父会话：确认框带「同时归档子会话」勾选框和运行态提示") { shooter in
                let parent = session("p1", "重构构建缓存管理", tool: "codex")
                let childBusy = session("c1", "补齐回归测试", "busy", tool: "claude")
                let childIdle = session("c2", "核对文档变更", tool: "codex")
                var pending = WorkspaceModel.SessionConfirmation(session: parent, action: .archive)
                pending.childSessions = [childBusy, childIdle]
                pending.archiveChildren = true
                var page = session("page", "回归测试", kind: .webPage(WebAddress.blank))
                page.parent = childBusy.id
                pending.pages.saved = [page]
                pending.pages.agentTabs = [childIdle.id: ["temporary"]]
                let extra = ArchiveConfirmationExtraView(pending: pending)
                let view = ConfirmSheetContentView(
                    title: pending.title,
                    message: pending.message,
                    action: pending.confirmLabel,
                    destructive: pending.isDestructive,
                    extra: extra,
                    onCancel: {},
                    onConfirm: {}
                )
                view.layoutSubtreeIfNeeded()
                let size = view.fittingSize
                let window = shooter.present(view, size: size)
                ProbeSupport.settle(0.4)
                shooter.capture(window)
                window.orderOut(nil)
            },
            newSessionScene("new-session-agents", "新建会话：Agent 与 Agent TUI"),
            newSessionScene("new-session-shift", "新建会话：Shift 选择 TUI", shift: true),
            newSessionScene("new-session-narrow", "新建会话：窄窗口", narrow: true),
            Scene(id: "confirm-uncommitted", area: "Utility Window", title: "归档还有代码没提交的会话：确认框先点名没提交的文件，按钮写「仍然归档」、标红") { shooter in
                var pending = WorkspaceModel.SessionConfirmation(
                    session: session("u1", "WebGL SDK Exception Support", tool: "codex"), action: .archive)
                pending.uncommitted = ["web/src/exception/report.ts", "web/src/exception/aggregate.ts",
                                       "web/test/exception.spec.ts", "README.md"].map { FileChange(path: $0, status: .modified) }
                let view = ConfirmSheetContentView(title: pending.title, message: pending.message, action: pending.confirmLabel,
                                                   onCancel: {}, onConfirm: {})
                view.layoutSubtreeIfNeeded()
                let size = view.fittingSize
                let window = shooter.present(view, size: size)
                ProbeSupport.settle(0.4)
                shooter.capture(window)
                window.orderOut(nil)
            },
            Scene(id: "confirm", area: "Utility Window", title: "确认框：回车是取消，删除是红字") { shooter in
                let folder = WorkspaceModel.FolderConfirmation(id: "alerts", name: "SaaS 告警", folders: 0, contents: 3)
                let view = ConfirmSheetContentView(title: folder.title, message: folder.message,
                                                   action: L10n.tr("Delete"), onCancel: {}, onConfirm: {})
                view.layoutSubtreeIfNeeded()
                let size = view.fittingSize
                let window = shooter.present(view, size: size)
                ProbeSupport.settle(0.4)
                shooter.capture(window)
                window.orderOut(nil)
            },
        ]
        return scenes
    }

    static func newSessionScene(_ id: String, _ title: String, shift: Bool = false, narrow: Bool = false) -> Scene {
        Scene(id: id, area: "Utility Window", title: title) { shooter in
            let model = WorkspaceModel()
            model.ignoreSyncedWorkspaceLayoutForProbe = true
            model.workspaces = Workspaces(list: [Workspace(id: "new-session", name: "Texo")])
            defer { model.omnibar.dismiss(); model.stop() }
            model.promptForNewSession(in: nil, program: .claudePanel)
            guard ProbeSupport.waitFor({ model.omnibar.window != nil }), let panel = model.omnibar.window else {
                shooter.failures.append("新建面板未打开")
                return
            }
            panel.delegate = nil
            panel.hidesOnDeactivate = false
            if narrow { panel.setContentSize(NSSize(width: 584, height: OmnibarController.size.height)) }
            model.omnibar.current?.setShiftDown(shift)
            panel.orderFrontRegardless()
            ProbeSupport.settle(0.4)
            shooter.capture(panel)
        }
    }


    static func chromeModel() -> WorkspaceModel {
        let here = [
            session("c1", "修复 nginx 限流配置", tool: "codex"),
            session("c2", "Approve Access to Project Folder", "waiting", tool: "codex", why: "Approval Required"),
            session("c3", "zsh", kind: .terminal),
        ]
        let there = [
            session("c4", "排查首屏缓慢", "waiting", tool: "claude", why: "Approval Required"),
            session("c5", "编译失败：Rust musl 链接", "exited", tool: "claude", code: 1),
        ]
        var layout = SidebarLayout()
        let folder = layout.addFolder(name: "Texo Client")
        let model = WorkspaceModel()
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.workspaces = Workspaces(list: [
            Workspace(id: "app", name: "App", layout: layout, members: Set(here.map(\.id))),
            Workspace(id: "infra", name: "Infra", members: Set(there.map(\.id))),
            Workspace(id: "sandbox", name: "Sandbox"),
        ])
        model.ingestForProbe(here + there)
        for id in ["c1", "c2"] {
            _ = model.layout.move(id, kind: .session, to: folder, index: 9, sessions: here.map(\.id))
        }
        return model
    }

    static func chromeScene(_ id: String, _ title: String,
                            prepare: @escaping @MainActor (WorkspaceModel, NSView) -> Void = { _, _ in }) -> Scene {
        Scene(id: id, area: "侧栏", title: title) { shooter in
            let model = chromeModel()
            let size = NSSize(width: 264, height: 560)
            let host = NSHostingView(rootView: SidebarView(model: model).environment(\.windowState, model.activeWindow)
                .background { if MacShell.glass { MacGlassBackground(radius: 0) } })
            host.frame = NSRect(origin: .zero, size: size)
            let window = shooter.present(host, size: size)
            ProbeSupport.settle(0.6)
            prepare(model, host)
            ProbeSupport.settle(0.8)
            shooter.capture(window)
            window.orderOut(nil)
        }
    }

    static var chromeScenes: [Scene] {
        [
            chromeScene("sidebar-chrome", "侧栏整列：顶栏、列表、工作区底栏（三个工作区、别处 2）"),
            chromeScene("sidebar-chrome-renaming", "侧栏整列：新建的工作区正在改名") { model, _ in
                model.renamingWorkspace = "com"
            },
            chromeScene("sidebar-chrome-filter", "侧栏整列：⌘F 过滤行开着") { model, _ in
                model.focusSearch()
            },
            chromeScene("sidebar-chrome-sorted", "侧栏整列：按最近排序，顶栏亮出漏斗") { model, _ in
                model.setSort(.recent, in: model.activeWindow)
            },
            chromeScene("sidebar-chrome-feedback", "侧栏整列：本机内存吃紧，底栏「需要处理」换成琥珀小胶囊") { model, _ in
                let here = model.workspaceID(of: model.activeWindow)
                model.feedback.report(source: "host-memory:local", scope: FeedbackScope(workspace: here),
                                      title: "本机内存不足", message: "可用内存 8%，新会话要求至少 10%。",
                                      diagnostics: "available=8% minimum=10%")
            },
            chromeScene("sidebar-chrome-hover-chip", "工作区底栏：悬停一颗不是当前的胶囊，浮出底色") { _, host in
                if let chip = host.descendants(WorkspaceChipView.self).last {
                    point(chip, at: CGPoint(x: chip.bounds.midX, y: chip.bounds.midY), enter: true)
                }
            },
            chromeScene("sidebar-chrome-hover-plus", "工作区底栏：悬停「＋」，底色浮出、加号变亮") { _, host in
                if let plus = host.descendants(WorkspaceBarView.self).first?.descendants(NativeCustomButton.self).first {
                    point(plus, at: CGPoint(x: plus.bounds.midX, y: plus.bounds.midY), enter: true)
                }
            },
        ]
    }


    private static func stageToolbarUpdate(_ model: WorkspaceModel, _ host: NSView, phase: MacAppUpdate.Phase = .ready) {
        model.appUpdate.stageForProbe(phase: phase, release: MacAppUpdate.Release(
            versionName: "2026.12.10", versionCode: 1_796_900_000,
            notes: "- 后台静默下载与校验完成\n- 自动清理旧暂存包与多余备份\n- 顶栏悬浮玻璃按钮点击直接安装重启",
            size: 192 * 1024 * 1024
        ), message: phase == .failed ? L10n.tr("Update failed. Try again.") : "")
        for bar in host.descendants(SessionTopBarNSView.self) {
            bar.syncUpdateControl()
        }
        host.layoutSubtreeIfNeeded()
    }

    private static func topbarUpdateScene(_ id: String, _ title: String, phase: MacAppUpdate.Phase = .ready,
                                          hover: Bool = false) -> Scene {
        Scene(id: id, area: "Main Window", title: title) { shooter in
            let model = WorkspaceModel()
            model.ignoreSyncedWorkspaceLayoutForProbe = true
            let item = session("u1", "修复 nginx 限流配置", tool: "codex")
            model.workspaces = Workspaces(list: [Workspace(id: "gallery", name: "设计验收", members: [item.id])])
            model.ingestForProbe([item])
            let size = NSSize(width: 720, height: 72)
            let container = Column(frame: NSRect(origin: .zero, size: size))
            container.fill = NSColor(AppTheme.canvas)
            let bar = SessionTopBarNSView(
                session: item,
                model: model,
                column: .left,
                openedChange: nil,
                remoteLabels: [:]
            )
            bar.windowState = model.activeWindow
            bar.frame = NSRect(x: 0, y: MacShell.detailTopInset, width: size.width, height: AppTheme.topBarHeight)
            container.addSubview(bar)
            let window = shooter.present(container, size: size)
            ProbeSupport.settle(0.4)
            stageToolbarUpdate(model, container, phase: phase)
            if hover, let button = container.descendants(NativeCustomButton.self).first(where: { $0.accessibilityIdentifier() == "toolbar-update-button" }) {
                point(button, at: CGPoint(x: button.bounds.midX, y: button.bounds.midY), enter: true)
            }
            ProbeSupport.settle(0.6)
            shooter.capture(window)
            window.orderOut(nil)
            model.stop()
        }
    }

    static var mainScenes: [Scene] {
        [
            Scene(id: "main", area: "Main Window", title: "主窗口整窗：顶栏、侧栏、对话区、右边的会话信息栏（含首次输入）一起看") { shooter in
                mainScene(shooter)
            },
            Scene(id: "main-session-menu-hover", area: "Main Window", title: "会话顶栏：悬停「⋯」菜单按钮") { shooter in
                mainScene(shooter, size: NSSize(width: 860, height: 640)) { _, host in
                    guard let bar = host.descendants(SessionTopBarNSView.self).first,
                          let menu = bar.descendants(NativeSessionMenuButtonView.self).first,
                          let button = menu.descendants(NativeCustomButton.self).first else {
                        preconditionFailure("找不到会话顶栏菜单按钮")
                    }
                    point(button, at: CGPoint(x: button.bounds.midX, y: button.bounds.midY), enter: true)
                }
            },
            Scene(id: "main-web", area: "Main Window", title: "浏览器顶栏 · 宽窗") { shooter in
                mainScene(shooter, select: "m9", size: NSSize(width: 1480, height: 740))
            },
            Scene(id: "main-web-profile", area: "Main Window", title: "浏览器顶栏 · 指定身份") { shooter in
                mainScene(shooter, select: "m10", size: NSSize(width: 1480, height: 740))
            },
            Scene(id: "main-web-takeover", area: "Main Window", title: "浏览器顶栏 · Agent 占用与接管") { shooter in
                mainScene(shooter, select: "m10", size: NSSize(width: 1480, height: 740), webOccupied: true)
            },
            Scene(id: "main-web-narrow", area: "Main Window", title: "浏览器顶栏 · 窄窗") { shooter in
                mainScene(shooter, select: "m9", size: NSSize(width: 860, height: 640))
            },
            Scene(id: "main-web-split", area: "Main Window", title: "浏览器顶栏 · 右栏") { shooter in
                mainScene(shooter, right: "m9", size: NSSize(width: 1180, height: 740))
            },
            Scene(id: "main-update-ready", area: "Main Window", title: "主窗口整窗：更新就绪，顶栏工具胶囊旁悬浮 macOS 26 玻璃更新圆钮") { shooter in
                mainScene(shooter) { model, host in
                    stageToolbarUpdate(model, host, phase: .ready)
                }
            },
            topbarUpdateScene("topbar-update-ready", "顶栏更新按钮：更新就绪，工具胶囊左侧独立 Liquid Glass 圆钮 + 强调色下载符号", phase: .ready),
            topbarUpdateScene("topbar-update-hover", "顶栏更新按钮：悬停玻璃圆钮，柔和圆形高光反馈", phase: .ready, hover: true),
            topbarUpdateScene("topbar-update-installing", "顶栏更新按钮：点击直接安装并重启，玻璃圆钮内显示旋转进度环", phase: .installing),
            topbarUpdateScene("topbar-update-failed", "顶栏更新按钮：安装失败，语义红色重试图标可一键重试", phase: .failed),
            Scene(id: "main-split", area: "Main Window", title: "主窗口开右栏：左边对话、右边另一条 agent 会话") { shooter in
                mainScene(shooter, right: "m2", size: NSSize(width: 1480, height: 740))
            },
            Scene(id: "main-pinned", area: "Main Window", title: "主窗口右栏常驻一份 TODO（浮动外观里右栏是浮卡、信息栏只留细线）") { shooter in
                mainScene(shooter, right: "m7", size: NSSize(width: 1480, height: 740))
            },
            Scene(id: "main-pinned-narrow", area: "Main Window", title: "主窗口右栏常驻 TODO、窗口窄：信息栏让出来") { shooter in
                mainScene(shooter, right: "m7", size: NSSize(width: 1180, height: 740))
            },
            Scene(id: "main-pinned-narrow-inspector", area: "Main Window", title: "主窗口右栏常驻 TODO、窗口窄、点开信息栏：以圆角浮卡叠在左栏右侧") { shooter in
                mainScene(shooter, right: "m7", size: NSSize(width: 1180, height: 740), floatingInspector: true)
            },
            Scene(id: "main-terminal", area: "Main Window", title: "主窗口选中终端会话（出图进程没有 broker，终端区是占位）") { shooter in
                mainScene(shooter, select: "m5")
            },
            Scene(id: "main-tui-agent", area: "Main Window", title: "主窗口选中 TUI Agent 会话：顶栏开关、终端区与右侧会话信息栏") { shooter in
                mainScene(shooter, select: "m8")
            },
            Scene(id: "main-tui-agent-narrow-inspector", area: "Main Window", title: "主窗口窄时选中 TUI Agent、点开信息栏：悬浮卡片盖在终端右侧，终端照用整宽") { shooter in
                mainScene(shooter, select: "m8", size: NSSize(width: 860, height: 640), floatingInspector: true)
            },
            Scene(id: "main-narrow", area: "Main Window", title: "主窗口最窄：信息栏让出来，对话和输入框用整宽") { shooter in
                mainScene(shooter, size: NSSize(width: 860, height: 640))
            },
            Scene(id: "main-narrow-inspector", area: "Main Window", title: "主窗口最窄、点开信息栏：信息栏变成面板内右侧悬浮卡片，不挤窄对话") { shooter in
                mainScene(shooter, size: NSSize(width: 860, height: 640), floatingInspector: true)
            },
        ]
    }

    @MainActor
    static func galleryTodoFile() -> String {
        let dir = ProbeSupport.probeScratch("gallery-pinned")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("TODO.md")
        try? """
        # TODO

        - [x] 迁移异常报告到 OSS 流程
        - [ ] PR 671 双审汇总
        - [ ] 周报：Token 用量
        - [ ] Flash 主控试跑一单
        - [ ] 额度面板接入

        ## 本周

        - 侧栏 macOS 26 玻璃真机验收
        - 常驻栏样式

        ### 下周

        - 设计规范收尾
        """.write(to: file, atomically: true, encoding: .utf8)
        return file.path
    }

    @MainActor
    static func mainScene(_ shooter: Shooter, select: String = "m3", right: String? = nil,
                          size: NSSize = NSSize(width: 1180, height: 740),
                          floatingInspector: Bool = false, webOccupied: Bool = false,
                          prepare: (@MainActor (WorkspaceModel, NSView) -> Void)? = nil) {
        var sessions = [
            session("m1", "重构侧栏为纯 AppKit", "busy", tool: "claude"),
            session("m2", "Approve Access to Project Folder", "waiting", tool: "codex", why: "Approval Required"),
            session("m3", "修复 nginx 限流配置", tool: "codex"),
            session("m4", "编译失败：Rust musl 链接", "exited", tool: "claude", code: 1),
            session("m5", "zsh", kind: .terminal),
            session("m6", "迁移方案.md", kind: .fileAt("/Users/demo/迁移方案.md")),
        ]
            + (right == "m7" ? [session("m7", "TODO.md", kind: .fileAt(galleryTodoFile()))] : [])
            + (select == "m9" || right == "m9" ? [session("m9", "Example", kind: .webPage(WebAddress.blank))] : [])
            + (select == "m8" ? [session("m8", "Codex TUI · PR 审查", "busy", tool: "codex", kind: .codex)] : [])
        var layout = SidebarLayout()
        let folder = layout.addFolder(name: "Texo Client")
        layout.setPriority(.high, for: "m4")
        let model = WorkspaceModel()
        if select == "m10" {
            let work = WebProfile(id: UUID(uuidString: "03000000-0000-4000-8000-000000000001")!, name: "Work")
            model.settings.webProfiles = [work]
            let record = #"{"id":"m10","kind":"web","url":"about:blank","title":"Example","state":"idle","profile":"\#(work.token)","liveness":"restorable"}"#
            sessions.append(try! JSONDecoder().decode(Session.self, from: Data(record.utf8)))
        }
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.workspaces = Workspaces(list: [Workspace(id: "gallery", name: "设计验收", layout: layout,
                                                       members: Set(sessions.map(\.id)))])
        model.ingestForProbe(sessions)
        for id in ["m1", "m2", "m3"] {
            _ = model.layout.move(id, kind: .session, to: folder, index: 9, sessions: sessions.map(\.id))
        }
        let stream = AgentStreamModel(probeSessionID: "m3", agentTool: "codex", connection: Wire())
        model.paneCoordinator.agents["m3"] = stream
        for line in started + [
            #"{"type":"user_message","seq":3,"text":"把 /watch 页的爬虫限流从按来源改成按并发，limit_conn 6。"}"#,
            #"{"type":"turn_started","seq":4,"model":"gpt-6-astra"}"#,
            #"{"type":"assistant_delta","seq":5,"text":"先看一下现在的限流配置。"}"#,
            #"{"type":"tool_requested","seq":6,"call_id":"c1","name":"shell","summary":"grep -n 'limit_' demo.conf"}"#,
            #"{"type":"tool_started","seq":7,"call_id":"c1"}"#,
            #"{"type":"tool_completed","seq":8,"call_id":"c1","success":true,"output":"12: limit_req_zone","display":"12: limit_req_zone"}"#,
            #"{"type":"assistant_delta","seq":9,"text":"改好了，`nginx -t` 通过。\n\n### 改了什么\n\n- `limit_req` 的 burst 从 20 调到 50"}"#,
            #"{"type":"turn_completed","seq":10}"#,
        ] { stream.ingestForProbe(line) }
        let other = AgentStreamModel(probeSessionID: "m2", agentTool: "codex", connection: Wire())
        model.paneCoordinator.agents["m2"] = other
        for line in started + [
            #"{"type":"user_message","seq":3,"text":"把项目目录加进白名单。"}"#,
            #"{"type":"assistant_delta","seq":4,"text":"要读 /etc/nginx，需要你批准一下。"}"#,
        ] { other.ingestForProbe(line) }
        model.select(DragPayload.session(select).text, in: model.activeWindow)
        if let right, let session = model.session(withID: right) {
            model.pinToRightColumn(session, in: model.activeWindow)
        }
        let host = NSHostingView(rootView: RootView(model: model))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 80, y: 80), size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        ProbeSupport.settle(1.0)
        prepare?(model, host)
        if let web = model.session(withID: select == "m10" ? "m10" : "m9") {
            model.prepareWebPane(for: web)
            window.makeFirstResponder(nil)
            model.webPane(for: web)?.address = "www.example.com"
            if webOccupied, let pane = model.webPane(for: web) {
                let store = model.browserEnvironments
                do {
                    let env = try store.register(name: "Example", session: web.id, profile: pane.profile,
                                                 engine: pane.engine.rawValue, created: web.createdAt)
                    try store.bind(actor: "m3", environment: env.id)
                    _ = try store.acquire(env.id, actor: "m3", seconds: 60, now: Date().timeIntervalSince1970 * 1000)
                } catch {
                    preconditionFailure("浏览器占用场景初始化失败：\(error)")
                }
            }
            ProbeSupport.settle(0.3)
        }
        if floatingInspector {
            AgentInspectorPreference.shared.floatingTarget = AgentInspectorFloatingTarget(
                windowID: model.activeWindow.id,
                column: .left,
                sessionID: select
            )
            host.layoutSubtreeIfNeeded()
        }
        ProbeSupport.settle(0.6)
        shooter.capture(window)
        AgentInspectorPreference.shared.dismissFloating()
        window.orderOut(nil)
        stream.detach()
        other.detach()
        for pane in model.paneCoordinator.terminals.values { pane.detach() }
        model.stop()
    }
}

private struct GalleryPeekBackdropPage: View {
    let sidebar: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(0 ..< 9, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 3).fill(AppTheme.mutedText.opacity(0.28))
                        .frame(width: CGFloat(96 + (i % 3) * 34), height: 8)
                }
            }
            .padding(.top, 56).padding(.horizontal, 18)
            .frame(width: sidebar).frame(maxHeight: .infinity, alignment: .top)
            .background(AppTheme.sidebar)
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Capsule().fill(AppTheme.surface).frame(width: 380, height: 24)
                    Spacer()
                }
                .padding(.horizontal, 14).frame(height: AppTheme.topBarHeight).background(AppTheme.canvas)
                Rectangle().fill(AppTheme.hairline).frame(height: 1)
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(0 ..< 14, id: \.self) { i in
                        RoundedRectangle(cornerRadius: MacRadius.small).fill(AppTheme.text.opacity(0.13))
                            .frame(width: CGFloat(220 + (i % 4) * 120), height: 11)
                    }
                }
                .padding(32).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(AppTheme.canvas)
            }
        }
        .ignoresSafeArea()
    }
}

@MainActor
private final class MenuShot: NSObject {
    private let menu: NSMenu
    private let keys: [(UInt16, Int)]
    private let shoot: () -> Void

    init(menu: NSMenu, keys: [(UInt16, Int)], shoot: @escaping () -> Void) {
        self.menu = menu
        self.keys = keys
        self.shoot = shoot
    }

    func schedule() {
        perform(#selector(navigate), with: nil, afterDelay: 0.5, inModes: [.common])
        perform(#selector(finish), with: nil, afterDelay: 1.4, inModes: [.common])
    }

    @objc private func navigate() {
        for (code, scalar) in keys {
            let text = UnicodeScalar(scalar).map { String(Character($0)) } ?? " "
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                                            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) {
                NSApp.postEvent(event, atStart: false)
            }
        }
    }

    @objc private func finish() {
        shoot()
        menu.cancelTrackingWithoutAnimation()
    }
}


@MainActor
extension UIGallery {
    static func menuModel() -> WorkspaceModel {
        let sessions = [
            session("m1", "重构侧栏为纯 AppKit", "busy", tool: "claude"),
            session("m2", "Approve Access to Project Folder", "waiting", tool: "codex", why: "Approval Required"),
            session("m3", "修复 nginx 限流配置", tool: "codex"),
            session("m4", "编译失败：Rust musl 链接", "exited", tool: "claude", code: 1),
            session("m5", "zsh", kind: .terminal),
        ]
        var layout = SidebarLayout()
        let folder = layout.addFolder(name: "Texo Client")
        layout.setPriority(.high, for: "m4")
        let model = WorkspaceModel()
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.workspaces = Workspaces(list: [Workspace(id: "gallery", name: "设计验收", layout: layout,
                                                       members: Set(sessions.map(\.id)))])
        model.ingestForProbe(sessions)
        for id in ["m1", "m2", "m3"] {
            _ = model.layout.move(id, kind: .session, to: folder, index: 9, sessions: sessions.map(\.id))
        }
        return model
    }

    static func menuShot(_ shooter: Shooter, suffix: String = "", keys: [(UInt16, Int)] = [],
                         size: NSSize = NSSize(width: 560, height: 640),
                         make: (WorkspaceModel, WindowState) -> NSMenu) {
        let model = menuModel()
        let host = Column(frame: NSRect(origin: .zero, size: size))
        host.fill = SidebarInk.canvas
        let chip = NativeCustomButton(frame: NSRect(x: 24, y: 16, width: 120, height: 26))
        chip.titleText = "⋯"
        chip.shapeStyle = .capsule
        chip.borderStroke = NSColor(AppTheme.hairline)
        chip.borderWidth = 1
        chip.horizontalPadding = 10
        host.addSubview(chip)
        let window = shooter.present(host, size: size)
        ProbeSupport.settle(0.4)
        let menu = make(model, model.activeWindow)
        let steps = MenuShot(menu: menu, keys: keys) {
            shooter.capture(screen: window.frame, suffix: suffix)
        }
        steps.schedule()
        menu.popUp(positioning: nil, at: NSPoint(x: chip.frame.minX, y: chip.frame.maxY + 4), in: host)
        ProbeSupport.settle(0.3)
        window.orderOut(nil)
        model.stop()
    }

    static var menuScenes: [Scene] {
        [
            Scene(id: "menu-session", area: "Menus", title: "对话区顶栏 ⋯ 会话菜单（参考样式）：会话 / 标记 / 移动 / 危险操作四段，段标题、纯文字条目、子菜单箭头") { shooter in
                menuShot(shooter) { model, window in
                    guard let session = model.session(withID: "m3") else { return NSMenu() }
                    return NativeSessionMenuBuilder.makeMenu(session: session, model: model, window: window)
                }
            },
            Scene(id: "menu-workspace", area: "Menus", title: "工作区胶囊右键菜单：Workspace / Danger Zone 两段") { shooter in
                menuShot(shooter) { model, _ in
                    guard let workspace = model.workspaces.list.first else { return NSMenu() }
                    return WorkspaceMenus(model: model, confirmDelete: { _ in }).menu(for: workspace)
                }
            },
            Scene(id: "menu-sidebar-row", area: "Menus", title: "侧栏会话行右键菜单：会话 / 标记 / 移动 / 危险操作四段，状态与优先级收进子菜单") { shooter in
                menuShot(shooter) { model, window in
                    let item = row(session("m3", "修复 nginx 限流配置", tool: "codex"))
                    return SidebarNativeMenus.menu(for: item, model: model, window: window) ?? NSMenu()
                }
            },
            Scene(id: "menu-sidebar-group", area: "Menus", title: "侧栏分组右键菜单：分组 / 标记 / 目录 / 移动 / 危险操作五段，网页身份收进子菜单") { shooter in
                menuShot(shooter) { model, window in
                    guard let folder = model.layout(in: window).folders.first
                        ?? model.workspaces.list.first?.layout.folders.first else { return NSMenu() }
                    let item = SidebarNativeItem.row(SidebarRowSnapshot(
                        row: Tree.Row(node: .folder(folder, children: []), depth: 0), note: "", showsOpenedChange: false,
                        selected: false, changeCount: 0, pendingCount: 0, expanded: false, inRightColumn: false,
                        session: nil, machineLabel: nil, folder: SidebarRowSnapshot.FolderBits.empty))
                    return SidebarNativeMenus.menu(for: item, model: model, window: window) ?? NSMenu()
                }
            },
            Scene(id: "menu-task", area: "Menus", title: "侧栏任务行右键菜单：派单 / 打开 / 危险操作三段") { shooter in
                menuShot(shooter) { model, window in
                    let task = ControlPlaneTask(entityId: "t1", workspace: "gallery", title: "把弹出菜单统一成原生风格",
                                                prompt: "", status: .queued, priority: 1, sessionId: "m3",
                                                createdMs: 1_700_000_000_000, updatedMs: 1_700_000_000_000)
                    return ControlPlaneSidebarProjection.taskMenu(for: task, model: model, window: window)
                }
            },
            Scene(id: "menu-creation", area: "Menus", title: "侧栏空白处右键「新建」菜单：一段，保留区分新建类型的图标") { shooter in
                menuShot(shooter) { model, window in
                    SidebarNativeMenus.creationMenu(model: model, folder: nil, window: window)
                }
            },
            Scene(id: "menu-filter", area: "Menus", title: "侧栏顶栏排序/筛选菜单：Sort / Filter 两段") { shooter in
                menuShot(shooter) { model, window in
                    SidebarFilterMenu(model: model, window: window, snap: model.topBarSnapshot(in: window)).menu()
                }
            },
        ]
    }
}
