import AppKit
import Foundation
import SwiftUI

enum FloatingTerminalProbe {
    @MainActor
    static func run() -> Bool {
        let previousApplication = NSWorkspace.shared.frontmostApplication
        defer {
            previousApplication?.activate(options: [])
            dispatchEvents(for: 0.1)
        }
        // Startup probes run before NSApplication.run(). Native focus and window
        // capture require dispatching AppKit events as well as the run loop.
        NSApp.activate(ignoringOtherApps: true)
        var ok = true
        func check(_ passed: Bool, _ message: String, _ detail: String = "") {
            print("\(passed ? "✓" : "✗") \(message)\(!passed && !detail.isEmpty ? " · " + detail : "")")
            ok = passed && ok
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-tool-\(UUID().uuidString)")
        do { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        catch { print("✗ \(error)"); return false }
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = FloatingTerminal()
        defer { tool.discard() }
        var keyFlags: [Bool] = []
        tool.onFocusChanged = { keyFlags.append($0) }
        let screenshotPath = ProcessInfo.processInfo.environment["TEXO_PROBE_TERMINAL_SCREENSHOT"]
        let first = Fixture(draft: "draft-one", visible: screenshotPath != nil)
        let second = Fixture(draft: "draft-two")
        defer { first.window.orderOut(nil); second.window.orderOut(nil) }
        let windowsBefore = NSApp.windows.count
        first.window.makeKeyAndOrderFront(nil)
        first.window.makeFirstResponder(first.input)
        dispatchEvents(for: 0.1)
        let originalContentFrame = first.input.frame
        tool.show(in: first.owner, host: first.nativeHost)
        tool.window?.alphaValue = 0
        dispatchEvents(for: 0.05)
        check(ProbeSupport.waitFor {
            tool.window?.contentView?.layoutSubtreeIfNeeded()
            return tool.window?.firstResponder === tool.terminal
        }, "展开后焦点直接进入终端")
        guard let state = tool.state, let terminal = tool.terminal, let panel = tool.window else {
            check(false, "创建终端")
            return false
        }
        check(ProbeSupport.waitFor { state.surfaceSize != nil }, "真实 shell surface 启动")
        let surface = state.surface
        check(NSApp.windows.count == windowsBefore + 1 && terminal.window === panel
                && panel.parent === first.window, "终端使用独立浮窗并跟随承载主窗")
        check(first.input.frame == originalContentFrame, "打开终端不改变主内容尺寸")
        check(panel.styleMask.contains(.resizable) && panel.isMovable
                && panel.childWindows?.isEmpty != false, "悬浮窗可拖动缩放且没有遮罩")
        let moved = panel.frame.insetBy(dx: 30, dy: 20)
        panel.setFrame(moved, display: false)
        tool.hide()
        tool.show(in: first.owner, host: first.nativeHost)
        tool.window?.alphaValue = 0
        check(panel.frame == moved, "收起再呼出回到记下的位置", "\(panel.frame) vs \(moved)")
        let sessionDirectory = root.appendingPathComponent("session-dir")
        try? FileManager.default.createDirectory(at: sessionDirectory, withIntermediateDirectories: true)
        tool.defaultDirectory = { sessionDirectory.path }
        let fromSession = tool.newTab()
        check(fromSession.state.configuration.workingDirectory == sessionDirectory.path, "新开的终端从当前会话的目录起",
              "\(String(describing: fromSession.state.configuration.workingDirectory))")
        tool.defaultDirectory = nil
        tool.closeTab(fromSession.id)
        tool.selectTab(tool.tabs.first { $0.state === state }?.id ?? tool.tabs[0].id)
        check(tool.isKey && keyFlags.last == true, "浮窗获得键盘归属并通知关闭菜单")
        panel.makeFirstResponder(nil)
        check(tool.isKey, "离开终端输入区后工具栏仍属于悬浮窗")
        panel.makeFirstResponder(terminal)

        func read(_ name: String) -> String? {
            try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
        }
        func send(_ command: String) -> Bool {
            state.paste(text: command) && state.performBindingAction("text:\\x0d")
        }
        let path = root.path
        check(send("cd '\(path)'; export TEXO_FLOATING_PROBE=preserved; printf '%s' $$ > before; stty size > sizeA"),
              "终端接受命令")
        guard ProbeSupport.waitFor({
            state.controller.tick() // Invisible test panels do not receive display-link ticks.
            return read("before") != nil && read("sizeA") != nil
        }) else {
            check(false, "shell 执行命令")
            return false
        }

        if let output = screenshotPath {
            panel.alphaValue = 1
            dispatchEvents(for: 0.3)
            let screenshot = Process()
            screenshot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            screenshot.arguments = ["-x", "-l", String(panel.windowNumber), output]
            do {
                try screenshot.run()
                while screenshot.isRunning { ProbeSupport.settle(0.05) }
                check(screenshot.terminationStatus == 0, "捕获实际悬浮终端截图")
            } catch { check(false, "捕获实际悬浮终端截图", "\(error)") }
            panel.alphaValue = 0
        }

        tool.hide()
        let savedFrame = panel.frame
        check(!tool.isVisible && !panel.isVisible && terminal.isHidden && terminal.window === panel,
              "收起只隐藏悬浮窗和原终端")
        check(first.window.firstResponder === first.input && first.input.string == "draft-one",
              "收起恢复原输入焦点和草稿")
        check(first.input.frame == originalContentFrame, "收起后主内容尺寸不变")
        tool.show(in: first.owner, host: first.nativeHost)
        check(ProbeSupport.waitFor { panel.firstResponder === terminal }, "再次打开直接输入")
        check(panel.frame == savedFrame, "重开保留窗口位置和尺寸")
        check(tool.state === state && state.surface === surface, "重开保留原终端 surface")
        check(send("printf '%s\\n%s\\n%s' $$ \"$TEXO_FLOATING_PROBE\" \"$PWD\" > after"),
              "重开后继续执行命令")
        check(ProbeSupport.waitFor { read("after") == "\(read("before") ?? "")\npreserved\n\(path)" },
              "收起保留 PID、变量和目录")

        let oldHeight = terminal.bounds.height
        let oldSize = panel.contentView?.bounds.size ?? panel.frame.size
        panel.setContentSize(NSSize(width: oldSize.width + 80, height: oldSize.height + 120))
        check(ProbeSupport.waitFor {
            panel.contentView?.layoutSubtreeIfNeeded()
            return terminal.bounds.height > oldHeight
        }, "缩放悬浮窗改变终端区域")
        ProbeSupport.settle(0.05) // The PTY resize is processed on Ghostty's IO thread.
        _ = send("stty size > sizeB")
        check(ProbeSupport.waitFor {
            guard let a = read("sizeA")?.split(separator: " ").first.flatMap({ Int($0) }),
                  let b = read("sizeB")?.split(separator: " ").first.flatMap({ Int($0) }) else { return false }
            return b > a
        }, "终端区域调整同步到真实 PTY 行数", "before=\(read("sizeA") ?? "nil") after=\(read("sizeB") ?? "nil")")
        panel.setFrameOrigin(NSPoint(x: panel.frame.minX,
            y: max(panel.frame.minY, NSScreen.main?.visibleFrame.minY ?? 0)))
        let normalFrame = panel.frame
        tool.toggleExpanded()
        check(tool.isExpanded && panel.frame != normalFrame, "放大悬浮窗")
        tool.toggleExpanded()
        check(!tool.isExpanded && panel.frame == normalFrame, "还原原来的位置和尺寸")
        check(first.input.frame == originalContentFrame, "缩放和放大不改变主内容尺寸")
        first.window.makeKeyAndOrderFront(nil)
        first.window.makeFirstResponder(first.input)
        dispatchEvents(for: 0.05)
        check(!tool.isKey && keyFlags.last == false && panel.isVisible,
              "悬浮终端打开时主界面仍可获得焦点并更新关闭菜单")
        tool.hide()
        check(first.window.firstResponder === first.input, "从主界面收起不会抢走输入焦点")
        tool.show(in: first.owner, host: first.nativeHost)

        check(send("/bin/sh -c 'touch ready; read -r code; printf \"%s\" \"$code\" > answer'"),
              "启动验证码式交互输入")
        check(ProbeSupport.waitFor { read("ready") != nil }, "子进程等待输入")
        tool.hide()
        tool.show(in: first.owner, host: first.nativeHost)
        _ = send("123456")
        check(ProbeSupport.waitFor { read("answer") == "123456" }, "收起重开继续输入给原子进程")

        first.owner.workspaceID = "another-workspace"
        check(tool.isShown(in: first.owner) && tool.state === state,
              "切换工作区保持独立终端")
        second.window.makeFirstResponder(second.input)
        tool.show(in: second.owner, host: second.nativeHost)
        check(ProbeSupport.waitFor {
            return panel.parent === second.window && terminal.window === panel
                && panel.firstResponder === terminal
        }, "在另一主窗打开时接过并聚焦同一悬浮终端")
        check(!tool.isShown(in: first.owner) && tool.isShown(in: second.owner)
                && state.surface === surface,
              "多窗口共用同一个 shell 和 surface")
        _ = send("printf '%s' $$ > moved")
        check(ProbeSupport.waitFor { read("moved") == read("before") }, "窗口迁移保留真实 shell PID")
        tool.hide()
        check(second.window.firstResponder === second.input, "收起回到第二窗口原输入位置")

        tool.show(in: second.owner, host: second.nativeHost)
        tool.closeHost(second.owner)
        second.window.orderOut(nil)
        tool.show(in: first.owner, host: first.nativeHost)
        check(ProbeSupport.waitFor { panel.parent === first.window && terminal.window === panel },
              "关闭承载主窗后可在另一主窗接回")
        check(tool.state === state && state.surface === surface, "关闭窗口保留独立 shell")

        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags) -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
        }
        // Multiple live PTYs: background output, per-tab environment, switching and disposal.
        let firstTab = tool.selectedTab!
        let secondTab = tool.newTab()
        dispatchEvents(for: 0.1)
        check(ProbeSupport.waitFor { secondTab.state.surfaceSize != nil }, "新增标签启动独立 shell")
        check(tool.tabs.count == 2 && tool.selectedTab === secondTab
            && terminal.window === panel && terminal.isHidden
            && secondTab.terminal.window === panel, "切换标签保留已挂载的原 surface")
        _ = secondTab.state.paste(text: "cd '\(path)'; export TEXO_FLOATING_PROBE=second; printf '%s' $$ > second_pid")
        _ = secondTab.state.performBindingAction("text:\\x0d")
        check(ProbeSupport.waitFor {
            secondTab.state.controller.tick(); return read("second_pid") != nil
        }, "第二个标签能执行命令")
        check(read("second_pid") != read("before"), "每个标签使用独立 PID")
        _ = secondTab.state.paste(text: "sleep 0.2; printf background > background_result")
        _ = secondTab.state.performBindingAction("text:\\x0d")
        tool.selectTab(firstTab.id)
        check(panel.firstResponder === terminal && state.surface === surface, "切回原标签恢复焦点和 surface")
        tool.hide()
        check(ProbeSupport.waitFor {
            secondTab.state.controller.tick(); return read("background_result") == "background"
        }, "切到后台并收起浮窗后命令继续执行")
        tool.show(in: first.owner, host: first.nativeHost)
        tool.selectTab(secondTab.id)
        _ = secondTab.state.paste(text: "printf '%s' \"$TEXO_FLOATING_PROBE\" > second_env")
        _ = secondTab.state.performBindingAction("text:\\x0d")
        check(ProbeSupport.waitFor {
            secondTab.state.controller.tick(); return read("second_env") == "second"
        }, "切换与收起保留各标签环境")
        tool.closeTab(secondTab.id)
        check(tool.tabs.count == 1 && tool.selectedTab === firstTab && tool.isVisible
            && state.surface === surface && secondTab.state.surface == nil, "关闭单个标签仅释放它的 shell")
        if let pid = read("second_pid").flatMap({ Int32($0) }) {
            check(ProbeSupport.waitFor { kill(pid, 0) != 0 && errno == ESRCH }, "关闭标签确实结束对应 shell 进程")
        }
        if let event = key(17, "t", [.command]) {
            check(terminal.performKeyEquivalent(with: event) && tool.tabs.count == 2,
                "终端内 ⌘T 新增浮窗标签")
        }
        let temporary = tool.selectedTab!
        dispatchEvents(for: 0.1)
        check(ProbeSupport.waitFor { temporary.state.surfaceSize != nil }, "快捷键新增标签有真实 surface")
        if let event = key(33, "[", [.command, .shift]) {
            _ = panel.performKeyEquivalent(with: event)
            check(tool.selectedTab === firstTab, "⌘⇧[ 切换前一标签")
        }
        tool.selectTab(temporary.id)
        ProbeSupport.settle(0.35)
        _ = temporary.state.paste(text: "exit")
        _ = temporary.state.performBindingAction("text:\\x0d")
        check(ProbeSupport.waitFor {
            temporary.state.controller.tick()
            return tool.tabs.count == 1 && tool.selectedTab === firstTab && tool.isVisible
        }, "单个 shell 退出只关闭自身标签")

        if let event = key(FloatingToggleKeys.graveKeyCode, "`", [.control]) {
            terminal.keyDown(with: event)
            check(!tool.isVisible, "⌃` 在终端内收起悬浮窗")
        }
        tool.show(in: first.owner, host: first.nativeHost)
        if let event = key(FloatingToggleKeys.graveKeyCode, "`", [.control]) {
            check(terminal.performKeyEquivalent(with: event) && !tool.isVisible,
                  "⌃` 通过菜单按键路由收起悬浮窗")
        }
        tool.show(in: first.owner, host: first.nativeHost)
        if let event = key(FloatingToggleKeys.graveKeyCode, "~", [.control, .shift]) {
            check(!terminal.performKeyEquivalent(with: event) && tool.isVisible,
                  "⌃⇧`（浏览器的键）不收终端，交给菜单")
        }
        if let event = key(49, " ", [.option]) {
            check(!terminal.performKeyEquivalent(with: event) && tool.isVisible,
                  "⌥空格不再是开关键（留给输入不换行空格）")
        }
        do {
            final class Hit: NSObject { var titles: [String] = []; @objc func hit(_ item: NSMenuItem) { titles.append(item.title) } }
            let hit = Hit()
            let menu = NSMenu()
            for (title, shortcut) in [("快捷终端", FloatingToggleKeys.terminal), ("快捷浏览器", FloatingToggleKeys.browser)] {
                let item = NSMenuItem(title: title, action: #selector(Hit.hit(_:)), keyEquivalent: String(shortcut.key.character))
                var mask: NSEvent.ModifierFlags = []
                if shortcut.modifiers.contains(.control) { mask.insert(.control) }
                if shortcut.modifiers.contains(.shift) { mask.insert(.shift) }
                if shortcut.modifiers.contains(.option) { mask.insert(.option) }
                if shortcut.modifiers.contains(.command) { mask.insert(.command) }
                item.keyEquivalentModifierMask = mask
                item.target = hit
                menu.addItem(item)
            }
            func press(_ characters: String, _ ignoring: String, _ flags: NSEvent.ModifierFlags, _ code: UInt16) -> [String] {
                hit.titles = []
                if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1,
                    windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: ignoring,
                    isARepeat: false, keyCode: code) { _ = menu.performKeyEquivalent(with: event) }
                return hit.titles
            }
            check(press("\u{0}", "`", [.control], FloatingToggleKeys.graveKeyCode) == ["快捷终端"], "菜单里 ⌃` 只开快捷终端")
            check(press("\u{1e}", "~", [.control, .shift], FloatingToggleKeys.graveKeyCode) == ["快捷浏览器"], "菜单里 ⌃⇧` 只开快捷浏览器")
            check(press(" ", " ", [.option], 49).isEmpty && press("∫", "b", [.option], 11).isEmpty,
                  "⌥空格、⌥B 不再被菜单吞掉")
            let browserPanel = FloatingBrowserPanel(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
                                                    styleMask: [.titled], backing: .buffered, defer: true)
            var browserHidden = 0
            var browserClosed = 0
            browserPanel.onShortcut = {
                if case .hide = $0 { browserHidden += 1 }
                if case .closeTab = $0 { browserClosed += 1 }
            }
            func browserKey(_ text: String, _ flags: NSEvent.ModifierFlags, _ code: UInt16) -> Bool {
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1,
                    windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                    isARepeat: false, keyCode: code) else { return false }
                return browserPanel.performKeyEquivalent(with: event)
            }
            check(browserKey("~", [.control, .shift], FloatingToggleKeys.graveKeyCode) && browserHidden == 1,
                  "浏览器浮窗里 ⌃⇧` 收起")
            _ = browserKey("b", [.option], 11)
            _ = browserKey("`", [.control], FloatingToggleKeys.graveKeyCode)
            check(browserHidden == 1, "浏览器浮窗里 ⌥B 不再收起、⌃` 交给菜单（快捷终端开关）")
            check(browserKey("w", [.command], 13) && browserClosed == 1 && browserHidden == 1,
                  "浏览器浮窗里 ⌘W 关当前标签，不收起")
        }
        tool.show(in: first.owner, host: first.nativeHost)
        panel.makeFirstResponder(nil)
        let extra = tool.newTab()
        if let event = key(13, "w", [.command]) {
            check(panel.performKeyEquivalent(with: event) && tool.isVisible
                    && !tool.tabs.contains { $0 === extra } && tool.tabs.contains { $0.state === state },
                  "工具栏按 ⌘W 关当前标签，别的终端标签和窗口都还在")
        }
        tool.show(in: first.owner, host: first.nativeHost)
        panel.performClose(nil)
        check(!tool.isVisible && tool.state === state, "系统关闭命令只隐藏，不结束 shell")
        tool.show(in: first.owner, host: first.nativeHost)
        let another = tool.newTab()
        if let event = key(13, "w", [.command]) {
            check(another.terminal.performKeyEquivalent(with: event) && tool.isVisible
                    && !tool.tabs.contains { $0 === another } && tool.selectedTab?.state === state,
                  "终端里 ⌘W 也是关当前标签，回到原来那个 shell")
        }
        tool.show(in: first.owner, host: first.nativeHost)
        ProbeSupport.settle(0.35) // Ghostty intentionally flags exits within 250 ms as abnormal.
        _ = send("printf done > exit_requested; exit")
        check(ProbeSupport.waitFor { read("exit_requested") == "done" }, "exit 命令执行")
        check(ProbeSupport.waitFor {
            state.controller.tick() // Off-screen windows don't run the normal display-link tick.
            return tool.state == nil && !tool.isVisible
        }, "exit 结束 shell 并收起悬浮窗")
        tool.show(in: first.owner, host: first.nativeHost)
        tool.window?.alphaValue = 0
        check(tool.state !== state, "下一次打开启动新 shell")
        if let view = tool.terminal, let event = key(53, "\u{1b}", []) {
            view.keyDown(with: event)
            check(tool.isVisible, "Esc 保留给终端程序")
        }
        return ok
    }

    @MainActor
    private static func dispatchEvents(for duration: TimeInterval) {
        let end = Date().addingTimeInterval(duration)
        while Date() < end {
            if let event = NSApp.nextEvent(matching: .any,
                until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
        }
    }

    @MainActor
    private struct Fixture {
        let window: NSWindow
        let owner: WindowState
        let nativeHost = WorkspaceWindowHost()
        let input: NSTextView
        let host: NSHostingView<InputMount>

        init(draft: String, visible: Bool = false) {
            owner = WindowState()
            input = NSTextView()
            input.string = draft
            input.isRichText = false
            input.backgroundColor = .black
            input.textColor = .white
            window = NSWindow(contentRect: NSRect(x: visible ? 100 : -10000,
                                                 y: visible ? 100 : -10000, width: 1000, height: 760),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            nativeHost.bindWindow(window, owner: UUID())
            let hostedInput = input
            host = NSHostingView(rootView: InputMount(view: hostedInput))
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            host.layoutSubtreeIfNeeded()
        }
    }

    private struct InputMount: NSViewRepresentable {
        let view: NSTextView
        func makeNSView(context _: NSViewRepresentableContext<Self>) -> NSTextView { view }
        func updateNSView(_: NSTextView, context _: NSViewRepresentableContext<Self>) {}
    }
}
