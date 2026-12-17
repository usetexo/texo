import AppKit
import Foundation
import TexoCore
import Testing
@testable import TexoApp

@MainActor
@Suite(.serialized, AppKitTestScope())
struct MacAppUpdateTests {
    private static func makeFixtureCLI(in dir: URL, scriptBody: String) throws -> URL {
        let cli = dir.appendingPathComponent("texo")
        try ("#!/bin/sh\n" + scriptBody + "\n").write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        return cli
    }

    private static func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return condition()
    }

    @Test func automaticCheckSilentlyDownloadsToReadyWithoutOpeningWindows() async throws {
        _ = NSApplication.shared
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("mac-update-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let cli = try Self.makeFixtureCLI(in: temp, scriptBody: """
        case "$2" in
          check) printf '%s\\n' '{"available":true,"supported":true,"release":{"versionName":"0.12.1","versionCode":200,"build":"1111111111111111111111111111111111111111","notes":"Silent background download.","size":10485760}}' ;;
          prepare) printf '%s\\n' 'Downloading 50%' '{"stage":"/tmp/stage-200"}' ;;
          *) exit 1 ;;
        esac
        """)
        let suite = "com.usetexo.tests.mac-update.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        let updater = MacAppUpdate(
            executable: cli,
            defaults: defaults,
            enabled: true,
            currentBuildSHA: "0000000"
        )
        updater.check(automatic: true)
        let reachedReady = await Self.waitUntil { updater.phase == .ready }
        #expect(reachedReady)
        #expect(updater.release?.versionName == "0.12.1")
        #expect(updater.showsSidebarIndicator)
        #expect(updater.hasStagedUpdate)
        let newWindows = Set(NSApp.windows.map(ObjectIdentifier.init)).subtracting(existingWindows)
        #expect(newWindows.isEmpty)
    }

    @Test func snoozeSuppressesNewerVersionsFor24HoursAndReappearsWhenExpired() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("mac-update-snooze-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let stateFile = temp.appendingPathComponent("version")
        try "200".write(to: stateFile, atomically: true, encoding: .utf8)
        let cli = try Self.makeFixtureCLI(in: temp, scriptBody: """
        ver=$(cat "\(stateFile.path)")
        case "$2" in
          check) printf '%s\\n' '{"available":true,"supported":true,"release":{"versionName":"v'"$ver"'","versionCode":'"$ver"',"notes":"Build '"$ver"'","size":1048576}}' ;;
          prepare) printf '%s\\n' '{"stage":"/tmp/stage-'"$ver"'"}' ;;
          *) exit 1 ;;
        esac
        """)
        let suite = "com.usetexo.tests.mac-update.snooze.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let updater = MacAppUpdate(
            executable: cli,
            defaults: defaults,
            enabled: true,
            checkInterval: 60,
            snoozeInterval: 24 * 3600,
            currentBuildSHA: "0000000",
            now: { now }
        )

        updater.check(automatic: true)
        #expect(await Self.waitUntil { updater.phase == .ready && updater.release?.versionCode == 200 })
        #expect(updater.showsSidebarIndicator)

        updater.snooze()
        #expect(!updater.showsSidebarIndicator)
        #expect(updater.isSnoozed)

        // Advance past check interval (2h < 24h) and publish a newer build (201).
        now = now.addingTimeInterval(2 * 3600)
        try "201".write(to: stateFile, atomically: true, encoding: .utf8)
        updater.check(automatic: true)
        #expect(await Self.waitUntil { updater.release?.versionCode == 201 })
        // Still snoozed within 24h despite newer build.
        #expect(updater.phase == .ready)
        #expect(!updater.showsSidebarIndicator)

        // Advance past 24h snooze expiration.
        now = now.addingTimeInterval(22 * 3600 + 1)
        updater.refreshSnoozeExpiration()
        #expect(!updater.isSnoozed)
        #expect(updater.showsSidebarIndicator)

        // Manual check also clears an active snooze immediately.
        updater.snooze()
        #expect(!updater.showsSidebarIndicator)
        updater.check(automatic: false)
        #expect(!updater.isSnoozed)
        #expect(updater.showsSidebarIndicator)
    }

    @Test func silentRefreshKeepsReadyStateDuringUpdateAndPreservesStageOnFailure() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("mac-update-refresh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let modeFile = temp.appendingPathComponent("mode")
        try "v1".write(to: modeFile, atomically: true, encoding: .utf8)
        let cli = try Self.makeFixtureCLI(in: temp, scriptBody: """
        mode=$(cat "\(modeFile.path)")
        case "$mode:$2" in
          v1:check) printf '%s\\n' '{"available":true,"supported":true,"release":{"versionName":"v1","versionCode":100,"build":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","notes":"First","size":1000}}' ;;
          v1:prepare) printf '%s\\n' '{"stage":"/tmp/stage-v1"}' ;;
          fail-prepare:check) printf '%s\\n' '{"available":true,"supported":true,"release":{"versionName":"v2","versionCode":200,"build":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","notes":"Second","size":2000}}' ;;
          fail-prepare:prepare) exit 1 ;;
          v2:check) printf '%s\\n' '{"available":true,"supported":true,"release":{"versionName":"v2","versionCode":200,"build":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","notes":"Second","size":2000}}' ;;
          v2:prepare) printf '%s\\n' '{"stage":"/tmp/stage-v2"}' ;;
          *) exit 1 ;;
        esac
        """)
        let suite = "com.usetexo.tests.mac-update.refresh.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let updater = MacAppUpdate(
            executable: cli,
            defaults: defaults,
            enabled: true,
            checkInterval: 60,
            currentBuildSHA: "0000000",
            now: { now }
        )

        updater.check(automatic: true)
        #expect(await Self.waitUntil { updater.phase == .ready && updater.release?.versionCode == 100 })

        // Background prepare fails for v2 -> must keep v1 .ready untouched.
        now = now.addingTimeInterval(120)
        try "fail-prepare".write(to: modeFile, atomically: true, encoding: .utf8)
        updater.check(automatic: true)
        #expect(updater.silentRefreshRunning)
        #expect(await Self.waitUntil { !updater.silentRefreshRunning })
        #expect(updater.phase == .ready)
        #expect(updater.release?.versionCode == 100)
        #expect(updater.showsSidebarIndicator)

        // Background prepare succeeds for v2 -> swaps cleanly to v2 without leaving .ready.
        now = now.addingTimeInterval(600)
        try "v2".write(to: modeFile, atomically: true, encoding: .utf8)
        updater.check(automatic: true)
        #expect(await Self.waitUntil { updater.release?.versionCode == 200 })
        #expect(updater.phase == .ready)
        #expect(updater.showsSidebarIndicator)
    }

    @Test func manualCheckFailureEntersFailedWhileAutomaticFailureStaysQuiet() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("mac-update-fail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let cli = try Self.makeFixtureCLI(in: temp, scriptBody: """
        echo 'Network unreachable' >&2
        exit 1
        """)
        let suite = "com.usetexo.tests.mac-update.fail.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let updater = MacAppUpdate(
            executable: cli,
            defaults: defaults,
            enabled: true,
            currentBuildSHA: "0000000"
        )
        updater.check(automatic: true)
        #expect(updater.phase == .checking)
        #expect(await Self.waitUntil { updater.phase == .idle })
        #expect(!updater.showsSidebarIndicator)

        updater.check(automatic: false)
        #expect(await Self.waitUntil { updater.phase == .failed })
        #expect(!updater.hasStagedUpdate)
        #expect(!updater.showsSidebarIndicator)
        #expect(updater.message.contains("Network unreachable"))
    }

    @Test func installFailureKeepsStagedSidebarIndicatorUntilSnoozed() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("mac-update-install-fail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let cli = try Self.makeFixtureCLI(in: temp, scriptBody: """
        case "$2" in
          check) printf '%s\\n' '{"available":true,"supported":true,"release":{"versionName":"0.12.2","versionCode":202,"notes":"Fix","size":1000}}' ;;
          prepare) printf '%s\\n' '{"stage":"/tmp/stage-202"}' ;;
          install) echo 'Permission denied' >&2; exit 1 ;;
          *) exit 1 ;;
        esac
        """)
        let suite = "com.usetexo.tests.mac-update.install-fail.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        var quitRequests = 0
        let updater = MacAppUpdate(
            executable: cli,
            defaults: defaults,
            enabled: true,
            currentBuildSHA: "0000000",
            terminate: { quitRequests += 1 }
        )
        updater.check(automatic: true)
        #expect(await Self.waitUntil { updater.phase == .ready })
        #expect(updater.hasStagedUpdate)
        #expect(updater.showsSidebarIndicator)

        updater.install()
        #expect(updater.phase == .installing)
        #expect(updater.showsSidebarIndicator)

        var allowed = true
        updater.installBeforeQuit { allowed = $0 }
        #expect(await Self.waitUntil { updater.phase == .failed })
        #expect(await Self.waitUntil { quitRequests == 1 })
        #expect(!allowed)
        #expect(updater.hasStagedUpdate)
        #expect(updater.showsSidebarIndicator)
        #expect(updater.message.contains("Permission denied"))

        updater.snooze()
        #expect(!updater.showsSidebarIndicator)
    }

    @Test func topBarShowsAndClicksFloatingGlassUpdateButtonWithoutOverlapOrPopovers() async throws {
        _ = NSApplication.shared
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("mac-update-click-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let cli = try Self.makeFixtureCLI(in: temp, scriptBody: """
        case "$2" in
          check) printf '%s\\n' '{"available":true,"supported":true,"release":{"versionName":"0.12.1","versionCode":200,"notes":"Single button update.","size":10485760}}' ;;
          prepare) printf '%s\\n' '{"stage":"/tmp/stage-200"}' ;;
          install) printf '%s\\n' '已准备更新，退出应用后安装' ;;
          *) exit 1 ;;
        esac
        """)
        let suite = "com.usetexo.tests.mac-update.button.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        var terminated = false
        let updater = MacAppUpdate(
            executable: cli,
            defaults: defaults,
            enabled: true,
            currentBuildSHA: "0000000",
            terminate: { terminated = true }
        )

        let session = UIGallery.session("s1", "Fix nginx rate limit", tool: "codex")
        let rightSession = UIGallery.session("s2", "Right pane", tool: "codex")
        let model = WorkspaceModel(initialWorkspaces: {
            Workspaces(list: [Workspace(id: "a", name: "Workspace A", members: [session.id, rightSession.id])], currentID: "a")
        })
        defer { model.stop() }
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.ingestForProbe([session, rightSession])

        let openedChange = WorkspaceModel.OpenedChange(session: session.id, directory: "/tmp/demo", path: "SessionTopBar.swift")
        let bar = SessionTopBarNSView(
            session: session,
            model: model,
            column: .left,
            openedChange: openedChange,
            remoteLabels: [:],
            updater: updater
        )
        bar.windowState = model.activeWindow
        bar.frame = NSRect(x: 0, y: 0, width: 720, height: AppTheme.topBarHeight)
        bar.layoutSubtreeIfNeeded()

        #expect(bar.descendants(MacUpdateToolbarButton.self).isEmpty)
        #expect(bar.intrinsicContentSize.height == AppTheme.topBarHeight)

        updater.check(automatic: true)
        let ready = await Self.waitUntil { updater.phase == .ready }
        #expect(ready)
        bar.syncUpdateControl()
        bar.layoutSubtreeIfNeeded()

        let updateControl = try #require(bar.descendants(MacUpdateToolbarButton.self).first)
        let updateButton = try #require(
            bar.descendants(NativeCustomButton.self).first { $0.accessibilityIdentifier() == "toolbar-update-button" }
        )
        let inspectorToggle = try #require(
            bar.descendants(NativeCustomButton.self).first { $0.accessibilityIdentifier() == "agent-inspector-toggle" }
        )
        let diffChip = try #require(
            bar.subviews.first { view in
                view !== updateControl
                    && view.descendants(NSTextField.self).contains { $0.stringValue.contains("SessionTopBar.swift") }
            }
        )
        #expect(!updateControl.isHidden)
        #expect(updateButton.isEnabled)
        #expect(updateButton.titleText.isEmpty)
        #expect(updateControl.frame.width == MacUpdateToolbarButton.diameter)
        #expect(updateControl.frame.height == MacUpdateToolbarButton.diameter)
        #expect(updateControl.frame.maxX < inspectorToggle.frame.minX)
        #expect(diffChip.frame.maxX <= updateControl.frame.minX)

        // When split pane is open, left column hides the button so only the rightmost pane displays it.
        model.pinToRightColumn(rightSession, in: model.activeWindow)
        bar.syncUpdateControl()
        #expect(bar.descendants(MacUpdateToolbarButton.self).isEmpty)
        model.closeRightColumn(in: model.activeWindow)
        bar.syncUpdateControl()
        #expect(bar.descendants(MacUpdateToolbarButton.self).count == 1)

        let existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        updateButton.performClick(nil)
        bar.syncUpdateControl()
        #expect(updater.phase == .installing)
        #expect(!updateButton.isHidden)
        #expect(!updateButton.isEnabled)
        let installed = await Self.waitUntil { terminated }
        #expect(installed)
        #expect(Set(NSApp.windows.map(ObjectIdentifier.init)).subtracting(existingWindows).isEmpty)

        updater.snooze()
        bar.syncUpdateControl()
        bar.layoutSubtreeIfNeeded()
        #expect(bar.descendants(MacUpdateToolbarButton.self).isEmpty)
        #expect(bar.intrinsicContentSize.height == AppTheme.topBarHeight)
    }

    @Test func installingShowsSpinnerRingAndRemovesItOnFailure() throws {
        let updater = MacAppUpdate(enabled: true)
        let session = UIGallery.session("s1", "Session", tool: "codex")
        let model = WorkspaceModel()
        defer { model.stop() }
        let bar = SessionTopBarNSView(
            session: session,
            model: model,
            column: .left,
            openedChange: nil,
            remoteLabels: [:],
            updater: updater
        )
        let release = MacAppUpdate.Release(versionName: "v2", versionCode: 2, notes: "", size: 100)
        updater.stageForProbe(phase: .downloading, release: release)
        bar.syncUpdateControl()
        #expect(bar.descendants(MacUpdateToolbarButton.self).isEmpty)

        updater.stageForProbe(phase: .installing, release: release)
        bar.syncUpdateControl()
        bar.layoutSubtreeIfNeeded()
        let control = try #require(bar.descendants(MacUpdateToolbarButton.self).first)
        let button = control.button
        #expect(control.frame.size == NSSize(width: MacUpdateToolbarButton.diameter, height: MacUpdateToolbarButton.diameter))
        #expect(!button.accessibilityPerformPress() && button.alphaValue == 1)
        let ring = try #require(button.descendants(BusyRingLayerView.self).first)
        let arc = try #require(ring.layer?.sublayers?.first as? CAShapeLayer)
        #expect(arc.strokeEnd == (NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1 : 0.75))
        ring.configure(color: NSColor(AppTheme.accent), spinning: false)
        #expect(arc.strokeEnd == 1)
        updater.stageForProbe(phase: .failed, release: release)
        bar.syncUpdateControl()
        #expect(ring.superview == nil)
        #expect(button.isEnabled)
    }
}
