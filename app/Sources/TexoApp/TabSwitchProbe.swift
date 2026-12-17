import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=tabs app/.build/debug/Context
/// ```
///
///
///
enum TabSwitchProbe {
    private static let windowSize = NSSize(width: 900, height: 600)
    private static let hostCols = 20
    private static let hostRows = 10
    ///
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

        guard let left = spawn(binary, root: root, id: "tabA", banner: "TAB-A"),
              let right = spawn(binary, root: root, id: "tabB", banner: "TAB-B")
        else {
            print("✗ 起不来两个 texo-session")
            return false
        }
        defer { left.host.process.terminate(); right.host.process.terminate() }

        guard let sessionA = ProbeSupport.fakeSession(
            id: "tabA", socket: left.host.socket, pid: left.host.pid
        ), let sessionB = ProbeSupport.fakeSession(
            id: "tabB", socket: right.host.socket, pid: right.host.pid
        ) else {
            print("✗ 造不出 Session")
            return false
        }

        let paneA = TerminalPane(session: sessionA)
        let paneB = TerminalPane(session: sessionB)
        defer { paneA.detach(); paneB.detach() }

        let selection = TabSelection("tabA")
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: windowSize),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(
            rootView: TabSwitchHarness(
                selection: selection, panes: ["tabA": paneA, "tabB": paneB]
            )
        )
        window.makeKeyAndOrderFront(nil)

        check(waitForText(paneA, containing: "TAB-A"), "打开 A：屏幕上有它的输出", viewport(paneA))
        let gridA0 = ProbeSupport.settledViewport(paneA)
        check(Int(gridA0.cols) > marker, "A 量到的是真网格，不是 host 那个 20 列", "\(gridA0)")
        check(agrees(left.tty, with: gridA0), "A 的 host 跟上了", describe(left.tty, gridA0))

        selection.current = "tabB"
        check(waitForText(paneB, containing: "TAB-B"), "点到 B：屏幕上有它的输出", viewport(paneB))
        let gridB0 = ProbeSupport.settledViewport(paneB)
        check(agrees(right.tty, with: gridB0), "B 的 host 跟上了", describe(right.tty, gridB0))
        check(gridB0 == gridA0, "两个 tab 在同一个窗口里量出同一个网格", "A=\(gridA0) B=\(gridB0)")
        check(
            ProbeSupport.ttySize(left.tty).map { $0 == gridA0 } ?? false,
            "切走之后 A 的 host 尺寸没被顺手改坏", describe(left.tty, gridA0)
        )

        //
        let watchA = PTYSizeWatcher(tty: left.tty)
        let watchB = PTYSizeWatcher(tty: right.tty)
        defer { watchA.stop(); watchB.stop() }

        selection.current = "tabA"
        let gridA1 = ProbeSupport.settledViewport(paneA)
        check(gridA1 == gridA0, "切回 A：网格还是原来那个", "\(gridA0) → \(gridA1)")
        check(agrees(left.tty, with: gridA1), "切回 A：host 尺寸仍然一致", describe(left.tty, gridA1))
        check(ProbeSupport.waitFor(timeout: 3) {
            !viewport(paneA).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }, "切回 A：面板没有一直黑着", "viewport 是空的")
        check(waitForText(paneA, containing: "TAB-A", timeout: 3),
              "切回 A：原来那一屏还在", viewport(paneA))
        check(unwrapped(paneA), "切回 A：那一屏是按当前网格排的，没留旧宽度的折痕", viewport(paneA))

        window.setContentSize(NSSize(width: windowSize.width * 0.6, height: windowSize.height))
        ProbeSupport.settle(0.5)
        let gridA2 = ProbeSupport.settledViewport(paneA)
        check(gridA2.cols < gridA0.cols, "窗口变窄，当前这个 tab 量到了更小的网格",
              "\(gridA0) → \(gridA2)")
        check(agrees(left.tty, with: gridA2), "窗口变窄：A 的 host 跟上了", describe(left.tty, gridA2))

        selection.current = "tabB"
        let gridB1 = ProbeSupport.settledViewport(paneB)
        check(gridB1 == gridA2, "切到窗口变窄期间藏着的 B，它量到的和 A 一样",
              "A=\(gridA2) B=\(gridB1)")
        check(agrees(right.tty, with: gridB1), "藏着的 B 切回来之后 host 也跟上了",
              describe(right.tty, gridB1))
        check(ProbeSupport.waitFor(timeout: 3) {
            !viewport(paneB).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }, "切回 B：面板没有一直黑着", "viewport 是空的")
        check(unwrapped(paneB), "切回 B：那一屏按新网格重排过了", viewport(paneB))

        for round in 1 ... 4 {
            selection.current = round % 2 == 0 ? "tabA" : "tabB"
            let pane = round % 2 == 0 ? paneA : paneB
            let name = round % 2 == 0 ? "A" : "B"
            let widths = widthsSeenWhileSettling(pane)
            let stray = widths.filter { $0 != 0 && $0 != marker }.sorted()
            check(stray.isEmpty, "连切第 \(round) 次（\(name)）：中途没出现过按错误宽度排的画面",
                  "见过的最长 x 行 = \(widths.sorted())，只该有 0 和 \(marker)")
            check(unwrapped(pane), "连切第 \(round) 次（\(name)）：落定之后屏幕是完整的",
                  viewport(pane))
        }

        let allowed: Set<String> = [describe(gridA0), describe(gridA2)]
        for (name, watcher) in [("A", watchA), ("B", watchB)] {
            let stray = watcher.observed().map(describe).filter { !allowed.contains($0) }
            check(stray.isEmpty, "切来切去的过程中 \(name) 的 host 没被塞过中间尺寸",
                  "冒出过 \(stray.joined(separator: " / "))，只该有 \(allowed.sorted().joined(separator: " / "))")
        }

        return ok
    }


    private struct Probed {
        let host: ProbeSupport.SessionHost
        let tty: String
    }

    @MainActor
    private static func spawn(
        _ binary: String, root: URL, id: String, banner: String
    ) -> Probed? {
        let ttyFile = root.appendingPathComponent("tty-\(id)").path
        let ready = root.appendingPathComponent("ready-\(id)").path
        let script = "printf '\(banner)\\n%s\\n' \"$(printf 'x%.0s' $(seq 1 \(marker)))\"; "
            + "tty > '\(ttyFile)'; : > '\(ready)'; exec /bin/sh -i"
        guard let host = ProbeSupport.spawnSession(
            binary: binary, root: root, id: id,
            cols: hostCols, rows: hostRows, script: script, ready: ready
        ) else { return nil }
        let tty = (try? String(contentsOfFile: ttyFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !tty.isEmpty else {
            host.process.terminate()
            return nil
        }
        return Probed(host: host, tty: tty)
    }


    @MainActor
    private static func agrees(_ tty: String, with grid: (cols: UInt16, rows: UInt16)) -> Bool {
        ProbeSupport.waitFor { ProbeSupport.ttySize(tty).map { $0 == grid } ?? false }
    }

    private static func describe(_ tty: String, _ grid: (cols: UInt16, rows: UInt16)) -> String {
        "客户端=\(grid) host=\(ProbeSupport.ttySize(tty).map { "\($0)" } ?? "读不到")"
    }

    private static func describe(_ grid: (cols: UInt16, rows: UInt16)) -> String {
        "\(grid.cols)x\(grid.rows)"
    }

    @MainActor
    private static func viewport(_ pane: TerminalPane) -> String { pane.viewportText ?? "" }

    ///
    ///
    @MainActor
    private static func widthsSeenWhileSettling(
        _ pane: TerminalPane, seconds: TimeInterval = 1.5
    ) -> Set<Int> {
        var seen: Set<Int> = []
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.004))
            let longest = viewport(pane)
                .split(separator: "\n")
                .map { $0.filter { $0 == "x" }.count }
                .max() ?? 0
            seen.insert(longest)
        }
        return seen
    }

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

///
private final class PTYSizeWatcher: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [(cols: UInt16, rows: UInt16)] = []
    private var running = true

    init(tty: String) {
        Thread.detachNewThread { [self] in
            while lock.synchronized({ running }) {
                if let size = ProbeSupport.ttySize(tty) {
                    lock.synchronized {
                        if seen.last.map({ $0 != size }) ?? true { seen.append(size) }
                    }
                }
                usleep(500)
            }
        }
    }

    func observed() -> [(cols: UInt16, rows: UInt16)] { lock.synchronized { seen } }
    func stop() { lock.synchronized { running = false } }
}

@MainActor
private final class TabSelection: ObservableObject {
    @Published var current: String
    init(_ current: String) { self.current = current }
}

private struct TabSwitchHarness: View {
    @ObservedObject var selection: TabSelection
    let panes: [String: TerminalPane]

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $selection.current) {
                ForEach(panes.keys.sorted(), id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 6)

            Divider()

            if let pane = panes[selection.current] {
                TerminalPaneView(pane: pane)
                    .id(selection.current)
            }
        }
    }
}
