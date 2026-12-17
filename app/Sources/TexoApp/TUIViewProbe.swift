import TexoCore
import Foundation

///
/// ```sh
/// TEXO_PROBE=tuiview <bundle>/Contents/MacOS/TexoApp
/// ```
///
///
///
enum TUIViewProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            let tail = detail()
            print(passed ? "✓ \(what)" : "✗ \(what)" + (tail.isEmpty ? "" : " —— \(tail)"))
            ok = ok && passed
        }
        guard let tools = ProbeSupport.locate("texo").map({ URL(fileURLWithPath: $0).deletingLastPathComponent() })
        else {
            print("✗ 找不到 texo，先构建 Core（或把它放在 app 可执行文件旁边）")
            return false
        }
        let root = ProbeSupport.claimProbeRoot("tuiview")
        defer { ProbeSupport.releaseProbeRoot(root) }
        ProbeSupport.linkToolsNextToExecutable(from: tools)

        let outcome = Outcome()
        Task { @MainActor in
            outcome.result = await scenario(root: root, tools: tools, check: check)
            outcome.done = true
        }
        let deadline = Date().addingTimeInterval(180)
        while !outcome.done, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        guard outcome.done else {
            print("✗ 自检 180 秒没跑完")
            return false
        }
        return ok && outcome.result
    }

    @MainActor
    private final class Outcome {
        var done = false
        var result = false
    }

    @MainActor
    private static func scenario(
        root: URL, tools: URL, check: (Bool, String, @autoclosure () -> String) -> Void
    ) async -> Bool {
        let fake = root.appendingPathComponent("faketexo")
        let ready = root.appendingPathComponent("ready")
        let calls = root.appendingPathComponent("calls")
        let script = #"""
        #!/bin/sh
        ROOT="\#(root.path)"
        echo "$*|${TEXO_VIEW_OF:-}" >> "$ROOT/calls"
        [ "$1" = claude-tmux-app ] || exit 2
        if [ "$2" = --stop ]; then exit 0; fi
        if [ "$2" = --attach ]; then
          if [ ! -f "$ROOT/ready" ]; then
            echo '原 Claude 进程尚未启动或已退出，请返回原会话重试' >&2
            exit 1
          fi
          echo "attached $3"
          while [ -f "$ROOT/ready" ]; do sleep 0.1; done
          exit 0
        fi
        exec sleep 600
        """#
        try? script.write(to: fake, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        func attachCalls() -> Int {
            ((try? String(contentsOf: calls, encoding: .utf8)) ?? "")
                .split(separator: "\n").filter { $0.hasPrefix("claude-tmux-app --attach") }.count
        }

        let model = WorkspaceModel()
        await model.start()
        guard model.brokerLink.isConnected,
              let cli = try? await BrokerClient.connect(toolDirectory: tools) else {
            check(false, "连得上 broker", model.connectionError ?? "")
            model.stop()
            return false
        }
        let saved = WorkspaceModel.tuiViewRetryWindow
        WorkspaceModel.tuiViewRetryWindow = 12
        let result = await steps(model: model, cli: cli, fake: fake, ready: ready, attachCalls: attachCalls, report: check)
        WorkspaceModel.tuiViewRetryWindow = saved
        for session in (try? await cli.sessions()) ?? [] {
            _ = try? await cli.request(.closeSession(session: session.id))
        }
        model.stop()
        _ = try? await cli.request(.shutdown)
        return result
    }

    @MainActor
    private static func steps(
        model: WorkspaceModel, cli: BrokerClient, fake: URL, ready: URL, attachCalls: () -> Int,
        report: (Bool, String, @autoclosure () -> String) -> Void
    ) async -> Bool {
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            let text = detail()
            report(passed, what, text)
        }
        let window = model.activeWindow


        guard case let .session(rawPanel)? = try? await cli.request(.createSession(
            command: [fake.path, "claude-tmux-app"], cwd: "/tmp", title: "Claude 面板", login: false, stream: true
        )) else {
            check(false, "建得出面板会话")
            return false
        }
        let placed = await waitFor { model.currentSessions.contains { $0.id == rawPanel.id } }
        check(placed, "面板会话被认领进当前工作区")
        guard let panel = model.session(withID: rawPanel.id) else { return false }
        func now() -> Session { model.session(withID: panel.id) ?? panel }
        let hosted = await waitFor { model.canShowTUIView(now()) }
        check(hosted, "面板的 host 起来了（能接出 TUI 的前提）", "\(now().liveness) \(now().state)")
        model.open(now(), in: window)
        check(panel.offersTUIView && panel.tuiViewCommand == [fake.path, "claude-tmux-app", "--attach", panel.rawID],
              "面板能接出它的 TUI，命令用面板自己那个 texo")
        check(model.tuiSwitchTarget(for: now()) == nil, "不再提供另起 claude --resume 的「在终端中打开 (TUI)」")
        check(model.tuiViewMode(of: panel.id, in: window) == .terminal, "这种面板默认看终端那一面")
        check(model.tuiViewRequest(for: now(), in: window) != nil, "还没有助手：窗格会请求建一只")
        if case let .tuiView(target)? = model.paneExecution(for: now(), in: window)?.source, target == panel.id,
           model.paneExecution(for: now(), in: window)?.session == nil {
            check(true, "没接上之前窗格画一句话，不拿面板顶替")
        } else {
            check(false, "没接上之前窗格画一句话，不拿面板顶替", "\(String(describing: model.paneExecution(for: now(), in: window)))")
        }


        let started = Date()
        model.requestTUIView(for: panel.id)
        let retried = await waitFor(timeout: 10) { attachCalls() >= 2 }
        check(retried, "attach 立刻失败时按退避重试", "attach 调了 \(attachCalls()) 次")
        let connecting = model.tuiViewStatus[panel.id]
        check(connecting.map { !$0.isFailed } == true && model.paneExecution(for: now(), in: window)?.waiting != nil,
              "重试期间窗格说着「正在打开 / 等待 Claude 启动」", "\(String(describing: connecting))")
        FileManager.default.createFile(atPath: ready.path, contents: Data())
        let attached = await waitFor(timeout: 10) {
            model.tuiViewStatus[panel.id] == nil && model.liveTUIViewHelper(for: now()) != nil
        }
        check(attached, "Claude 起来之后接上了", "\(String(describing: model.tuiViewStatus[panel.id]))")
        print("  · 从请求到接上 \(String(format: "%.1f", Date().timeIntervalSince(started))) 秒，attach 调了 \(attachCalls()) 次")
        guard let helper = model.liveTUIViewHelper(for: now()) else { return false }


        if case let .terminal(command, cwd, env, login) = helper.kind {
            check(command == [fake.path, "claude-tmux-app", "--attach", panel.rawID], "助手命令是 attach 面板原始 id", "\(command)")
            check(env.contains([Session.tuiViewEnvKey, panel.rawID]), "助手带 TEXO_VIEW_OF=<面板 id>", "\(env)")
            check(!login && ["/tmp", "/private/tmp"].contains(cwd), "绝对路径直接起、目录同面板", "login=\(login) cwd=\(cwd)")
        } else {
            check(false, "助手是终端会话", "\(helper.kind)")
        }
        check(helper.parent == panel.id, "助手挂在面板下面", helper.parent ?? "nil")
        check(helper.title == "\(panel.title) · 终端", "标题是「面板标题 · 终端」", helper.title)
        check(helper.isTUIViewHelper, "按标记认得出它是助手")
        let brokerList = (try? await cli.sessions()) ?? []
        let helpersOnBroker = brokerList.filter { $0.tuiViewTarget == panel.rawID }
        check(helpersOnBroker.count == 1, "失败的那几只都关掉了，broker 上只剩一只",
              "\(helpersOnBroker.map(\.id))")


        check(!model.sidebarSessions.contains { $0.id == helper.id }, "不进侧栏的活动列表")
        check(!model.currentSessions.contains { $0.id == helper.id }, "不在当前工作区里")
        check(model.workspaces.owner(of: helper.id) == nil, "不被认领进任何工作区")
        check(!model.attentionQueue.contains { $0.session.id == helper.id }, "不进待办")
        check(!model.archivedSessions.contains { $0.id == helper.id }, "不进归档")
        check(model.sessionCountsByWorkspace.values.reduce(0, +) == model.currentSessions.count,
              "工作区计数里没有它")


        check(model.presentedExecution(for: now(), in: window)?.id == helper.id, "终端视图摆的是助手")
        model.preparePanel(for: helper)
        check(model.liveTerminalPanes(in: window).contains { $0.session.id == helper.id }, "助手的终端进了那一摞")
        let callsBefore = attachCalls()
        model.requestTUIView(for: panel.id)
        _ = await waitFor(timeout: 1) { false }
        check(model.liveTUIViewHelper(for: now())?.id == helper.id && attachCalls() == callsBefore,
              "活着就复用，不再 attach 一次")
        model.setTUIViewMode(.panel, of: panel.id, in: window)
        check(model.presentedExecution(for: now(), in: window)?.id == panel.id, "切到面板：窗格摆回面板")
        check(model.liveTUIViewHelper(for: now())?.id == helper.id, "切到面板不关助手")
        check(model.liveTerminalPanes(in: window).contains { $0.session.id == helper.id },
              "助手的终端留在那一摞里藏着，切回来是立刻的")
        model.setTUIViewMode(.terminal, of: panel.id, in: window)
        check(model.presentedExecution(for: now(), in: window)?.id == helper.id && attachCalls() == callsBefore,
              "切回终端立刻是原来那只")


        try? FileManager.default.removeItem(at: ready)
        let died = await waitFor(timeout: 5) { model.session(withID: helper.id)?.isDead == true }
        check(died, "助手的 tmux 客户端退出后认得出它死了")
        check(model.presentedExecution(for: now(), in: window) == nil && model.tuiViewRequest(for: now(), in: window) != nil,
              "死掉的助手不露面，窗格请求重建")
        FileManager.default.createFile(atPath: ready.path, contents: Data())
        model.requestTUIView(for: panel.id)
        let replaced = await waitFor(timeout: 10) {
            guard let next = model.liveTUIViewHelper(for: now()) else { return false }
            return next.id != helper.id && model.session(withID: helper.id) == nil
        }
        check(replaced, "死掉的那只被关掉，新建了一只")
        let afterReplace = ((try? await cli.sessions()) ?? []).filter { $0.tuiViewTarget == panel.rawID }
        check(afterReplace.count == 1 && afterReplace.first?.id != helper.rawID,
              "broker 上也只剩新的那一只", "\(afterReplace.map(\.id))")


        try? FileManager.default.removeItem(at: ready)
        if let current = model.liveTUIViewHelper(for: now()) {
            _ = await waitFor(timeout: 5) { model.session(withID: current.id)?.isDead == true }
        }
        model.requestTUIView(for: panel.id)
        let failing = Date()
        let failed = await waitFor(timeout: 30) { model.tuiViewStatus[panel.id]?.isFailed == true }
        print("  · 起不来时 \(String(format: "%.1f", Date().timeIntervalSince(failing))) 秒后停在失败")
        check(failed, "重试窗口用完就停下来说清楚", "\(String(describing: model.tuiViewStatus[panel.id]))")
        check(model.paneExecution(for: now(), in: window)?.waiting?.contains("终端") == true
              && model.tuiViewRequest(for: now(), in: window) == nil,
              "失败之后不再自己重试，窗格里写着怎么办")
        FileManager.default.createFile(atPath: ready.path, contents: Data())
        model.setTUIViewMode(.terminal, of: panel.id, in: window)
        let recovered = await waitFor(timeout: 10) {
            model.tuiViewStatus[panel.id] == nil && model.liveTUIViewHelper(for: now()) != nil
        }
        check(recovered, "再点「终端」就重来一轮并接上")


        let lastHelper = model.liveTUIViewHelper(for: now())
        _ = try? await cli.request(.closeSession(session: panel.rawID))
        let retired = await waitFor(timeout: 10) {
            model.session(withID: panel.id) == nil && lastHelper.map { model.session(withID: $0.id) == nil } != false
        }
        check(retired, "面板关掉后它的助手也关掉了")
        let leftovers = ((try? await cli.sessions()) ?? []).filter { $0.isTUIViewHelper }
        check(leftovers.isEmpty, "broker 上没有遗留的助手", "\(leftovers.map(\.id))")
        return true
    }

    @MainActor
    private static func waitFor(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }
}
