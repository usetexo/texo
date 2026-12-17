import AppKit
import TexoCore
import Foundation
import GhosttyTerminal
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=history app/.build/debug/Context
/// ```
///
///
///
///
///
///
enum HistoryProbe {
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

        let ready = root.appendingPathComponent("ready-history").path
        let winches = root.appendingPathComponent("history-winch").path
        let ttyFile = root.appendingPathComponent("history-tty").path
        //
        let script = """
        n=0
        trap 'n=$((n+1)); printf "%s\\n" "$n" > '\\''\(winches)'\\''' WINCH
        printf '0\\n' > '\(winches)'
        tty > '\(ttyFile)'
        i=1; while [ $i -le \(historyLines) ]; do echo LINE-$i; i=$((i+1)); done
        : > '\(ready)'
        PS1= exec /bin/sh -i
        """
        guard let host = ProbeSupport.spawnSession(
            binary: binary, root: root, id: "history",
            cols: hostCols, rows: hostRows, script: script, ready: ready
        ), let session = ProbeSupport.fakeSession(
            id: "history", socket: host.socket, pid: host.pid
        ) else {
            print("✗ 起不来 texo-session")
            return false
        }
        defer { host.process.terminate() }

        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: windowSize),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.makeKeyAndOrderFront(nil)

        let warmup = TerminalPane(session: session)
        show(warmup, in: window)
        check(waitForText(warmup, containing: "LINE-\(historyLines)"), "第一块面板接上了",
              viewport(warmup))
        let measured = ProbeSupport.settledViewport(warmup)
        check(measured.rows > 1, "量到了网格", "量到的是 \(measured.cols)x\(measured.rows)")
        ProbeSupport.settle(1.5)
        warmup.detach()

        let settled = ProbeSupport.ttySize(ttyOfHost(ttyFile)) ?? (cols: 0, rows: 0)
        check(settled.rows == measured.rows && settled.cols == measured.cols,
              "host 的尺寸已经养成窗口量到的那个",
              "tty 是 \(settled.cols)x\(settled.rows)，量到的是 \(measured.cols)x\(measured.rows)")

        TerminalPane.acceptsHistory = false
        let control = TerminalPane(session: session)
        show(control, in: window)
        check(waitForScreen(control), "对照组：面板接上了", viewport(control))
        _ = ProbeSupport.settledViewport(control)
        check(ProbeSupport.waitFor(timeout: 10) { control.historyFramesSeen > 0 },
              "对照组：host 确实发了历史（只是这一版不认）",
              "收到 \(control.historyFramesSeen) 帧")
        check(!canScrollBackToLine("LINE-1", in: control),
              "对照组：往上滚不到第一行（用户报的就是这个）", topOfHistory(control))
        control.detach()
        TerminalPane.acceptsHistory = true

        let winchBefore = winchCount(winches)
        let pane = TerminalPane(session: session)
        defer { pane.detach() }
        show(pane, in: window)
        check(waitForText(pane, containing: "LINE-\(historyLines)"), "接上了", viewport(pane))
        _ = ProbeSupport.settledViewport(pane)
        check(ProbeSupport.waitFor(timeout: 10) { pane.history != nil },
              "收到并认下了那一帧历史",
              "收到 \(pane.historyFramesSeen) 帧，用了 \(pane.history == nil ? 0 : 1) 帧")

        check(canScrollBackToLine("LINE-1", in: pane), "往上滚得到第一行", topOfHistory(pane))
        check(canScrollBackToLine("LINE-\(historyLines - hostRows)", in: pane),
              "紧挨着当前画面的那一段也在（末尾那几个空换行管的就是它）", topOfHistory(pane))

        ProbeSupport.settle(1.5)
        check(winchCount(winches) == winchBefore, "整条路上 PTY 一个 SIGWINCH 都没收到",
              "信号数 \(winchBefore) → \(winchCount(winches))")

        //
        let seenBefore = pane.historyFramesSeen
        let realLimit = TerminalPane.journalLimit
        TerminalPane.journalLimit = 2 << 10
        pane.state.paste(text: "i=1; while [ $i -le 300 ]; do echo NOISE-$i; i=$((i+1)); done\n")
        check(ProbeSupport.waitFor(timeout: 20) { pane.journalRenewals > 0 },
              "日志被撑爆过，重连了一次", "丢过 \(pane.journalRenewals) 次")
        TerminalPane.journalLimit = realLimit
        check(ProbeSupport.waitFor(timeout: 10) { pane.historyFramesSeen > seenBefore },
              "重连之后 host 又发了一份历史",
              "还是 \(pane.historyFramesSeen) 帧")
        check(pane.history != nil, "认下的仍然只有第一份")

        return ok
    }

    @MainActor
    private static func show(_ pane: TerminalPane, in window: NSWindow) {
        window.contentView = NSHostingView(rootView: TerminalPaneView(pane: pane, isVisible: true, isFocused: true))
    }

    ///
    private static func ttyOfHost(_ file: String) -> String {
        (try? String(contentsOfFile: file, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "/dev/null"
    }

    private static func winchCount(_ file: String) -> Int {
        Int((try? String(contentsOfFile: file, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
    }

    @MainActor
    private static func viewport(_ pane: TerminalPane) -> String { pane.viewportText ?? "" }

    @MainActor
    private static func canScrollBackToLine(_ line: String, in pane: TerminalPane) -> Bool {
        defer { _ = pane.state.performBindingAction("scroll_to_bottom") }
        _ = pane.state.scrollToRow(0)
        return ProbeSupport.waitFor(timeout: 3) {
            viewport(pane)
                .split(separator: "\n")
                .contains { $0.trimmingCharacters(in: .whitespaces) == line }
        }
    }

    @MainActor
    private static func topOfHistory(_ pane: TerminalPane) -> String {
        defer { _ = pane.state.performBindingAction("scroll_to_bottom") }
        _ = pane.state.scrollToRow(0)
        ProbeSupport.settle(0.3)
        let head = viewport(pane).split(separator: "\n").prefix(3).joined(separator: " / ")
        return "滚到顶看到的是「\(head)」"
    }

    @MainActor
    private static func waitForScreen(_ pane: TerminalPane, timeout: TimeInterval = 10) -> Bool {
        ProbeSupport.waitFor(timeout: timeout) {
            !viewport(pane).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    @MainActor
    private static func waitForText(
        _ pane: TerminalPane, containing needle: String, timeout: TimeInterval = 10
    ) -> Bool {
        ProbeSupport.waitFor(timeout: timeout) { viewport(pane).contains(needle) }
    }
}
