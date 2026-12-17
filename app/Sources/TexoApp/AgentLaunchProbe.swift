import AppKit
import TexoCore
import SwiftUI

enum AgentLaunchProbe {
    @MainActor
    static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("agentlaunch")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = AgentLaunchReadinessProbe.run(root: root)
        func check(_ title: String, _ passed: Bool) {
            print("\(passed ? "✓" : "✗") \(title)")
            ok = ok && passed
        }
        let fake = root.appendingPathComponent("texo")
        let script = #"""
        #!/bin/sh
        ROOT="\#(root.path)"
        remote=local
        if [ "$1" = '--remote' ]; then remote="$2"; shift 2; fi
        echo "$remote $*" >> "$ROOT/calls"
        if [ "$remote" = offline ]; then echo 'ssh: Connection refused' >&2; exit 255; fi
        if [ "$1 $2" = 'agent-tools --json' ]; then
          sleep 0.05
          printf '{"tools":['
          comma=''
          for tool in claude codex opencode deepseek kimi grok; do
            installed=false
            [ -f "$ROOT/$remote-$tool" ] && installed=true
            case "$tool" in claude) name='Claude Code';; codex) name=Codex;; opencode) name=OpenCode;; deepseek) name=DeepSeek;; kimi) name="Kimi Code";; grok) name="Grok Build";; esac
            auth=unknown
            if [ "$tool" = claude ] && [ "$remote" = subscriber ]; then auth=oauth; fi
            printf '%s{"id":"%s","name":"%s","installed":%s,"auth_mode":"%s","on_path":true,"update_available":false,"install_command":"test installer"}' "$comma" "$tool" "$name" "$installed" "$auth"
            comma=','
          done
          echo ']}'
          exit 0
        fi
        if [ "$1 $2" = 'agent-tools install' ]; then
          echo 'download progress'
          sleep 0.15
          if [ -f "$ROOT/fail" ]; then echo 'installer: download failed' >&2; exit 7; fi
          touch "$ROOT/$remote-$3"
          echo "✓ installed $3 on $remote"
          exit 0
        fi
        exit 2
        """#
        try? script.write(to: fake, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let preferences = AgentToolProbeDefaults()
        var targets: [String: AgentTools] = [:]
        func tools(_ remote: String?) -> AgentTools {
            let key = remote ?? "local"
            if let value = targets[key] { return value }
            let value = AgentTools(ctx: fake, remote: remote, preferences: preferences)
            targets[key] = value
            return value
        }
        FileManager.default.createFile(atPath: root.appendingPathComponent("local-codex").path, contents: Data())
        let model = WorkspaceModel(agentTools: { tools($0) })

        func mountPresentation(_ launch: AgentLaunch) -> NSWindow {
            let view = NSHostingView(rootView: Color.clear.frame(width: 700, height: 360)
                .background { AgentLaunchPresentation(launch: launch, dismiss: {}) })
            let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 700, height: 360),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = view
            window.makeKeyAndOrderFront(nil)
            view.layoutSubtreeIfNeeded()
            return window
        }

        var installedCreated = 0
        for attempt in 1...2 {
            let installed = AgentLaunch(toolID: "codex", tools: tools(nil), directory: "/tmp/project") {
                installedCreated += 1
            }
            let window = mountPresentation(installed)
            Task { await installed.checkAndContinue() }
            check("已安装第 \(attempt) 次：查询期间不弹窗", ProbeSupport.waitFor { installed.checking }
                  && !installed.needsAttention && window.attachedSheet == nil)
            check("已安装第 \(attempt) 次：直接继续且全程不弹窗", ProbeSupport.waitFor { installed.completed }
                  && installedCreated == attempt && !installed.needsAttention && window.attachedSheet == nil)
            window.orderOut(nil)
        }

        let silentCancelled = AgentLaunch(toolID: "codex", tools: tools(nil), directory: "/tmp/project") {
            installedCreated += 100
        }
        var silentDone = false
        Task { await silentCancelled.checkAndContinue(); silentDone = true }
        check("静默检查已开始", ProbeSupport.waitFor { silentCancelled.checking })
        silentCancelled.cancel()
        check("静默检查期间取消，不创建也不补弹窗", ProbeSupport.waitFor { silentDone }
              && installedCreated == 2 && !silentCancelled.needsAttention)

        var closedDone = false
        Task {
            await model.newSession(in: nil, program: .codexPanel, cwd: "/root/project", on: "closing")
            closedDone = true
        }
        check("窗口关闭测试进入静默检查", ProbeSupport.waitFor { model.activeWindow.agentLaunch?.checking == true })
        check("安装检查尚未完成时静默记录请求", model.sessionOperationFeedback.workspaces.values
            .flatMap { $0 }.count == 1)
        let closedLaunch = model.activeWindow.agentLaunch
        model.unregister(model.activeWindow)
        check("关闭窗口取消静默检查，不创建也不补弹窗", ProbeSupport.waitFor { closedDone }
              && closedLaunch?.cancelled == true && closedLaunch?.needsAttention == false
              && model.activeWindow.agentLaunch == nil && model.banner == nil)
        check("关闭窗口后清除准备反馈", model.sessionOperationFeedback.workspaces.isEmpty)

        let cases: [(WorkspaceModel.NewSessionProgram, String)] = [
            (.claudeInteractive, "claude"), (.claudePanel, "claude"), (.codexPanel, "codex"), (.opencodePanel, "opencode"), (.deepseek, "deepseek"), (.kimi, "kimi"), (.grokPanel, "grok"), (.deepseekTui, "deepseek-tui"), (.kimiTui, "kimi"), (.grokTui, "grok"), (.minimaxTui, "minimax"), (.minimax, "minimax"),
            (.codex, "codex"), (.opencode, "opencode"),
        ]
        var screenshotLaunch: AgentLaunch?
        for (program, id) in cases {
            var done = false
            Task {
                await model.newSession(in: nil, program: program, cwd: "/root/project", on: "uwadev")
                done = true
            }
            check("\(program.label)：新建先查安装", ProbeSupport.waitFor { done })
            let launch = model.activeWindow.agentLaunch
            check("\(program.label)：缺失时留在安装入口，保留服务器与目录",
                  launch?.toolID == id && launch?.tools.remote == "uwadev"
                      && launch?.directory == "/root/project" && launch?.completed == false
                      && launch?.needsAttention == true)
            check("\(program.label)：尚未发起创建，没有创建失败提示", model.banner == nil && model.sessions.isEmpty)
            check("\(program.label)：安装界面接管后清除准备反馈", model.sessionOperationFeedback.workspaces.isEmpty)
            if program == .codexPanel { screenshotLaunch = launch }
            launch?.cancel()
            model.activeWindow.agentLaunch = nil
        }

        FileManager.default.createFile(atPath: root.appendingPathComponent("subscriber-claude").path, contents: Data())
        let previousAnswer = ConfirmSheet.answerForProbe
        let previousTabs = Set(model.pendingSessionTabs.keys)
        var asked = 0
        ConfirmSheet.answerForProbe = { _ in asked += 1; return false }
        for isolate in [false, true] {
            var finished = false
            Task {
                await model.newSession(in: nil, program: .claudePanel, cwd: root.appendingPathComponent("missing").path,
                                       on: "subscriber", isolate: isolate)
                finished = true
            }
            let done = ProbeSupport.waitFor { finished }
            let added = Set(model.pendingSessionTabs.keys).subtracting(previousTabs)
            let reachedCreation = added.count == 1 && added.allSatisfy { model.pendingSessionTabs[$0]?.hasFailed == true }
            check("Claude 个人订阅不弹窗，保留离线和目录错误（隔离 \(isolate)）",
                  done && asked == 0 && tools("subscriber").statuses["claude"]?.authMode == "oauth"
                      && reachedCreation
                      && model.activeWindow.agentLaunch == nil && model.sessions.isEmpty)
            for id in added { model.closePendingTab(id) }
        }
        ConfirmSheet.answerForProbe = previousAnswer

        func mount(_ launch: AgentLaunch) -> NSWindow {
            let view = NSHostingView(rootView: AgentLaunchSheet(launch: launch, tools: launch.tools, dismiss: {}))
            view.frame = NSRect(x: 0, y: 0, width: 668, height: 240)
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = view
            window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
            window.makeKeyAndOrderFront(nil)
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
            return window
        }
        if let launch = screenshotLaunch {
            let window = mount(launch)
            if let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-agentlaunch.png"
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                print("✓ 新建前安装入口截图：\(path)")
            } else { check("安装入口能渲染", false) }
            window.orderOut(nil)
        }

        let remote = tools("uwadev")
        var created = 0
        let launch = AgentLaunch(toolID: "codex", tools: remote, directory: "/root/project") { created += 1 }
        let presentation = mountPresentation(launch)
        var checked = false
        Task { await launch.checkAndContinue(); checked = true }
        check("未知安装状态查询期间不弹窗", ProbeSupport.waitFor { launch.checking }
              && presentation.attachedSheet == nil)
        check("缺失不继续", ProbeSupport.waitFor { checked } && created == 0)
        check("确认未安装才真正弹出安装窗口", ProbeSupport.waitFor { presentation.attachedSheet != nil })
        let window = presentation
        FileManager.default.createFile(atPath: root.appendingPathComponent("fail").path, contents: Data())
        remote.run(.install, "codex")
        check("安装失败不创建", ProbeSupport.waitFor { remote.jobs["codex"]?.phase == .failed } && created == 0)
        check("保留安装失败原话", remote.jobs["codex"]?.tail.contains("installer: download failed") == true)
        try? FileManager.default.removeItem(at: root.appendingPathComponent("fail"))
        remote.run(.install, "codex")
        check("重试装好后，sheet 自动复查并继续一次", ProbeSupport.waitFor { launch.completed } && created == 1)
        var twice = false
        Task { await launch.checkAndContinue(); twice = true }
        check("重复成功通知不重复创建", ProbeSupport.waitFor { twice } && created == 1)
        window.orderOut(nil)

        let cancelled = AgentLaunch(toolID: "claude", tools: remote, directory: "/root/project") { created += 100 }
        let cancelledWindow = mount(cancelled)
        remote.run(.install, "claude")
        cancelled.cancel()
        check("取消后后台安装成功也不创建", ProbeSupport.waitFor { remote.jobs["claude"]?.phase == .succeeded } && created == 1)
        var cancelledChecked = false
        Task { await cancelled.checkAndContinue(); cancelledChecked = true }
        check("取消后复查仍不创建", ProbeSupport.waitFor { cancelledChecked } && created == 1)
        cancelledWindow.orderOut(nil)

        let offline = AgentLaunch(toolID: "codex", tools: tools("offline"), directory: "/root/project") { created += 100 }
        var offlineChecked = false
        Task { await offline.checkAndContinue(); offlineChecked = true }
        check("SSH 查询失败不当成已安装或继续创建", ProbeSupport.waitFor { offlineChecked }
              && offline.tools.checkFailure?.contains("Connection refused") == true
              && offline.needsAttention && created == 1)
        let calls = (try? String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8)) ?? ""
        check("启动前走不查新版的安装检查", calls.contains("uwadev agent-tools --json --offline"))
        return ok
    }
}
