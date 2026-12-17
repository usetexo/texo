import AppKit
import TexoCore
import Foundation

///
/// ```sh
/// cargo build -p texo-cli -p texo-broker && swift build --package-path app
/// TEXO_PROBE=remoteinstall app/.build/debug/Context
/// ```
///
///
///
enum RemoteInstallProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
            print(condition ? "✓ \(name)" : "✗ \(name) —— \(detail())")
            ok = ok && condition
        }
        let scratch = ProbeSupport.probeScratch("remoteinstall")
        try? FileManager.default.removeItem(at: scratch)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        func fakeCtx(_ name: String, _ body: String) -> URL {
            let url = scratch.appendingPathComponent(name)
            try? ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }
        func wait(_ installer: RemoteCoreInstaller, _ name: String, timeout: TimeInterval = 20) -> Bool {
            ProbeSupport.waitFor(timeout: timeout) { !installer.isRunning(name) }
        }


        let installer = RemoteCoreInstaller()
        let coreUpdate = fakeCtx("texo-core-update", """
        [ "$1 $2 $3" = "remote update core-peer" ] || exit 7
        echo "✓ core-peer 的独立 Core 已更新，程序与 broker 均已核验"
        """)
        installer.install("core-peer", ctx: coreUpdate, published: true)
        check("独立 Core 走正式更新入口", wait(installer, "core-peer") && installer.jobs["core-peer"]?.phase == .succeeded)

        let good = fakeCtx("texo-good", """
        echo "→ build.host：推预编译的 core（x86_64，7895 KB）…"
        echo "  远端 texo：0caf9b1"
        echo "→ build.host：换掉正在跑的 broker…"
        echo "✓ $3 上装的是 0caf9b1"
        echo "  新建 Agent 会话时自动注入集成，无需安装全局 hook"
        """)
        var finished: Bool?
        installer.install("builder", ctx: good) { finished = $0 }
        check("装好了：结束回调报成功", wait(installer, "builder") && ProbeSupport.waitFor { finished == true },
              "\(String(describing: finished))")
        check("装好了：那一行写的是「✓ … 上装的是」，不是那句提醒",
              installer.jobs["builder"]?.latest == "✓ builder 上装的是 0caf9b1",
              installer.jobs["builder"]?.latest ?? "nil")

        let bad = fakeCtx("texo-bad", """
        echo "→ dev：推预编译的 core（x86_64，7895 KB）…"
        echo "ssh: connect to host dev.lan port 22: Connection refused" >&2
        echo "Error: 远端 dev.lan 上的命令失败（exit status: 255）" >&2
        exit 1
        """)
        installer.install("dev", ctx: bad)
        _ = wait(installer, "dev")
        let failed = installer.jobs["dev"]
        check("装失败：判成失败", failed?.phase == .failed, "\(String(describing: failed?.phase))")
        check("装失败：ssh 那句原话在最后几行里",
              failed?.tail.contains("ssh: connect to host dev.lan port 22: Connection refused") == true,
              failed?.tail.joined(separator: " | ") ?? "nil")

        let counter = scratch.appendingPathComponent("starts")
        let slow = fakeCtx("texo-slow", """
        echo started >> "\(counter.path)"
        echo "→ build：没有现成的，改成推源码去那边编。先检查工具链…"
        sleep 2
        echo "   Compiling texo-session v0.1.0 (/root/.texo/src/crates/texo-session)"
        sleep 30
        """)
        installer.install("build", ctx: slow)
        installer.install("build", ctx: slow)
        _ = ProbeSupport.waitFor(timeout: 5) { installer.jobs["build"]?.latest.contains("Compiling") == true }
        let starts = (try? String(contentsOf: counter, encoding: .utf8))?.split(separator: "\n").count ?? 0
        check("正在装时再点一下不起第二个", starts == 1, "起了 \(starts) 个")
        check("正在装：那一行跟着最新一句走", installer.jobs["build"]?.latest.contains("Compiling texo-session") == true,
              installer.jobs["build"]?.latest ?? "nil")


        if let real = ProbeSupport.locate("texo") {
            let root = ProbeSupport.claimProbeRoot("remoteinstall")
            defer { ProbeSupport.releaseProbeRoot(root) }
            let add = Process()
            add.executableURL = URL(fileURLWithPath: real)
            add.arguments = ["remote", "add", "nohost", "texo-probe-nohost.invalid", "--no-auto"]
            add.standardOutput = FileHandle.nullDevice
            add.standardError = FileHandle.nullDevice
            try? add.run()
            add.waitUntilExit()
            let realInstaller = RemoteCoreInstaller()
            realInstaller.install("nohost", ctx: URL(fileURLWithPath: real))
            let done = wait(realInstaller, "nohost", timeout: 30)
            let job = realInstaller.jobs["nohost"]
            check("真 texo：连不上的机器 30 秒内判完，没卡在看不见的提示上", done)
            check("真 texo：判成失败", job?.phase == .failed, "\(String(describing: job?.phase))")
            check("真 texo：ssh 的原话摆出来了（认得出是哪台、为什么）",
                  job?.tail.contains { $0.contains("texo-probe-nohost.invalid") } == true,
                  job?.tail.joined(separator: " | ") ?? "nil")
            print("  真 texo 最后几行：\n    " + (job?.tail.joined(separator: "\n    ") ?? ""))
        } else {
            print("  ! 找不到 ctx（先 cargo build -p texo-cli），第二段跳过")
        }


        let sha = Build.sha
        let rows: [(Remote, String?, String?)] = [
            (Remote(name: "builder", host: "build.host", state: .up(build: "b83e6e36", home: "/root", machine: nil), socket: "/tmp/a"), "b83e6e36", nil),
            (Remote(name: "dev", host: "dev.lan", state: .failed(message: "ssh: connect to host dev.lan port 22: Connection refused"), socket: "/tmp/b"), nil, nil),
            (Remote(name: "build", host: "build.lan", state: .up(build: "f9842ed", home: "/root", machine: nil), socket: "/tmp/c"), "f9842ed", nil),
            (Remote(name: "old", host: "old.lan", state: .up(build: "f9842ed", home: "/root", machine: nil), socket: "/tmp/d"), "f9842ed", nil),
            (Remote(name: "idle", host: "idle.lan", state: .up(build: sha, home: "/root", machine: nil), socket: "/tmp/e"), nil, nil),
            (Remote(name: "core-peer", host: "relay:core-1234567890",
                    state: .up(build: "b83e6e36", home: "/root", machine: nil),
                    socket: "/tmp/core"), "b83e6e36", "worker-node"),
            (Remote(name: "mac-123456789abc", host: "relay:mac-123456789abc",
                    state: .up(build: "2dd88478", home: "/Users/demo", machine: nil),
                    socket: "/tmp/g"), "2dd88478", "demo-agent"),
            (Remote(name: "macbook-pro", host: "demo@MacBook-Pro.local",
                    state: .failed(message: "ssh: connect to host macbook-pro.local port 22: Connection refused"),
                    socket: "/tmp/f", isSelf: true), nil, "我的 MacBook Pro"),
        ]
        var items: [NSView] = []
        for (index, row) in rows.enumerated() {
            if index > 0 { items.append(ToolKit.divider()) }
            items.append(SettingsKit.padded(RemoteRowView(remote: row.0, label: row.2 ?? row.0.name, job: installer.jobs[row.0.name],
                                                          toggle: {}, remove: {}, install: {}, rename: {}), vertical: 13))
        }
        let hosting = ToolPageView(insets: NSEdgeInsets(top: 28, left: 28, bottom: 28, right: 28))
        hosting.setContent([SettingsKit.card("远端机器", items: items)])
        hosting.frame = NSRect(x: 0, y: 0, width: 1040, height: 820)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.6))
        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-remoteinstall.png"
        if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            print("✓ 画在 \(path)")
        }
        window.orderOut(nil)
        return ok
    }
}
