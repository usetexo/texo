import AppKit
import TexoCore
import Foundation
import GhosttyTerminal
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=stale app/.build/debug/Context
/// ```
///
///
///
///
enum StaleSurfaceProbe {
    private static let windowSize = NSSize(width: 900, height: 600)
    private static let hostCols = 20
    private static let hostRows = 10
    private static let marker = 66

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        guard let binary = ProbeSupport.locate("texo-session") else {
            print("✗ 找不到 texo-session，先 cargo build")
            return false
        }
        let root = ProbeSupport.claimProbeRoot(setEnv: false)
        defer { ProbeSupport.releaseProbeRoot(root) }

        //
        let frames = FrameCounter()
        TerminalDebugLog.categories = [.render]
        TerminalDebugLog.sink = { message in
            if message.contains("[render] tick") { frames.bump() }
        }
        TerminalDebugLog.isEnabled = true
        defer { TerminalDebugLog.isEnabled = false }

        guard let probed = spawn(binary, root: root, id: "stale", banner: "STALE-PROBE") else {
            print("✗ 起不来 texo-session")
            return false
        }
        defer { probed.process.terminate() }
        guard let session = ProbeSupport.fakeSession(
            id: "stale", socket: probed.socket, pid: probed.pid
        ) else {
            print("✗ 造不出 Session")
            return false
        }

        let pane = TerminalPane(session: session)
        defer { pane.detach() }
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: windowSize),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(rootView: TerminalPaneView(pane: pane))
        window.makeKeyAndOrderFront(nil)

        check(waitForText(pane, containing: "STALE-PROBE"), "打开：屏幕上有它的输出", viewport(pane))
        let grid = ProbeSupport.settledViewport(pane)
        check(Int(grid.cols) > marker, "量到的是真网格", "\(grid)")

        ProbeSupport.settle(0.3)
        let baseline = frames.value
        pane.typeForProbe("printf 'BEFORE-SWITCH\\n'\n")
        check(waitForText(pane, containing: "BEFORE-SWITCH", timeout: 5),
              "对照：敲进去的东西，终端认了", viewport(pane))
        check(ProbeSupport.waitFor(timeout: 3) { frames.value > baseline },
              "对照：新输出让屏幕重画了", "一帧都没画（\(baseline) 帧没变）")

        var stale: NSView? = window.contentView
        window.contentView = NSView()
        ProbeSupport.settle(0.3)

        window.contentView = NSHostingView(rootView: TerminalPaneView(pane: pane))
        ProbeSupport.settle(0.01)
        check(pane.state.surface != nil, "新视图挂上之后，面板认得出活着的那块 surface")
        window.makeFirstResponder(nil)
        autoreleasepool { stale = nil }
        _ = stale
        ProbeSupport.settle(0.5)

        check(pane.state.surface != nil, "旧视图死掉之后，面板仍认得出活着的那块 surface")

        check(ProbeSupport.waitFor(timeout: 3) {
            !viewport(pane).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }, "切回来：面板没有一直黑着", "viewport 是空的")
        check(waitForText(pane, containing: "STALE-PROBE", timeout: 3),
              "切回来：原来那一屏还在", viewport(pane))
        check(unwrapped(pane), "切回来：那一屏是按当前网格排的", viewport(pane))

        ProbeSupport.settle(0.3)
        let before = frames.value
        pane.typeForProbe("printf 'AFTER-SWITCH\\n'\n")
        check(waitForText(pane, containing: "AFTER-SWITCH", timeout: 5),
              "切回来之后敲进去的东西，终端认了", viewport(pane))
        check(ProbeSupport.waitFor(timeout: 3) { frames.value > before },
              "而且屏幕真的重画了 —— 不是网格对了、画面还停在上一帧",
              "新输出落地之后一帧都没画（\(before) 帧没变）")

        return ok
    }


    @MainActor
    private static func spawn(
        _ binary: String, root: URL, id: String, banner: String
    ) -> ProbeSupport.SessionHost? {
        let ready = root.appendingPathComponent("ready-\(id)").path
        let script = "printf '\(banner)\\n%s\\n' \"$(printf 'x%.0s' $(seq 1 \(marker)))\"; "
            + ": > '\(ready)'; exec /bin/sh -i"
        return ProbeSupport.spawnSession(
            binary: binary, root: root, id: id,
            cols: hostCols, rows: hostRows, script: script, ready: ready
        )
    }


    @MainActor
    private static func viewport(_ pane: TerminalPane) -> String { pane.viewportText ?? "" }

    @MainActor
    private static func unwrapped(_ pane: TerminalPane) -> Bool {
        ProbeSupport.waitFor {
            let longest = viewport(pane)
                .split(separator: "\n")
                .map { $0.filter { $0 == "x" }.count }
                .max() ?? 0
            return longest >= marker
        }
    }

    @MainActor
    private static func waitForText(
        _ pane: TerminalPane, containing needle: String, timeout: TimeInterval = 10
    ) -> Bool {
        ProbeSupport.waitFor(timeout: timeout) { viewport(pane).contains(needle) }
    }
}

private final class FrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func bump() { lock.synchronized { count += 1 } }
    var value: Int { lock.synchronized { count } }
}
