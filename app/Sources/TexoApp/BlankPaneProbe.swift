import AppKit
import TexoCore
import Foundation
import GhosttyTerminal
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=blank app/.build/debug/Context
/// ```
///
///
///
///
///
///
///
enum BlankPaneProbe {
    private static let windowSize = NSSize(width: 900, height: 600)
    private static let hostCols = 80
    private static let hostRows = 24
    private static let historyLines = 400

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

        let realLimit = TerminalPane.journalLimit
        TerminalPane.journalLimit = 2 << 10
        defer { TerminalPane.journalLimit = realLimit }

        let ready = root.appendingPathComponent("ready-blank").path
        let host = ProbeSupport.spawnSession(
            binary: binary, root: root, id: "blank",
            cols: hostCols, rows: hostRows,
            script: "printf 'PANE-READY\\n'; : > '\(ready)'; PS1= exec /bin/sh -i",
            ready: ready
        )
        guard let host,
              let session = ProbeSupport.fakeSession(
                  id: "blank", socket: host.socket, pid: host.pid, kind: .codex
              )
        else {
            print("✗ 起不来 texo-session")
            host?.process.terminate()
            return false
        }
        defer { host.process.terminate() }

        let pane = TerminalPane(session: session)
        defer { pane.detach() }

        let mounted = PaneMount(true)
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: windowSize),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(
            rootView: LonePaneHarness(mounted: mounted, pane: pane)
        )
        window.makeKeyAndOrderFront(nil)

        check(waitForText(pane, containing: "PANE-READY"), "面板接上了", viewport(pane))
        _ = ProbeSupport.settledViewport(pane)

        pane.state.paste(
            text: "i=1; while [ $i -le \(historyLines) ]; do echo LINE-$i; i=$((i+1)); done\n"
        )
        check(waitForText(pane, containing: "LINE-\(historyLines)", timeout: 20),
              "吐完了 \(historyLines) 行", viewport(pane))
        check(ProbeSupport.waitFor(timeout: 10) { pane.journalRenewals > 0 },
              "日志已经被撑爆丢过（`surfaceHoldsDroppedHistory` 这时立着）",
              "丢过 \(pane.journalRenewals) 次，上限 \(TerminalPane.journalLimit) 字节")
        ProbeSupport.settle(1)

        let textBefore = viewport(pane)
        check(textBefore.contains("LINE-\(historyLines)"), "拆掉之前：屏上有东西", textBefore)

        let replaysBefore = pane.replays
        mounted.value = false
        check(ProbeSupport.waitFor(timeout: 5) { terminalView(in: window, of: pane.state) == nil },
              "拆掉之后窗口里没有这块面板的终端 view 了")

        mounted.value = true
        check(ProbeSupport.waitFor(timeout: 5) { terminalView(in: window, of: pane.state) != nil },
              "切回来重新挂上了一只终端 view")
        ProbeSupport.settle(2)

        let textAfter = viewport(pane)
        check(!textAfter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              "切回来：屏上不是一片空白",
              "整块 viewport 是空的 —— 这就是那片纯黑；重放了 \(pane.replays - replaysBefore) 次")
        check(textAfter.contains("LINE-\(historyLines)"),
              "切回来：最后那一屏回来了",
              "屏上是「\(textAfter.prefix(120))」；重放了 \(pane.replays - replaysBefore) 次")

        check(pane.replays > replaysBefore,
              "切回来重放过 —— 新建的空屏必须靠重放才有内容",
              "一次都没重放：`replayIfNeeded` 掉头走了")

        return ok
    }

    @MainActor
    private static func viewport(_ pane: TerminalPane) -> String { pane.viewportText ?? "" }

    @MainActor
    private static func terminalView(in window: NSWindow, of state: TerminalViewState) -> TerminalView? {
        func hunt(_ view: NSView?) -> TerminalView? {
            guard let view else { return nil }
            if let hit = view as? TerminalView, hit.delegate === state { return hit }
            for sub in view.subviews {
                if let hit = hunt(sub) { return hit }
            }
            return nil
        }
        return hunt(window.contentView)
    }

    @MainActor
    private static func waitForText(
        _ pane: TerminalPane, containing needle: String, timeout: TimeInterval = 10
    ) -> Bool {
        ProbeSupport.waitFor(timeout: timeout) { viewport(pane).contains(needle) }
    }
}

@MainActor
private final class PaneMount: ObservableObject {
    @Published var value: Bool
    init(_ value: Bool) { self.value = value }
}

///
private struct LonePaneHarness: View {
    @ObservedObject var mounted: PaneMount
    let pane: TerminalPane

    var body: some View {
        ZStack {
            if mounted.value {
                TerminalPaneView(pane: pane, isVisible: true, isFocused: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
