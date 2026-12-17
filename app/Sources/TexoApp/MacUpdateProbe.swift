import AppKit
import TexoCore
import Foundation

@MainActor
enum MacUpdateProbe {
    static func run() -> Bool {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-mac-update-probe-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = root.appendingPathComponent("texo")
        let script = """
        #!/bin/sh
        case "$2" in
          check) printf '%s\\n' '{"available":true,"supported":true,"release":{"versionName":"new-build","versionCode":100,"build":"1111111111111111111111111111111111111111","notes":"支持 Mac 后台静默下载更新。\\n保留账号、布局与会话，安装失败恢复旧版。","size":42000000}}' ;;
          prepare) printf '%s\\n' '正在下载 50%' '{"stage":"/tmp/verified-test-update"}' ;;
          install)
            [ "$3" = --stage ] && [ "$4" = /tmp/verified-test-update ] &&
            [ "$5" = --wait-pid ] && [ "$6" = "$PPID" ] && [ "$7" = --relaunch ] || exit 1
            touch "$0.installed"
            printf '%s\\n' '已准备更新，退出应用后安装' ;;
          *) exit 1 ;;
        esac
        """
        do {
            try script.write(to: cli, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        } catch {
            print("✗ 更新探针无法准备：\(error)")
            return false
        }
        let suite = "ctx.mac.update.probe.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        var terminated = false
        let updater = MacAppUpdate(
            executable: cli,
            defaults: preferences,
            enabled: true,
            currentBuildSHA: "0000000",
            terminate: { terminated = true }
        )
        var ok = true
        func check(_ label: String, _ condition: Bool) {
            print("\(condition ? "✓" : "✗") \(label)")
            ok = ok && condition
        }
        let windowsBefore = NSApp.windows.count
        updater.check(automatic: true)
        check("后台自动检测并静默准备就绪", ProbeSupport.waitFor { updater.phase == .ready && updater.release?.versionName == "new-build" })
        check("静默检查与下载不弹独立更新窗口", NSApp.windows.count == windowsBefore)
        check("新版说明显示完整", updater.release?.notes.contains("保留账号") == true)
        check("就绪后展示顶栏轻提示入口", updater.showsSidebarIndicator)

        let probeHome = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(probeHome) }
        let session = UIGallery.session("probe-s1", "Probe Session", tool: "codex")
        let model = WorkspaceModel(initialWorkspaces: {
            Workspaces(list: [Workspace(id: "probe", name: "Probe", members: [session.id])], currentID: "probe")
        })
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.ingestForProbe([session])
        defer { model.stop() }
        let bar = SessionTopBarNSView(
            session: session,
            model: model,
            column: .left,
            openedChange: nil,
            remoteLabels: [:],
            updater: updater
        )
        bar.windowState = model.activeWindow
        bar.frame = NSRect(x: 0, y: 0, width: 720, height: AppTheme.topBarHeight)
        bar.syncUpdateControl()
        bar.layoutSubtreeIfNeeded()
        let updateControl = bar.descendants(MacUpdateToolbarButton.self).first
        let updateButton = bar.descendants(NativeCustomButton.self).first { $0.accessibilityIdentifier() == "toolbar-update-button" }
        check(
            "顶栏仅显示 28pt 圆形悬浮更新按钮且不撑高顶栏",
            updateControl?.superview === bar
                && updateControl?.frame.width == MacUpdateToolbarButton.diameter
                && updateControl?.frame.height == MacUpdateToolbarButton.diameter
                && updateButton?.isHidden == false
                && updateButton?.titleText.isEmpty == true
                && bar.intrinsicContentSize.height == AppTheme.topBarHeight
        )

        check("右键菜单保留重启、说明与隐藏", updateButton?.contextMenu?()?.items.count == 3)
        updater.snooze()
        bar.syncUpdateControl()
        bar.layoutSubtreeIfNeeded()
        check("稍后提醒隐藏顶栏入口并记录版本号", !updater.showsSidebarIndicator && updateControl?.superview == nil && preferences.string(forKey: "ctx.update.dismissed") == "100")
        updater.clearSnooze()
        bar.syncUpdateControl()
        bar.layoutSubtreeIfNeeded()
        check("清除稍后状态后重新显示顶栏入口", updater.showsSidebarIndicator && updateControl?.superview === bar)

        updateButton?.performClick(nil)
        bar.syncUpdateControl()
        bar.layoutSubtreeIfNeeded()
        check("安装态保持悬浮圆钮并显示进度环", updateControl?.frame.width == MacUpdateToolbarButton.diameter
              && updateButton?.isEnabled == false && updateButton?.alphaValue == 1
              && updateButton?.descendants(BusyRingLayerView.self).count == 1)
        check("点击顶栏更新按钮直接触发安装并退出", ProbeSupport.waitFor { terminated } && NSApp.windows.count == windowsBefore)

        let receipt = cli.path + ".installed"
        updater.quitBlocked("fixture save failed")
        bar.syncUpdateControl()
        check("保存失败停止转圈，保留安装包且未启动安装器",
              updater.phase == .ready && updater.message == "fixture save failed" && !FileManager.default.fileExists(atPath: receipt))
        terminated = false
        updater.install()
        check("同一安装包可重试退出", ProbeSupport.waitFor { terminated })
        var allowed = false
        updater.installBeforeQuit { allowed = $0 }
        check("本地保存成功后才启动安装器", ProbeSupport.waitFor { allowed && FileManager.default.fileExists(atPath: receipt) })
        check("AppKit 异步退出回调完成后应用正常退出", quitsAfterInstall(cli: cli))
        return ok
    }

    private static func quitsAfterInstall(cli: URL) -> Bool {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.environment = ProcessInfo.processInfo.environment.merging([
            "TEXO_PROBE": "macupdatequit",
            "TEXO_UPDATE_PROBE_CLI": cli.path,
        ]) { _, value in value }
        do { try process.run() }
        catch { print("✗ 无法启动更新退出探针：\(error)"); return false }
        guard ProbeSupport.waitFor(timeout: 8, { !process.isRunning }) else {
            process.terminate()
            process.waitUntilExit()
            return false
        }
        return process.terminationReason == .exit && process.terminationStatus == 0
    }

    static func runQuitChild() -> Never {
        guard let path = ProcessInfo.processInfo.environment["TEXO_UPDATE_PROBE_CLI"] else { exit(1) }
        let app = NSApplication.shared
        let delegate = QuitDelegate()
        app.delegate = delegate
        let updater = MacAppUpdate(executable: URL(fileURLWithPath: path), enabled: true)
        delegate.updater = updater
        Task { @MainActor in
            updater.check()
            while updater.phase == .checking || updater.phase == .downloading {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard updater.phase == .ready else { exit(1) }
            updater.install()
        }
        withExtendedLifetime((delegate, updater)) { app.run() }
        exit(1)
    }

    @MainActor
    private final class QuitDelegate: NSObject, NSApplicationDelegate {
        weak var updater: MacAppUpdate?
        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
            Task { @MainActor in
                // The production delegate also waits for asynchronous saves.
                updater?.installBeforeQuit { sender.reply(toApplicationShouldTerminate: $0) }
            }
            return .terminateLater
        }
    }
}
