import AppKit
import TexoCore
import Foundation
import GhosttyTerminal
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=restore app/.build/debug/Context
/// ```
///
///
///
///
enum RestoreProbe {
    private static let windowSize = NSSize(width: 900, height: 600)
    private static let hostCols = 20
    private static let hostRows = 10
    private static let marker = 40
    private static let cjk = "中文不该被拆开"

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        guard let session = ProbeSupport.locate("texo-session") else {
            print("✗ 找不到 texo-session，先 cargo build")
            return false
        }
        let root = ProbeSupport.claimProbeRoot(setEnv: false)
        defer { ProbeSupport.releaseProbeRoot(root) }

        let id = "probe1"
        guard let first = spawnHost(session, root: root, id: id, banner: "BEFORE-RESTORE") else {
            print("✗ 起不来第一个 texo-session")
            return false
        }
        defer { first.process.terminate() }

        guard let before = ProbeSupport.fakeSession(id: id, socket: first.socket, pid: first.pid) else {
            print("✗ 造不出 Session")
            return false
        }
        let ttyFile = root.appendingPathComponent("tty").path
        let pane = TerminalPane(session: before)
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: windowSize),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(rootView: TerminalPaneView(pane: pane))
        window.makeKeyAndOrderFront(nil)

        check(waitForText(pane, containing: "BEFORE-RESTORE"), "接上第一个 host，屏幕上有它的输出",
              viewport(pane) ?? "")
        check(waitForText(pane, containing: cjk), "回放的中文没被拆成一字一空格",
              viewport(pane) ?? "")
        let firstTTY = (try? String(contentsOfFile: ttyFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        check(!firstTTY.isEmpty, "拿到了 host 那个 tty", ttyFile)
        check(waitFor { unwrapped(pane, of: marker) }, "host 旧宽度排的那一屏，按新网格重绘过了",
              viewport(pane) ?? "")
        let gridBefore = pane.measuredViewport ?? (cols: 0, rows: 0)
        check(Int(gridBefore.cols) > marker,
              "窗口比那串 x 宽 —— 不然测不出折行", "\(gridBefore)")
        check(hostAgrees(pane, tty: firstTTY, with: gridBefore), "host 那边的 PTY 尺寸和它一致",
              "\(ttySize(firstTTY) as Any)")

        //
        window.setContentSize(NSSize(width: windowSize.width * 1.6, height: windowSize.height))
        let widened = settledViewport(pane)
        check(widened.cols > gridBefore.cols, "拉宽窗口之后客户端量到了更大的网格",
              "\(gridBefore) → \(widened)")
        check(hostAgrees(pane, tty: firstTTY, with: widened), "host 那边的 PTY 也跟着变宽了",
              "\(ttySize(firstTTY) as Any)")

        //
        window.contentView = NSView()
        window.setContentSize(NSSize(width: windowSize.width * 0.55, height: windowSize.height))
        _ = waitFor(timeout: 1) { false } // Let layout finish.
        window.contentView = NSHostingView(rootView: TerminalPaneView(pane: pane))
        let narrowed = settledViewport(pane)
        check(narrowed.cols < widened.cols, "切回来之后客户端量到了变窄的网格",
              "\(widened) → \(narrowed)")
        check(hostAgrees(pane, tty: firstTTY, with: narrowed), "host 那边的 PTY 也跟着变窄了",
              "\(ttySize(firstTTY) as Any)")

        first.process.terminate()
        first.process.waitUntilExit()
        guard let second = spawnHost(session, root: root, id: id, banner: "AFTER-RESTORE") else {
            print("✗ 起不来第二个 texo-session")
            return false
        }
        defer { second.process.terminate() }
        check(second.socket == first.socket, "新 host 用的是同一条 socket 路径", second.socket)
        check(second.pid != first.pid, "但它是另一个进程")

        guard let after = ProbeSupport.fakeSession(id: id, socket: second.socket, pid: second.pid) else {
            print("✗ 造不出第二个 Session")
            return false
        }
        pane.reattach(to: after)

        check(waitForText(pane, containing: "AFTER-RESTORE"), "重接之后新 host 的输出画得出来",
              viewport(pane) ?? "")
        check(waitForText(pane, containing: cjk), "重接之后回放的中文也没被拆开",
              viewport(pane) ?? "")
        var secondTTY = ""
        _ = waitFor {
            let now = (try? String(contentsOfFile: ttyFile, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !now.isEmpty, now != firstTTY || ttySize(now) != nil else { return false }
            secondTTY = now
            return true
        }
        check(!secondTTY.isEmpty, "拿到了新 host 那个 tty", ttyFile)
        check(!(viewport(pane) ?? "").isEmpty, "面板没有变成一片黑", "viewport 是空的")
        let gridAfter = pane.measuredViewport ?? (cols: 0, rows: 0)
        check(Int(gridAfter.cols) > marker, "重接之后网格仍是量出来的", "\(gridAfter)")
        check(waitFor { unwrapped(pane, of: marker) }, "重接之后那一屏也按新网格重绘过了",
              viewport(pane) ?? "")
        check(hostAgrees(pane, tty: secondTTY, with: gridAfter), "重接之后 host 那边的 PTY 尺寸也跟上了",
              "\(ttySize(secondTTY) as Any)")

        pane.detach()
        return ok
    }


    @MainActor
    private static func spawnHost(
        _ binary: String, root: URL, id: String, banner: String
    ) -> ProbeSupport.SessionHost? {
        ProbeSupport.spawnSession(
            binary: binary, root: root, id: id,
            cols: hostCols, rows: hostRows,
            script: "printf '\(banner)\\n\(cjk)\\n%s\\n' \"$(printf 'x%.0s' $(seq 1 \(marker)))\"; "
                + "tty > '\(root.path)/tty'; : > '\(readyMarker(root, banner))'; "
                + "exec /bin/sh -i",
            ready: readyMarker(root, banner)
        )
    }

    private static func readyMarker(_ root: URL, _ banner: String) -> String {
        root.appendingPathComponent("ready-\(banner)").path
    }

    ///
    @MainActor
    private static func unwrapped(_ pane: TerminalPane, of count: Int) -> Bool {
        let longest = (viewport(pane) ?? "")
            .split(separator: "\n")
            .map { $0.filter { $0 == "x" }.count }
            .max() ?? 0
        return longest >= count
    }

    ///
    @MainActor
    private static func hostAgrees(
        _ pane: TerminalPane, tty: String, with _: (cols: UInt16, rows: UInt16)
    ) -> Bool {
        waitFor {
            guard let size = ttySize(tty), let mine = pane.measuredViewport else { return false }
            return size == (mine.cols, mine.rows)
        }
    }

    private static func ttySize(_ path: String) -> (cols: UInt16, rows: UInt16)? {
        ProbeSupport.ttySize(path)
    }


    @MainActor
    private static func viewport(_ pane: TerminalPane) -> String? {
        pane.viewportText
    }

    @MainActor
    private static func settledViewport(_ pane: TerminalPane) -> (cols: UInt16, rows: UInt16) {
        ProbeSupport.settledViewport(pane)
    }

    @MainActor
    private static func waitFor(
        timeout: TimeInterval = 5, _ condition: () -> Bool
    ) -> Bool {
        ProbeSupport.waitFor(timeout: timeout, condition)
    }

    @MainActor
    private static func waitForText(
        _ pane: TerminalPane, containing needle: String, timeout: TimeInterval = 10
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if viewport(pane)?.contains(needle) == true { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return false
    }
}
