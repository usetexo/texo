import AppKit
import TexoCore
import Foundation
import GhosttyTerminal
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=scrollback app/.build/debug/Context
/// ```
///
///
///
///
///
enum ScrollbackProbe {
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

        let hostA = spawn(binary, root: root, id: "sbA", banner: "PANE-A")
        let hostB = spawn(binary, root: root, id: "sbB", banner: "PANE-B")
        guard let hostA, let hostB,
              let sessionA = ProbeSupport.fakeSession(id: "sbA", socket: hostA.socket, pid: hostA.pid),
              let sessionB = ProbeSupport.fakeSession(id: "sbB", socket: hostB.socket, pid: hostB.pid)
        else {
            print("✗ 起不来两个 texo-session")
            hostA?.process.terminate()
            hostB?.process.terminate()
            return false
        }
        defer { hostA.process.terminate(); hostB.process.terminate() }

        let paneA = TerminalPane(session: sessionA)
        let paneB = TerminalPane(session: sessionB)
        defer { paneA.detach(); paneB.detach() }

        let selection = DeckSelection("sbA")
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: windowSize),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(
            rootView: DeckHarness(selection: selection, panes: [("sbA", paneA), ("sbB", paneB)])
        )
        window.makeKeyAndOrderFront(nil)

        check(waitForText(paneA, containing: "PANE-A"), "A 接上了", viewport(paneA))
        _ = ProbeSupport.settledViewport(paneA)

        emit(historyLines, into: paneA)
        check(waitForText(paneA, containing: "LINE-\(historyLines)", timeout: 20),
              "A 吐完了 \(historyLines) 行", viewport(paneA))
        check(ProbeSupport.waitFor(timeout: 10) { paneA.journalRenewals > 0 },
              "A 的日志已经被丢过（历史只可能在 surface 里了）",
              "丢过 \(paneA.journalRenewals) 次，上限 \(TerminalPane.journalLimit) 字节")
        check(canScrollBackTo("LINE-1", in: paneA), "切走之前：A 往上滚得到第一行",
              topOfHistory(paneA))

        selection.current = "sbB"
        check(waitForText(paneB, containing: "PANE-B"), "切到 B：B 出来了", viewport(paneB))
        check(waitForKeyboard(paneA, in: window, toBe: false), "藏起来的 A 把键盘交回去了",
              describeFirstResponder(window))
        check(waitForKeyboard(paneB, in: window, toBe: true), "切过去的 B 拿到了键盘",
              describeFirstResponder(window))

        let replaysBefore = paneA.replays
        check(paneA.state.surface != nil, "切之前 A 有一只 surface")
        selection.current = "sbA"
        check(waitForText(paneA, containing: "LINE-\(historyLines)", timeout: 10),
              "切回 A：当前这一屏还在", viewport(paneA))
        //
        //
        ProbeSupport.settle(1)
        check(paneA.replays == replaysBefore,
              "切回 A：没有重放，也就是那只 surface 没被拆了重建",
              "重放了 \(paneA.replays - replaysBefore) 次")
        check(canScrollBackTo("LINE-1", in: paneA), "切回 A：往上仍然滚得到第一行",
              topOfHistory(paneA))
        check(waitForKeyboard(paneA, in: window, toBe: true), "切回 A：键盘也回来了",
              describeFirstResponder(window))

        emit(historyLines, into: paneB)
        check(waitForText(paneB, containing: "LINE-\(historyLines)", timeout: 20),
              "B 也吐完了 \(historyLines) 行", viewport(paneB))
        selection.current = "sbB"
        _ = ProbeSupport.settledViewport(paneB)
        check(canScrollBackTo("LINE-1", in: paneB), "B 那边同样滚得到第一行", topOfHistory(paneB))

        //
        //
        selection.current = "sbA"
        _ = ProbeSupport.settledViewport(paneA)
        check(canScrollBackTo("LINE-1", in: paneA), "改网格之前：A 滚得到第一行", topOfHistory(paneA))

        let surfaceBefore = paneA.state.surface
        let replaysBefore2 = paneA.replays
        let gridBefore = grid(paneA)
        window.setContentSize(NSSize(width: windowSize.width * 0.7, height: windowSize.height))
        check(ProbeSupport.waitFor(timeout: 5) { grid(paneA) != gridBefore },
              "窗口改小之后 A 的网格跟着变了", "还是 \(gridBefore)")
        ProbeSupport.settle(1.5)
        check(paneA.state.surface === surfaceBefore, "改网格没有把那只 surface 拆掉重建")
        check(canScrollBackTo("LINE-1", in: paneA), "改完网格：A 仍然滚得到第一行",
              "\(topOfHistory(paneA))；这中间重放了 \(paneA.replays - replaysBefore2) 次")

        return ok
    }


    @MainActor
    private static func spawn(
        _ binary: String, root: URL, id: String, banner: String
    ) -> ProbeSupport.SessionHost? {
        let ready = root.appendingPathComponent("ready-\(id)").path
        let script = "printf '\(banner)\\n'; : > '\(ready)'; PS1= exec /bin/sh -i"
        return ProbeSupport.spawnSession(
            binary: binary, root: root, id: id,
            cols: hostCols, rows: hostRows, script: script, ready: ready
        )
    }

    @MainActor
    private static func emit(_ count: Int, into pane: TerminalPane) {
        pane.state.paste(text: "i=1; while [ $i -le \(count) ]; do echo LINE-$i; i=$((i+1)); done\n")
    }


    @MainActor
    private static func viewport(_ pane: TerminalPane) -> String { pane.viewportText ?? "" }

    @MainActor
    private static func grid(_ pane: TerminalPane) -> String {
        pane.state.surfaceSize.map { "\($0.columns)x\($0.rows)" } ?? "没量到"
    }

    ///
    @MainActor
    private static func canScrollBackTo(_ needle: String, in pane: TerminalPane) -> Bool {
        defer { _ = pane.state.performBindingAction("scroll_to_bottom") }
        _ = pane.state.scrollToRow(0)
        return ProbeSupport.waitFor(timeout: 3) { viewport(pane).contains(needle) }
    }

    @MainActor
    private static func topOfHistory(_ pane: TerminalPane) -> String {
        defer { _ = pane.state.performBindingAction("scroll_to_bottom") }
        _ = pane.state.scrollToRow(0)
        ProbeSupport.settle(0.3)
        let head = viewport(pane)
            .split(separator: "\n")
            .prefix(3)
            .joined(separator: " / ")
        return "滚到顶看到的是「\(head)」"
    }

    @MainActor
    private static func holdsKeyboard(_ pane: TerminalPane, in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder as? NSView,
              let terminal = terminal(in: window.contentView, of: pane.state)
        else { return false }
        return responder === terminal || responder.isDescendant(of: terminal)
    }

    ///
    @MainActor
    private static func waitForKeyboard(
        _ pane: TerminalPane, in window: NSWindow, toBe expected: Bool
    ) -> Bool {
        ProbeSupport.waitFor(timeout: 3) { holdsKeyboard(pane, in: window) == expected }
    }

    @MainActor
    private static func describeFirstResponder(_ window: NSWindow) -> String {
        "first responder = \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "无")"
    }

    @MainActor
    private static func terminal(in view: NSView?, of state: TerminalViewState) -> TerminalView? {
        guard let view else { return nil }
        if let hit = view as? TerminalView, hit.delegate === state { return hit }
        for subview in view.subviews {
            if let hit = terminal(in: subview, of: state) { return hit }
        }
        return nil
    }

    @MainActor
    private static func waitForText(
        _ pane: TerminalPane, containing needle: String, timeout: TimeInterval = 10
    ) -> Bool {
        ProbeSupport.waitFor(timeout: timeout) { viewport(pane).contains(needle) }
    }
}

@MainActor
private final class DeckSelection: ObservableObject {
    @Published var current: String
    init(_ current: String) { self.current = current }
}

///
///
/// ```swift
/// ForEach(panes, id: \.id) { entry in
///     if entry.id == selection.current { TerminalPaneView(pane: entry.pane) }
/// }
/// ```
///
///
private struct DeckHarness: View {
    @ObservedObject var selection: DeckSelection
    let panes: [(id: String, pane: TerminalPane)]

    var body: some View {
        ZStack {
            ForEach(panes, id: \.id) { entry in
                let isActive = entry.id == selection.current
                TerminalPaneView(pane: entry.pane, isVisible: isActive, isFocused: isActive)
                    .opacity(isActive ? 1 : 0)
                    .allowsHitTesting(isActive)
                    .zIndex(isActive ? 1 : 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
