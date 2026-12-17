import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=omnibar app/.build/debug/Context
/// ```
///
///
///
enum OmnibarProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }


        let tracker = ProbeSupport.fakeSession(
            id: "tracker", socket: "/tmp/o.sock", pid: 1,
            kind: .webPage("https://issues.example.com/bugs"), title: "Tracker Bugs", createdAt: 100
        )
        let docs = ProbeSupport.fakeSession(
            id: "docs", socket: "/tmp/o.sock", pid: 1,
            kind: .webPage("https://docs.example.com/spec/1"), title: "Design Spec", createdAt: 200
        )
        let shell = ProbeSupport.fakeSession(
            id: "shell", socket: "/tmp/o.sock", pid: 1, kind: .terminal, title: "Build track",
            createdAt: 300
        )
        guard let tracker, let docs, let shell else {
            check(false, "造得出假会话", "fakeSession 解码失败")
            return false
        }

        var settings = AppSettings()
        let work = settings.addWebProfile(name: "工作")
        let context = Omnibar.Context(
            sessions: [tracker, docs, shell], settings: settings, inherited: work.token
        )

        let bar = Omnibar(context: context, folder: "f1")

        bar.query = "github.com"
        check(
            bar.rows.first == .open(url: "https://github.com", display: "github.com"),
            "敲一个域名，第一条就是「打开」",
            "第一条是 \(describe(bar.rows.first))"
        )
        bar.query = "localhost:3000"
        check(
            bar.rows.first == .open(url: "http://localhost:3000", display: "localhost:3000"),
            "本机地址补的是 http，而且照样排第一",
            "第一条是 \(describe(bar.rows.first))"
        )

        bar.query = "track"
        let ids = bar.rows.map(rowID)
        check(
            ids == ["session:tracker", "session:shell", "open:https://track"],
            "敲一个词：先列开着的 tab，「打开」垫底",
            "列出来的是 \(ids)"
        )
        check(
            bar.rows.first == .switchTo(tracker),
            "名字开头命中的排在中间命中的前面",
            "第一条是 \(describe(bar.rows.first))"
        )

        bar.query = "docs.example"
        check(
            bar.rows.map(rowID).contains("session:docs"),
            "按地址也搜得到那个 tab",
            "只列出了 \(bar.rows.map(rowID))"
        )


        bar.query = "审批"
        check(bar.rows.map(rowID).contains("go:controlPlane") == (BuildEdition.current == .internal),
              "命令面板只在开发版显示任务与审批", "列出了 \(bar.rows.map(rowID))")
        bar.query = "定时"
        check(bar.rows.map(rowID).contains("go:scheduledTasks"), "敲「定时」列出定时任务",
              "只列出了 \(bar.rows.map(rowID))")
        bar.query = "dwd"
        check(bar.rows.first.map(rowID) == "go:inbox", "拼音首字母 dwd 第一条就是等我的",
              "第一条是 \(describe(bar.rows.first))")
        check(bar.run() == .go(.inbox), "回车去等我的", "\(String(describing: bar.run()))")
        bar.query = "jh"
        check(!bar.rows.map(rowID).contains("go:restore"), "没有可接回的对话时不列「接回」",
              "列出了 \(bar.rows.map(rowID))")


        let empty = Omnibar(context: context, folder: nil)
        check(
            empty.rows == (empty.creationGroups[0].choices + empty.creationGroups[2].choices).map(Omnibar.Row.create),
            "什么都没敲：直接列出可见创建选项，不堆最近标签页",
            "列出来的是 \(empty.rows.map(rowID))"
        )
        check(empty.run() == nil, "空网址不触发隐藏的创建或标签页切换")

        let pairs = empty.creationGroups[0].choices
        check(Set(pairs.compactMap(\.tui)) == Set(empty.creationGroups[1].choices),
              "行尾入口不遗漏、不串用菜单的 TUI 程序")
        let children = Omnibar(context: .init(agentsOnly: true), folder: nil, creation: .program(.claudePanel))
        check(children.rows == pairs.map(Omnibar.Row.create), "子会话只列 Agent，不带工具入口")
        for (i, choice) in pairs.enumerated() {
            children.highlight(i)
            guard case let .program(terminal) = choice.tui else {
                check(false, "缺少对应 TUI：\(choice.name)")
                continue
            }
            check(terminal.tuiName == choice.name && children.run() == children.action(for: choice)
                  && children.run(useTUI: true) == .create(program: terminal, cwd: children.normalizedDirectory),
                  "\(choice.name) 回车走界面版，Shift 回车走同品牌 TUI")
        }
        let direct = Omnibar(context: context, folder: nil, creation: .program(.claudeInteractive))
        check(direct.run() == direct.action(for: .program(.claudeInteractive)), "显式指定 TUI 不退回界面版")

        var homed = settings
        homed.homePage = "example.com"
        let withHome = Omnibar(
            context: Omnibar.Context(sessions: [tracker], settings: homed), folder: nil
        )
        check(
            withHome.run() == .open(url: "https://example.com", profile: .inherit),
            "配过默认页面：什么都不敲、直接回车就开它",
            "回车得到的是 \(String(describing: withHome.run()))"
        )


        let launcher = Omnibar(context: .init(machines: [
            .init(remote: nil, label: "本机", home: "/Users/test", directory: "/Users/test/project"),
            .init(remote: "core", label: "服务器", home: "/home/test", directory: "/srv/project"),
            .init(remote: "ssh", label: "SSH", home: "/home/ssh", directory: "/srv/ssh", allowsWeb: false),
        ], settings: settings), folder: "f1", creation: .program(.codexPanel))
        check(launcher.run() == .create(program: .codexPanel, cwd: "/Users/test/project"),
              "新建浮层首行创建所选 Agent，带上继承目录")
        launcher.directory = "~/my project"
        check(launcher.run() == .create(program: .codexPanel, cwd: "/Users/test/my project"),
              "本机 ~ 按本机家目录展开，并保留路径内的空格")
        launcher.selectMachine("core")
        check(launcher.directory == "/srv/project", "换远端使用远端目录，不携带本机输入")
        launcher.directory = "~/repo"
        check(launcher.run() == .create(program: .codexPanel, cwd: "/home/test/repo"),
              "远端 ~ 按远端家目录展开")
        launcher.selectMachine(nil)
        check(launcher.directory == "~/my project", "切回本机仍保留本机目录草稿")
        launcher.directory = "relative/repo"
        check(!launcher.directoryIsValid && launcher.run() == nil, "相对路径不能误建到错误目录")
        launcher.resetDirectory()
        check(launcher.directory == "/Users/test/project" && !launcher.hasDirectoryOverride,
              "还原恢复当前机器的继承目录")
        launcher.directory = "  "
        check(launcher.run() == .create(program: .codexPanel, cwd: nil), "留空仍走原有默认目录链")
        launcher.creation = .program(.shell)
        check(launcher.run() == .create(program: .shell, cwd: nil), "终端复用同一套目录参数")
        launcher.creation = .group
        check(launcher.run() == .group && !launcher.showsDirectory, "新建分组入口保留")
        launcher.creation = .openFolder
        check(launcher.run() == .openFolder, "打开文件夹入口保留")
        launcher.creation = .openTextFile
        check(launcher.run() == .openTextFile, "打开文本或 Markdown 文件入口保留")
        launcher.creation = .program(.ctxAgent)
        launcher.query = "github.com"
        check(launcher.run() == .open(url: "https://github.com", profile: .inherit),
              "新建 Agent 浮层也可以直接输入网址打开网页")
        launcher.editingDirectory = true
        check(launcher.run() == .create(program: .ctxAgent, cwd: nil),
              "目录框回车确认 Agent，不执行搜索框中残留的网址")
        launcher.editingDirectory = false
        launcher.selectMachine("ssh")
        launcher.creation = .web
        check(launcher.rows.isEmpty, "SSH 机器不能绕过远程网页的连接要求")
        launcher.creation = .program(.ctxAgent)
        launcher.query = ""
        check(launcher.run() == .create(program: .ctxAgent, cwd: "/srv/ssh"),
              "SSH 机器仍可创建 Agent")
        for program in [WorkspaceModel.NewSessionProgram.claudePanel, .claudeInteractive] {
            check(launcher.creationChoices.contains(.program(program))
                  && launcher.action(for: .program(program)) == .create(program: program, cwd: "/srv/ssh"),
                  "远端新建保留所选的 \(program.label) 和工作目录")
        }

        check(launcher.creationChoices.contains(.program(.grokPanel))
              && launcher.creationChoices.contains(.web)
              && launcher.creationChoices.contains(.openFolder)
              && launcher.creationChoices.contains(.openTextFile),
              "原生 Agent、TUI、网页、文件夹和文本/Markdown 文件均直接可选")
        launcher.query = "github.com"
        check(launcher.action(for: .program(.codexPanel)) == .create(program: .codexPanel, cwd: "/srv/ssh"),
              "直接点击 Agent 使用当前目录，不执行输入框中的网址")
        launcher.directory = "relative/path"
        check(launcher.action(for: .program(.shell)) == nil, "直接新建也阻止无效目录")
        check(launcher.action(for: .web) == nil, "点击网页先输入地址，不创建空白标签")
        check(launcher.action(for: .openFolder) == .openFolder
              && launcher.action(for: .openTextFile) == .openTextFile
              && launcher.action(for: .group) == .group,
              "文件夹、文本/Markdown 文件与分组也能直接打开或创建")

        let offline = Omnibar(context: .init(machines: [
            .init(remote: nil, label: "本机", home: "/Users/test", directory: "/Users/test/project"),
            .init(remote: "offline", label: "另一台机器", home: "", directory: "", isAvailable: false, status: "未连接"),
        ]), folder: nil, remote: "offline", creation: .program(.codexPanel))
        check(offline.machines.count == 2 && offline.action(for: .program(.codexPanel)) == nil,
              "未连接机器仍列出，但不能向它发送创建请求")
        offline.selectMachine(nil)
        offline.selectMachine("offline")
        check(offline.remote == nil, "未连接机器不能覆盖当前可用机器的选择")

        let filtered = Omnibar(context: context, folder: nil, creation: .program(.ctxAgent))
        filtered.query = "codex"
        check(filtered.rows == [.create(.program(.codexPanel))] && filtered.selectedTUI == .program(.codex),
              "输入 Agent 名字只列相关创建项，区分面板与 TUI")
        filtered.query = "claude"
        check(filtered.rows == [.create(.program(.claudePanel))] && filtered.selectedTUI == .program(.claudeInteractive),
              "搜索 Claude 同时给出界面版和 TUI")
        filtered.query = "claude tui"
        check(filtered.rows == [.create(.program(.claudeInteractive))] && filtered.selectedTUI == nil
              && filtered.run() == .create(program: .claudeInteractive, cwd: filtered.normalizedDirectory),
              "搜索 Claude TUI 只匹配终端版")
        for (keyword, newDocument) in [("markdown", true), ("md", true), ("txt", false)] {
            filtered.query = keyword
            let expected: [Omnibar.Row] = [.create(.openTextFile)] + (newDocument ? [.go(.newDocument)] : [])
            check(filtered.rows == expected,
                  "搜索「\(keyword)」匹配打开文本或 Markdown 文件入口" + (newDocument ? "，并列出新建文档" : ""),
                  "实际列出了 \(filtered.rows.map(rowID))")
        }
        filtered.query = "codex"
        check(filtered.run(useTUI: true) == .create(program: .codex, cwd: filtered.normalizedDirectory),
              "搜索结果的回车与可见高亮一致")
        filtered.query = ""
        filtered.highlight(filtered.rows.firstIndex(of: .create(.program(.codexPanel)))!)
        filtered.directory = "/tmp/selected-agent"
        filtered.editingDirectory = true
        check(filtered.run() == .create(program: .codexPanel, cwd: "/tmp/selected-agent"),
              "目录框修改不把已高亮的 Codex 偷换为默认 Agent")


        check(
            bar.profileName == "工作" && bar.resolvedToken == work.token,
            "默认跟着分组推出来的那份身份",
            "牌子上写的是 \(bar.profileName)"
        )
        bar.profile = .explicit(nil)
        check(
            bar.profileName == AppSettings.defaultWebProfileName && bar.resolvedToken == nil,
            "明确挑「默认」压得过分组推出来的那份",
            "牌子上写的是 \(bar.profileName)"
        )
        bar.query = "github.com"
        check(
            bar.run() == .open(url: "https://github.com", profile: .explicit(nil)),
            "回车带出去的身份就是挑的那份",
            "回车得到的是 \(String(describing: bar.run()))"
        )


        bar.query = "tap"
        bar.move(-1)
        check(bar.index == 0, "已经在第一行，再往上不动", "跑到了第 \(bar.index) 行")
        bar.move(1)
        bar.move(1)
        bar.move(1)
        bar.move(1)
        check(
            bar.index == bar.rows.count - 1,
            "一路往下按停在最后一行，不回绕",
            "停在第 \(bar.index) 行，一共 \(bar.rows.count) 行"
        )
        bar.query = "issues.example.com"
        check(bar.index == 0, "改了输入，高亮回到第一行", "还停在第 \(bar.index) 行")


        ok = window(check: check) && ok
        return ok
    }

    @MainActor
    private static func window(check: (Bool, String, @autoclosure () -> String) -> Void) -> Bool {
        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        model.workspaces = Workspaces(list: [Workspace(id: "omnibar", name: "栏")])
        model.settings.homePage = ""

        let parent = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1000, height: 700),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        parent.contentView = NSHostingView(rootView: RootView(model: model))
        parent.makeKeyAndOrderFront(nil)
        ProbeSupport.settle(0.2)
        defer { parent.orderOut(nil) }

        let keyboardRequests = ASCIIKeyboard.requests
        model.promptForNewSession(in: nil)
        check(model.omnibar.window == nil, "新建按钮先返回，不在按钮事件里创建窗口", "提前创建了窗口")
        model.omnibar.dismiss()
        ProbeSupport.settle(0.1)
        check(model.omnibar.window == nil, "取消尚未展示的新建请求后不迟到弹窗", "取消后仍打开")
        model.promptForWebSession(in: nil)
        ProbeSupport.settle(0.4)

        guard let panel = model.omnibar.window as? OmnibarPanel, let state = model.omnibar.current
        else {
            check(false, "⌘⇧T 摆得出那条栏", "压根没摆出来")
            return false
        }

        check(
            panel.parent === parent,
            "它是主窗的 child window —— 主窗动它跟着动",
            "爹是 \(String(describing: panel.parent))"
        )
        //
        check(
            parent.childWindows?.contains(panel) == true && panel.isVisible,
            "真的摆出来了，而且在主窗的孩子列表里 —— 孩子永远画在爹上面",
            "childWindows=\(parent.childWindows?.count ?? 0) visible=\(panel.isVisible)"
        )
        check(panel.isKeyWindow, "它是 key window —— 不然就是个打不进字的框", "key window 是别人")

        check(
            panel.frame.width == OmnibarController.size.width && panel.frame.width < parent.frame.width,
            "单行面板展开到 752 点内容宽，仍处于来源窗口内",
            "panel=\(panel.frame) parent=\(parent.frame)"
        )
        check(
            parent.frame.contains(panel.frame),
            "面板完整留在来源窗口内，不沉到窗口底部",
            "panel=\(panel.frame) parent=\(parent.frame)"
        )
        check(
            panel.firstResponder is NSTextView,
            "光标落在输入框里，不用先点一下",
            "first responder 是 \(type(of: panel.firstResponder))"
        )
        check(
            ASCIIKeyboard.requests > keyboardRequests,
            "焦点进了框，键盘跟着被要求切成英文",
            "engage() 一次都没被叫（计数停在 \(ASCIIKeyboard.requests)）"
        )

        send("a", keyCode: 0, to: panel)
        ProbeSupport.settle(0.2)
        check(!state.query.isEmpty, "敲的字真的落进了输入框", "输入框里还是空的")

        state.query = "e"
        let rows = state.rows.count
        send("", keyCode: 125, to: panel)  // ↓
        check(
            state.index == min(1, rows - 1),
            "↓ 走到下一行，没被输入框吃掉",
            "一共 \(rows) 行，停在第 \(state.index) 行"
        )
        send("", keyCode: 126, to: panel)  // ↑
        check(state.index == 0, "↑ 走回上一行", "停在第 \(state.index) 行")

        send("", keyCode: 53, to: panel)
        ProbeSupport.settle(0.2)
        check(model.omnibar.window == nil, "Esc 收得回去", "栏还在屏幕上")
        check(model.sessions.isEmpty, "敲一半反悔，侧边栏里不留残渣", "多出了 \(model.sessions.count) 条会话")

        model.promptForNewSession(in: nil)
        ProbeSupport.settle(0.2)
        guard let creationState = model.omnibar.current else { return false }
        creationState.query = ""
        if let window = model.omnibar.window as? OmnibarPanel {
            let handle = window.onKey
            var captured: OmnibarPanel.Key?
            window.onKey = { captured = $0 }
            send("\r", keyCode: 36, to: window, flags: .shift)
            check(captured == .runTUI, "主键盘 Shift 回车触发行尾动作", "未触发 TUI")
            send("\r", keyCode: 76, to: window)
            check(captured == .run, "小键盘回车仍为默认动作", "未触发默认动作")
            window.onKey = handle
        }
        let focusRequests = creationState.queryFocusRequests
        let samePanel = model.omnibar.window
        model.omnibar.create(.web)
        ProbeSupport.settle(0.2)
        check(model.omnibar.window === samePanel && creationState.creation == .web,
              "点网页保留同一面板，不先创建空白标签", "浮层被关闭或替换")
        check(creationState.queryFocusRequests > focusRequests && creationState.run() == nil,
              "网页入口请求顶部输入焦点，空地址回车无副作用", "未请求焦点或空地址会执行")
        model.omnibar.dismiss()

        model.promptForNewSession(in: nil)
        model.promptForWebSession(in: nil)
        ProbeSupport.settle(0.2)
        check(model.omnibar.current?.creation == .web, "连续打开只展示最后一次浮层请求", "旧请求覆盖了新请求")
        model.omnibar.dismiss()
        model.promptForNewSession(in: nil)
        parent.orderOut(nil)
        ProbeSupport.settle(0.2)
        check(model.omnibar.window == nil, "来源窗口关闭后不迟到打开新建浮层", "关闭后仍展示")

        return true
    }

    ///
    /// ```sh
    /// ```
    ///
    @MainActor
    static func shot() -> Bool {
        let tracker = ProbeSupport.fakeSession(
            id: "tracker", socket: "/tmp/o.sock", pid: 1,
            kind: .webPage("https://issues.example.com/bugs/list"), title: "Tracker Bugs", createdAt: 100
        )
        let docs = ProbeSupport.fakeSession(
            id: "docs", socket: "/tmp/o.sock", pid: 1,
            kind: .webPage("https://docs.example.com/spec/sdk"), title: "SDK 1.5 Spec",
            createdAt: 200
        )
        guard let tracker, let docs else { print("✗ 造不出假会话"); return false }

        var settings = AppSettings()
        let work = settings.addWebProfile(name: "工作")
        settings.addWebProfile(name: "个人")
        let bar = Omnibar(
            context: Omnibar.Context(sessions: [tracker, docs], machines: [
                .init(remote: nil, label: "本机", home: "/Users/demo", directory: "/Users/demo/projects/sample"),
                .init(remote: "worker-node", label: "worker-node", home: "/home/demo", directory: "/srv/workspace"),
                .init(remote: "demo-agent", label: "demo-agent", home: "/home/worker", directory: "/home/worker/project"),
                .init(remote: "builder", label: "builder", home: "/home/core", directory: "/srv/project"),
                .init(remote: "backup", label: "备用", home: "", directory: "", isAvailable: false, status: "未连接"),
            ], locationName: "Workspace / Inbox", settings: settings, inherited: work.token),
            folder: "f1"
        )
        let creating = ProcessInfo.processInfo.environment["TEXO_OMNI_CREATE"] == "1"
        if creating {
            bar.creation = .program(.codexPanel)
            bar.directory = "/Users/demo/projects/sample"
        } else {
            bar.query = "issues.example.com"
        }

        if let query = ProcessInfo.processInfo.environment["TEXO_OMNI_QUERY"] { bar.query = query }
        if let remote = ProcessInfo.processInfo.environment["TEXO_OMNI_REMOTE"] { bar.selectMachine(remote) }
        let width = Double(ProcessInfo.processInfo.environment["TEXO_OMNI_WIDTH"] ?? "948") ?? 948
        let height = Double(ProcessInfo.processInfo.environment["TEXO_OMNI_HEIGHT"] ?? "680") ?? 680
        let size = NSSize(width: width, height: height)
        let hosting = NSHostingView(
            rootView: ZStack {
                AppTheme.canvas
                OmnibarView(state: bar, onRun: {}, onDismiss: {})
            }
            .frame(width: size.width, height: size.height)
            .preferredColorScheme(.dark)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.4)

        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-omnibar.png"
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            print("✗ 取不到位图")
            return false
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            print("✗ 编不出 PNG")
            return false
        }
        try? png.write(to: URL(fileURLWithPath: path))
        print("✓ 画在 \(path)")
        return true
    }

    @MainActor
    private static func send(_ characters: String, keyCode: UInt16, to window: NSWindow, flags: NSEvent.ModifierFlags = []) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ) else { return }
        window.sendEvent(event)
    }

    private static func rowID(_ row: Omnibar.Row) -> String { row.id }

    private static func describe(_ row: Omnibar.Row?) -> String {
        guard let row else { return "（一行都没有）" }
        return row.id
    }
}
