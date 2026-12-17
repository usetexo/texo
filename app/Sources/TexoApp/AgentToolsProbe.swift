import AppKit
import TexoCore
import SwiftUI

///
enum AgentToolsProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
            print(condition ? "✓ \(name)" : "✗ \(name) —— \(detail())")
            ok = ok && condition
        }
        let scratch = ProbeSupport.probeScratch("agenttools")
        try? FileManager.default.removeItem(at: scratch)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        // Explicit heap-backed API; never touch either real application's domain.
        let preferences = AgentToolProbeDefaults()
        let dismissedKey = "agentTools.dismissedVersions"


        let state = scratch.appendingPathComponent("upgraded")
        let starts = scratch.appendingPathComponent("starts")
        let fake = scratch.appendingPathComponent("texo")
        let remoteStarts = scratch.appendingPathComponent("remote-starts")
        let script = #"""
        #!/bin/sh
        STATE="\#(state.path)"
        if [ "$1" = "--remote" ]; then
          remote="$2"; shift 2
          if [ "$remote" = "offline" ]; then
            echo 'ssh: connect to host offline: Connection refused' >&2
            exit 255
          fi
          if [ "$1 $2" = "agent-tools --json" ]; then
            echo 'remote login banner'
            printf '{"tools":['
            comma=''
            for tool in claude codex opencode deepseek kimi grok; do
              installed=false
              [ -f "$STATE-$remote-$tool" ] && installed=true
              printf '%s{"id":"%s","name":"%s","installed":%s,"on_path":true,"update_available":false,"install_command":"remote installer"}' "$comma" "$tool" "$tool" "$installed"
              comma=','
            done
            echo ']}'
            exit 0
          fi
          echo "$remote $*" >> "\#(remoteStarts.path)"
          echo "downloading $3 on $remote"
          sleep 0.1
          touch "$STATE-$remote-$3"
          echo "✓ installed $3 on $remote"
          exit 0
        fi
        if [ "$1 $2" = "agent-tools --json" ]; then
          if [ -f "$STATE" ]; then codex='"version":"0.156.1","latest":"0.156.1","update_available":false'
          else codex='"version":"0.155.1","latest":"0.156.1","update_available":true'; fi
          cat <<EOF
        {"tools":[
         {"id":"claude","name":"Claude Code","installed":true,"path":"/opt/homebrew/bin/claude","on_path":true,"version":"2.1.281","method_label":"Homebrew cask claude-code@latest","latest":"2.1.281","update_available":false,"upgrade_command":"brew upgrade --cask claude-code@latest","install_command":"curl -fsSL https://claude.ai/install.sh | bash"},
         {"id":"codex","name":"Codex","installed":true,"path":"/Users/u/.local/bin/codex","on_path":true,$codex,"method_label":"官方安装包","upgrade_command":"'/Users/u/.local/bin/codex' update","install_command":"curl -fsSL https://chatgpt.com/codex/install.sh | CODEX_NON_INTERACTIVE=1 sh"},
         {"id":"opencode","name":"OpenCode","installed":false,"on_path":false,"update_available":false,"install_command":"curl -fsSL https://opencode.ai/install | bash"}
        ]}
        EOF
          exit 0
        fi
        if [ "$1 $2 $3" = "agent-tools upgrade codex" ]; then
          echo started >> "\#(starts.path)"
          echo "$ '/Users/u/.local/bin/codex' update"
          sleep 1
          printf '==> Downloading Codex CLI\r==> Installing standalone package\n'
          touch "$STATE"
          echo "✓ Codex 已升到 0.156.1（原来 0.155.1）"
          exit 0
        fi
        if [ "$1 $2 $3" = "agent-tools install opencode" ]; then
          echo "$ curl -fsSL https://opencode.ai/install | bash"
          echo "curl: (6) Could not resolve host: opencode.ai" >&2
          echo "Error: \`curl -fsSL https://opencode.ai/install | bash\` 退出码 6" >&2
          exit 1
        fi
        exit 2
        """#
        try? script.write(to: fake, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

        let tools = AgentTools(ctx: fake, preferences: preferences)
        tools.refresh(offline: false)
        check("查：三家都报上来了", ProbeSupport.waitFor { !tools.checking && tools.statuses.count == 3 },
              "\(tools.statuses.keys.sorted())")
        check("查：codex 有新版，横幅要亮", tools.notice(for: "codex") == .update(from: "0.155.1", to: "0.156.1"),
              "\(String(describing: tools.notice(for: "codex")))")
        check("查：claude 已是最新，横幅不亮", tools.notice(for: "claude") == nil)
        check("查：opencode 没装，横幅说没装", tools.notice(for: "opencode") == .missing)

        tools.run(.upgrade, "codex")
        tools.run(.upgrade, "codex")
        check("升：跑着的时候显示进度", tools.isRunning("codex"))
        check("升：办完判成功，那一行是 ✓ 那句",
              ProbeSupport.waitFor(timeout: 10) { tools.jobs["codex"]?.phase == .succeeded }
                  && tools.jobs["codex"]?.latest == "✓ Codex 已升到 0.156.1（原来 0.155.1）",
              tools.jobs["codex"]?.latest ?? "nil")
        let startCount = (try? String(contentsOf: starts, encoding: .utf8))?.split(separator: "\n").count ?? 0
        check("升：跑着时再点一下不起第二个", startCount == 1, "起了 \(startCount) 个")
        check("升：回车刷新的进度也按行收了",
              tools.jobs["codex"]?.tail.contains("==> Installing standalone package") == true,
              tools.jobs["codex"]?.tail.joined(separator: " | ") ?? "nil")
        check("升完自己回头再查：版本换了，横幅不亮了",
              ProbeSupport.waitFor(timeout: 10) { !tools.checking && tools.statuses["codex"]?.version == "0.156.1" }
                  && tools.notice(for: "codex") == nil,
              "\(String(describing: tools.statuses["codex"]?.version))")

        tools.run(.install, "opencode")
        _ = ProbeSupport.waitFor(timeout: 10) { !tools.isRunning("opencode") }
        let failed = tools.jobs["opencode"]
        check("装失败：判成失败", failed?.phase == .failed, "\(String(describing: failed?.phase))")
        check("装失败：curl 那句原话在最后几行里",
              failed?.tail.contains("curl: (6) Could not resolve host: opencode.ai") == true,
              failed?.tail.joined(separator: " | ") ?? "nil")
        check("没装的横幅不能 ×（不装面板就用不了）", {
            tools.dismiss("opencode")
            return tools.notice(for: "opencode") == .missing
        }())

        let older = AgentTools(ctx: fake, preferences: preferences)
        older.stage([AgentToolStatus(id: "claude", name: "Claude Code", installed: true, version: "2.1.280",
                                     latest: "2.1.281", updateAvailable: true)])
        older.dismiss("claude")
        check("× 掉之后这一版不再亮", older.notice(for: "claude") == nil)
        older.stage([AgentToolStatus(id: "claude", name: "Claude Code", installed: true, version: "2.1.280",
                                     latest: "2.1.282", updateAvailable: true)])
        check("再出新版照样亮", older.notice(for: "claude") == .update(from: "2.1.280", to: "2.1.282"),
              "\(String(describing: older.notice(for: "claude")))")

        let remote = AgentTools(ctx: fake, remote: "uwadev", preferences: preferences)
        let other = AgentTools(ctx: fake, remote: "another", preferences: preferences)
        remote.refresh(offline: false)
        other.refresh(offline: false)
        check("远端：各家没装，与本机状态分开",
              ProbeSupport.waitFor { !remote.checking && !other.checking }
                  && AgentToolStatus.order.allSatisfy { remote.notice(for: $0) == .missing },
              remote.checkFailure ?? "\(remote.statuses)")
        for id in AgentToolStatus.order {
            remote.run(.install, id)
            remote.run(.install, id)
            check("远端安装 \(id)：成功、进度来自 uwadev",
                  ProbeSupport.waitFor { remote.jobs[id]?.phase == .succeeded }
                      && remote.jobs[id]?.latest == "✓ installed \(id) on uwadev")
        }
        check("远端装后复查各家都在",
              ProbeSupport.waitFor { !remote.checking && remote.statuses.values.allSatisfy(\.installed) })
        check("另一台服务器仍全没装，本机失败状态保留",
              other.statuses.values.allSatisfy { !$0.installed }
                  && other.jobs.isEmpty && tools.jobs["opencode"]?.phase == .failed)
        remote.run(.upgrade, "codex")
        check("远端升级也带目的地", ProbeSupport.waitFor { remote.jobs["codex"]?.phase == .succeeded })
        let remoteCalls = (try? String(contentsOf: remoteStarts, encoding: .utf8))?.split(separator: "\n") ?? []
        check("各家安装和一次升级，不重复、不跑本机", remoteCalls.count == AgentToolStatus.order.count + 1
              && remoteCalls.last == "uwadev agent-tools upgrade codex", "\(remoteCalls)")
        let offline = AgentTools(ctx: fake, remote: "offline", preferences: preferences)
        offline.refresh(offline: false)
        check("SSH 失败不当作没安装", ProbeSupport.waitFor { !offline.checking }
              && offline.statuses.isEmpty && offline.checkFailure?.contains("Connection refused") == true)
        check("同一远端多面板共用任务，不同目的地隔离",
              AgentTools.forRemote("uwadev") === AgentTools.forRemote("uwadev")
                  && AgentTools.forRemote("uwadev") !== AgentTools.forRemote("another")
                  && AgentTools.forRemote(nil) === AgentTools.shared)


        if let real = ProbeSupport.locate("texo") {
            let live = AgentTools(ctx: URL(fileURLWithPath: real), preferences: preferences)
            live.refresh(offline: false)
            let done = ProbeSupport.waitFor(timeout: 40) { !live.checking && live.checkedAt != nil }
            check("真 texo：40 秒内查完", done)
            check("真 texo：各家都报上来了", live.statuses.count == AgentToolStatus.order.count,
                  live.checkFailure ?? "\(live.statuses.keys.sorted())")
            for id in AgentToolStatus.order {
                guard let status = live.statuses[id] else { continue }
                let version = status.installed ? (status.version ?? "版本报不出来") : "没装"
                let latest = status.latest.map { "最新 \($0)" } ?? status.latestError.map { "没问到新版：\($0)" } ?? ""
                print("  \(status.name)：\(version) · \(status.methodLabel ?? "") · \(status.path ?? "") \(latest)")
                if status.installed {
                    check("真 texo：\(status.name) 报得出版本", status.version != nil)
                }
            }
        } else {
            print("  ! 找不到 ctx（先 cargo build -p texo-cli），第二段跳过")
        }


        preferences.removeObject(forKey: dismissedKey)
        let staged = AgentTools(ctx: fake, preferences: preferences)
        staged.stage(
            [
                AgentToolStatus(id: "claude", name: "Claude Code", installed: true, path: "/opt/homebrew/bin/claude",
                                version: "2.1.280", methodLabel: "Homebrew cask claude-code@latest", latest: "2.1.281",
                                updateAvailable: true, upgradeCommand: "brew upgrade --cask claude-code@latest"),
                AgentToolStatus(id: "codex", name: "Codex", installed: true, path: "/Users/u/.local/bin/codex",
                                version: "0.155.1", methodLabel: "官方安装包", latest: "0.156.1", updateAvailable: true,
                                upgradeCommand: "'/Users/u/.local/bin/codex' update"),
                AgentToolStatus(id: "opencode", name: "OpenCode", installed: false,
                                installCommand: "curl -fsSL https://opencode.ai/install | bash"),
                AgentToolStatus(id: "deepseek", name: "DeepSeek", installed: true, path: "/Users/u/.texo/deepseek/dsh/bin/dsh",
                                onPath: false, version: "0.1.5-rc.3", methodLabel: "texo 替你装的", latest: "0.1.5-rc.3"),
            ],
            jobs: ["codex": .init(kind: .upgrade, phase: .running, latest: "==> Downloading Codex CLI", tail: [])]
        )
        let settings = NativeControlMount(make: { AgentToolsSettingsPart(tools: staged).view }) { _ in }
            .padding(28)
            .frame(width: 640, height: 500, alignment: .top)
            .background(AppTheme.canvas)

        let style = AgentPaneStyle.current
        func banner(_ id: String, _ status: AgentToolStatus, job: AgentTools.Job? = nil) -> some View {
            let one = AgentTools(ctx: fake, preferences: preferences)
            one.stage([status], jobs: job.map { [id: $0] } ?? [:])
            let composer = RoundedRectangle(cornerRadius: style.composerRadius, style: .continuous)
            return VStack(spacing: 0) {
                AgentToolBanner(toolID: id, attached: true, tools: one)
                composer.fill(style.card)
                    .overlay(composer.stroke(style.ring, lineWidth: 1))
                    .frame(height: 44)
                    .frame(maxWidth: style.columnWidth)
            }
        }
        let claude = AgentToolStatus(id: "claude", name: "Claude Code", installed: true, version: "2.1.280",
                                     latest: "2.1.281", updateAvailable: true)
        let codexMissing = AgentToolStatus(id: "codex", name: "Codex", installed: false)
        let deepseekMissing = AgentToolStatus(
            id: "deepseek", name: "DeepSeek", installed: false,
            installCommand: "npm 装 @deepseek-ai/dsh 到 ~/.texo/deepseek/dsh（没有 Node 先装一份到 ~/.texo/deepseek/node）")
        let pane = VStack(spacing: 18) {
            banner("claude", claude)
            banner("codex", codexMissing)
            banner("deepseek", deepseekMissing)
            banner("deepseek", deepseekMissing, job: .init(kind: .install, phase: .running,
                                                        latest: "下载 https://nodejs.org/dist/v22.23.3/node-v22.23.3-darwin-arm64.tar.gz", tail: []))
            banner("claude", claude, job: .init(kind: .upgrade, phase: .running,
                                                latest: "==> Downloading Claude Code 2.1.281", tail: []))
            banner("claude", claude, job: .init(kind: .upgrade, phase: .succeeded,
                                                latest: "✓ Claude Code 已升到 2.1.281（原来 2.1.280）", tail: []))
            banner("codex", codexMissing, job: .init(kind: .install, phase: .failed, latest: "", tail: [
                "$ curl -fsSL https://chatgpt.com/codex/install.sh | CODEX_NON_INTERACTIVE=1 sh",
                "curl: (6) Could not resolve host: chatgpt.com",
                "Error: `curl … | sh` 退出码 6",
            ]))
            HStack(alignment: .top, spacing: 16) {
                banner("claude", claude, job: .init(kind: .upgrade, phase: .running,
                                                    latest: "==> Fetching downloads for: claude-code@latest", tail: []))
                banner("claude", claude)
            }
            .frame(width: 712)
            AgentToolBanner(toolID: "codex", afterInstall: "点上面的「接回」就能用", tools: {
                let one = AgentTools(ctx: fake, preferences: preferences)
                one.stage([codexMissing])
                return one
            }())
            .frame(maxWidth: 520)
        }
        .padding(24)
        .frame(width: 760)
        .background(style.canvas)

        AgentTools.shared.stage([claude])
        let live = AgentStreamModel(probeSessionID: "agenttools", agentTool: "claude")
        for line in [
            #"{"type":"session_started","seq":1,"agent":"claude","cwd":"/Users/u/proj","capabilities":["prompt","images","model_select"]}"#,
            #"{"type":"configuration_applied","seq":2,"model":"claude-opus-5-5[1m]"}"#,
            #"{"type":"user_message","seq":3,"text":"把发布脚本里的锁改成 flock"}"#,
            #"{"type":"assistant_message","seq":4,"text":"改好了：`build.sh` 开头拿 `flock -n 9`，拿不到就报是谁在发。"}"#,
        ] {
            live.ingestForProbe(line)
        }
        let inPane = AgentStreamView(model: live).frame(width: 900, height: 520)
        let remoteMissing = AgentTools(ctx: fake, remote: "worker-dev", preferences: preferences)
        remoteMissing.stage(AgentToolStatus.order.map {
            AgentToolStatus(id: $0, name: AgentToolRow.fallbackName($0), installed: false)
        })
        let remotePane = VStack(spacing: 18) {
            ForEach(AgentToolStatus.order, id: \.self) { id in
                AgentToolBanner(toolID: id, tools: remoteMissing)
            }
            AgentToolBanner(toolID: "codex", tools: offline)
            AgentToolBanner(toolID: "codex", tools: remote)
        }.padding(24).frame(width: 760).background(style.canvas)
        AgentTools.forRemote("uwadev").stage(Array(remoteMissing.statuses.values))
        let remoteStream = AgentStreamModel(probeSessionID: "remote-tools", agentTool: "codex", agentRemote: "uwadev")
        remoteStream.error = "连 /root/.texo/run/s-jg6jbk.sock 失败：No such file or directory (os error 2)"
        let remoteInPane = AgentStreamView(model: remoteStream).frame(width: 900, height: 520)

        let quiet = AgentTools(ctx: fake, preferences: preferences)
        quiet.stage([
            AgentToolStatus(id: "claude", name: "Claude Code", installed: true, version: "2.1.281", latest: "2.1.281"),
            AgentToolStatus(id: "opencode", name: "OpenCode", installed: false),
        ])
        check("侧栏：都是最新、没装的那家也不在 —— 一行都没有", AgentToolsBarView.shown(in: quiet).isEmpty,
              "\(AgentToolsBarView.shown(in: quiet))")
        let quietBar = AgentToolsBarView(tools: quiet)
        check("侧栏：一行都没有时不占地方", quietBar.intrinsicContentSize.height < 1, "高 \(quietBar.intrinsicContentSize.height)")
        let two = AgentTools(ctx: fake, preferences: preferences)
        two.stage([
            claude,
            AgentToolStatus(id: "codex", name: "Codex", installed: true, version: "0.155.1", latest: "0.156.1",
                            updateAvailable: true, upgradeCommand: "'/Users/u/.local/bin/codex' update"),
            AgentToolStatus(id: "opencode", name: "OpenCode", installed: false),
        ])
        check("侧栏：两家有新版就两行，没装的 OpenCode 不在", AgentToolsBarView.shown(in: two) == ["claude", "codex"],
              "\(AgentToolsBarView.shown(in: two))")
        check("设置：各家始终都在、顺序没变",
              AgentToolsSettingsPart(tools: two).view.descendants(AgentToolRowView.self).count == AgentToolStatus.order.count,
              "\(AgentToolsSettingsPart(tools: two).view.descendants(AgentToolRowView.self).count) 行")
        func bar(_ job: AgentTools.Job) -> some View {
            let one = AgentTools(ctx: fake, preferences: preferences)
            one.stage([claude], jobs: ["claude": job])
            return NativeControlMount(make: { AgentToolsBarView(tools: one) }) { _ in }
        }
        let sidebar = VStack(spacing: 14) {
            NativeControlMount(make: { AgentToolsBarView(tools: two) }) { _ in }
            bar(.init(kind: .upgrade, phase: .running, latest: "==> Downloading Claude Code 2.1.281", tail: []))
            bar(.init(kind: .upgrade, phase: .succeeded, latest: "✓ Claude Code 已升到 2.1.281（原来 2.1.280）", tail: []))
            bar(.init(kind: .upgrade, phase: .failed, latest: "", tail: [
                "$ brew upgrade --cask claude-code@latest",
                "Error: Download failed on Cask 'claude-code@latest' with message: Timeout was reached",
            ]))
        }
        .frame(width: 260)
        .padding(.vertical, 12)
        .background(AppTheme.sidebar)

        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-agenttools.png"
        let running = AgentTools.Job(kind: .upgrade, phase: .running,
                                     latest: "==> Fetching downloads for: claude-code@latest", tail: [])
        for (name, view, prepare) in [
            ("settings", AnyView(settings), {}), ("pane", AnyView(pane), {}),
            ("inpane", AnyView(inPane), { AgentTools.shared.stage([claude]) }),
            ("inpane-running", AnyView(inPane), { AgentTools.shared.stage([claude], jobs: ["claude": running]) }),
            ("sidebarbar", AnyView(sidebar), {}),
            ("remote", AnyView(remotePane), {}),
            ("remote-inpane", AnyView(remoteInPane), {}),
        ] as [(String, AnyView, () -> Void)] {
            prepare()
            let hosting = NSHostingView(rootView: view)
            let size = hosting.fittingSize
            hosting.frame = NSRect(x: 0, y: 0, width: max(size.width, 260), height: max(size.height, 120))
            let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = hosting
            window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
            window.makeKeyAndOrderFront(nil)
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.6))
            guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
                check("\(name)：取得到位图", false)
                continue
            }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            var colors = Set<UInt32>()
            for y in stride(from: 0, to: rep.pixelsHigh, by: 3) {
                for x in stride(from: 0, to: rep.pixelsWide, by: 3) {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                    colors.insert(UInt32(c.redComponent * 255) << 16 | UInt32(c.greenComponent * 255) << 8
                        | UInt32(c.blueComponent * 255))
                }
            }
            check("\(name)：画出东西了", colors.count > 20, "只有 \(colors.count) 种颜色")
            let file = path.replacingOccurrences(of: ".png", with: "-\(name).png")
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
            print("✓ 画在 \(file)（\(Int(hosting.bounds.width))×\(Int(hosting.bounds.height))）")
            window.orderOut(nil)
        }

        let home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("texo-agenttools-side-\(ProcessInfo.processInfo.processIdentifier)")
        setenv("TEXO_HOME", home.path, 1)
        defer { try? FileManager.default.removeItem(at: home) }
        AgentTools.shared.stage(
            [claude, AgentToolStatus(id: "codex", name: "Codex", installed: true, version: "0.155.1",
                                     latest: "0.156.1", updateAvailable: true)]
        )
        let side = NSHostingView(rootView: SidebarView(model: WorkspaceModel()).frame(width: 260, height: 620))
        side.frame = NSRect(x: 0, y: 0, width: 260, height: 620)
        let sideWindow = NSWindow(contentRect: side.frame, styleMask: [.titled], backing: .buffered, defer: false)
        sideWindow.contentView = side
        sideWindow.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        sideWindow.makeKeyAndOrderFront(nil)
        side.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.6))
        if let rep = side.bitmapImageRepForCachingDisplay(in: side.bounds) {
            side.cacheDisplay(in: side.bounds, to: rep)
            let file = path.replacingOccurrences(of: ".png", with: "-realsidebar.png")
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
            print("✓ 画在 \(file)（真侧栏）")
        }
        sideWindow.orderOut(nil)
        return ok
    }
}
