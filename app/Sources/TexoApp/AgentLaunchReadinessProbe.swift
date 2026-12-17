import TexoCore
import Foundation

enum AgentLaunchReadinessProbe {
    @MainActor
    static func run(root: URL) -> Bool {
        let fm = FileManager.default
        let root = root.appendingPathComponent("readiness")
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { root.appendingPathComponent(name) }
        func touch(_ name: String) { fm.createFile(atPath: file(name).path, contents: Data()) }
        func remove(_ name: String) { try? fm.removeItem(at: file(name)) }
        defer { remove("hold-online"); remove("hold-offline") }
        var ok = true
        func check(_ name: String, _ passed: Bool) {
            print("\(passed ? "✓" : "✗") \(name)")
            ok = ok && passed
        }
        let fake = file("texo")
        let script = #"""
        #!/bin/sh
        ROOT="\#(root.path)"
        remote=local
        if [ "$1" = --remote ]; then remote="$2"; shift 2; fi
        echo "$remote $*" >> "$ROOT/calls"
        if [ "$1 $2" = 'agent-tools --json' ]; then
          installed=false
          [ -x "$ROOT/codex" ] && installed=true
          version=$(printf '"%s"' "$(cat "$ROOT/version")")
          [ "$4" = --paths-only ] && version=null
          kind=online
          [ "$3" = --offline ] && kind=offline
          latest='"latest":"3","update_available":true'
          [ "$kind" = offline ] && latest='"update_available":false'
          report=$(printf '{"tools":[{"id":"codex","name":"Codex","installed":%s,"path":"%s/codex","on_path":true,"version":%s,%s,"install_command":"test"}]}' "$installed" "$ROOT" "$version" "$latest")
          touch "$ROOT/waiting-$kind"
          while [ -f "$ROOT/hold-$kind" ]; do sleep 0.01; done
          sleep 0.05
          echo "$report"
          exit 0
        fi
        if [ "$1 $2" = 'agent-tools upgrade' ] || [ "$1 $2" = 'agent-tools install' ]; then
          sleep 0.15
          touch "$ROOT/codex"
          chmod 755 "$ROOT/codex"
          echo 2 > "$ROOT/version"
          echo '✓ installed'
          exit 0
        fi
        exit 2
        """#
        try? script.write(to: fake, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        touch("codex")
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file("codex").path)
        try? "1".write(to: file("version"), atomically: true, encoding: .utf8)
        func offlineCalls() -> Int {
            let calls = (try? String(contentsOf: file("calls"), encoding: .utf8)) ?? ""
            return calls.split(separator: "\n").filter {
                $0 == "local agent-tools --json --offline --paths-only" || $0 == "server agent-tools --json --offline"
            }.count
        }
        let preferences = AgentToolProbeDefaults()
        var clock = Date()
        let tools = AgentTools(ctx: fake, now: { clock }, preferences: preferences)
        touch("hold-online")
        tools.refresh(offline: false)
        check("慢更新查询已挂起", ProbeSupport.waitFor { fm.fileExists(atPath: file("waiting-online").path) })
        let coldStart = Date()
        var cold: Bool?
        Task { cold = await tools.readyForLaunch("codex") }
        check("更新一直不返回，新建仍能独立查安装并继续",
              ProbeSupport.waitFor(timeout: 2) { cold != nil } && cold == true && tools.checking)
        print("  新建安装检查（更新查询挂起）：\(String(format: "%.3f", Date().timeIntervalSince(coldStart))) 秒")
        remove("hold-online")
        check("后台更新正常收尾", ProbeSupport.waitFor { !tools.checking && cold != nil })

        let warmCount = offlineCalls()
        let warmStart = Date()
        var warm: Bool?
        Task { warm = await tools.readyForLaunch("codex") }
        check("连续新建复用可执行路径，不再起登录 shell",
              ProbeSupport.waitFor { warm != nil } && warm == true && offlineCalls() == warmCount)
        print("  已核验路径复用：\(String(format: "%.3f", Date().timeIntervalSince(warmStart))) 秒（含探针轮询）")

        clock = clock.addingTimeInterval(61)
        var first: Bool?
        var second: Bool?
        Task { first = await tools.readyForLaunch("codex") }
        Task { second = await tools.readyForLaunch("codex") }
        check("过期重新检查，同时新建只启动一次离线查询",
              ProbeSupport.waitFor { first != nil && second != nil }
                  && first == true && second == true && offlineCalls() == warmCount + 1)
        check("安装复查保留同版本更新提示", tools.notice(for: "codex") == .update(from: "1", to: "3"))

        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file("codex").path)
        var missing: Bool?
        Task { missing = await tools.readyForLaunch("codex") }
        check("缓存路径不再可执行时重新查，不能继续创建",
              ProbeSupport.waitFor { missing != nil } && missing == false && offlineCalls() == warmCount + 2)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file("codex").path)
        var restored: Bool?
        Task { restored = await tools.readyForLaunch("codex") }
        check("未安装结果不缓存，外部安装后立即重查成功",
              ProbeSupport.waitFor { restored != nil } && restored == true && offlineCalls() == warmCount + 3)

        tools.run(.upgrade, "codex")
        var upgrading: Bool?
        Task { upgrading = await tools.readyForLaunch("codex") }
        check("升级期间不复用安装缓存", ProbeSupport.waitFor { upgrading != nil } && upgrading == false)
        check("升级后重新读取版本", ProbeSupport.waitFor {
            tools.jobs["codex"]?.phase == .succeeded && !tools.checking && tools.statuses["codex"]?.version == "2"
        })

        let isolated = AgentTools(ctx: fake, now: { clock }, preferences: preferences)
        let beforeIsolation = offlineCalls()
        remove("waiting-offline")
        touch("hold-offline")
        isolated.prewarmDuringIsolation("codex")
        check("副本准备期间已经启动安装检查", ProbeSupport.waitFor { fm.fileExists(atPath: file("waiting-offline").path) })
        var isolationReady: Bool?
        Task { isolationReady = await isolated.readyForLaunch("codex") }
        remove("hold-offline")
        check("创建复用同一轮检查", ProbeSupport.waitFor { isolationReady == true } && offlineCalls() == beforeIsolation + 1)
        isolated.prewarmDuringIsolation("codex")
        check("已有可执行路径时不发起额外检查", offlineCalls() == beforeIsolation + 1)

        let remote = AgentTools(ctx: fake, remote: "server", now: { clock }, preferences: preferences)
        let beforeRemote = offlineCalls()
        for attempt in 1...2 {
            var ready: Bool?
            Task { ready = await remote.readyForLaunch("codex") }
            check("远端第 \(attempt) 次都查目标机，不用本机路径缓存",
                  ProbeSupport.waitFor { ready != nil } && ready == true && offlineCalls() == beforeRemote + attempt)
        }

        remove("codex")
        remove("waiting-offline")
        touch("hold-offline")
        let stale = AgentTools(ctx: fake, preferences: preferences)
        var afterInstall: Bool?
        Task { afterInstall = await stale.readyForLaunch("codex") }
        check("安装前的离线查询已挂起", ProbeSupport.waitFor { fm.fileExists(atPath: file("waiting-offline").path) })
        stale.run(.install, "codex")
        check("挂起期间完成安装与新版本复查", ProbeSupport.waitFor {
            stale.jobs["codex"]?.phase == .succeeded && !stale.checking && stale.statuses["codex"]?.installed == true
        })
        remove("hold-offline")
        check("迟到的旧查询不覆盖安装结果，原新建请求重新核验后继续",
              ProbeSupport.waitFor { afterInstall != nil } && afterInstall == true
                  && stale.statuses["codex"]?.installed == true && stale.statuses["codex"]?.version == "2")
        return ok
    }
}
