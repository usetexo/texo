import AppKit
import TexoCore
import Foundation
import CEFBridge
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=webtabs app/.build/debug/Context
/// ```
///
///
///
///
enum WebTabSwitchProbe {
    private static let windowSize = NSSize(width: 900, height: 600)

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        guard let page = writeWidthProbePage() else {
            print("✗ 写不出探针页面")
            return false
        }
        defer { try? FileManager.default.removeItem(at: page.deletingLastPathComponent()) }

        let paneA = WebPane(sessionID: "webtabA", url: page.absoluteString)
        let paneB = WebPane(sessionID: "webtabB", url: page.absoluteString)

        let selection = TabSelection("webtabA")
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: windowSize),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(
            rootView: WebTabHarness(
                selection: selection, panes: ["webtabA": paneA, "webtabB": paneB]
            )
        )
        window.makeKeyAndOrderFront(nil)
        paneA.start()

        check(waitForLoad(paneA), "A 那一页加载完了", paneA.currentURL)
        selection.current = "webtabB"
        paneB.start()
        check(waitForLoad(paneB), "B 那一页加载完了", paneB.currentURL)

        guard let widthA = pageWidth(paneA), let widthB = pageWidth(paneB) else {
            print("✗ 问不出页面宽度")
            return false
        }
        check(widthA > 0, "A 量到的是真宽度", "\(widthA)")
        check(widthA == widthB, "两个 tab 在同一个窗口里拿到同一个宽度", "A=\(widthA) B=\(widthB)")

        for round in 1 ... 4 {
            let name = round % 2 == 0 ? "A" : "B"
            let pane = round % 2 == 0 ? paneA : paneB
            guard let webView = pane.chromiumView else {
                check(false, "连切第 \(round) 次（\(name)）：view 还在", "webView 是 nil")
                continue
            }
            let watcher = FrameWatcher(webView: webView)
            selection.current = round % 2 == 0 ? "webtabA" : "webtabB"
            ProbeSupport.settle(1.0)
            watcher.stop()

            let sizes = watcher.observed()
            let stray = sizes.filter { $0 != describe(width: widthA) }
            check(stray.isEmpty, "连切第 \(round) 次（\(name)）：view 中途没被摆成别的尺寸",
                  "见过 \(sizes.joined(separator: " / "))，只该有宽 \(widthA)")

            let seen = pageWidthHistory(pane) ?? []
            check(seen.count == 1, "连切第 \(round) 次（\(name)）：页面没有按别的宽度重排过版",
                  "页面见过的宽度 = \(seen)，只该有最初那一个")
            check(seen.first == widthA, "连切第 \(round) 次（\(name)）：页面宽度还是原来那个",
                  "\(widthA) → \(seen)")
        }

        window.setContentSize(NSSize(width: windowSize.width * 0.6, height: windowSize.height))
        ProbeSupport.settle(0.8)
        let narrowed = pageWidth(paneA)
        check(narrowed.map { $0 < widthA } ?? false, "窗口拉窄，当前这个 tab 的页面跟着窄了",
              "\(widthA) → \(narrowed.map(String.init) ?? "读不到")")

        selection.current = "webtabB"
        ProbeSupport.settle(0.8)
        check(pageWidth(paneB) == narrowed, "切到窗口变窄期间藏着的 B，它拿到的和 A 一样",
              "A=\(narrowed.map(String.init) ?? "?") B=\(pageWidth(paneB).map(String.init) ?? "?")")

        return ok
    }


    private static func describe(width: Int) -> String { "\(width)" }

    @MainActor
    private static func pageWidth(_ pane: WebPane) -> Int? {
        evaluate(pane, "innerWidth").flatMap { ($0 as? NSNumber)?.intValue }
    }

    @MainActor
    private static func pageWidthHistory(_ pane: WebPane) -> [Int]? {
        evaluate(pane, "JSON.stringify(window.__widths || [])")
            .flatMap { $0 as? String }
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode([Int].self, from: $0) }
    }

    @MainActor
    private static func evaluate(_ pane: WebPane, _ script: String) -> Any? {
        guard let webView = pane.chromiumView else { return nil }
        var answer: Any?
        var done = false
        webView.evaluateJavaScript(script) { value, _ in
            answer = value
            done = true
        }
        _ = ProbeSupport.waitFor(timeout: 5) { done }
        return answer
    }

    @MainActor
    private static func waitForLoad(_ pane: WebPane, timeout: TimeInterval = 20) -> Bool {
        ProbeSupport.waitFor(timeout: timeout) {
            pane.chromiumView?.isLoading == false && pane.currentURL.hasSuffix("width.html")
        }
    }

    ///
    static func writeWidthProbePage() -> URL? {
        let dir = ProbeSupport.probeScratch("webtabs-probe")
        let file = dir.appendingPathComponent("width.html")
        let html = """
        <meta charset=utf-8><title>宽度探针</title>
        <script>
        window.__widths = [innerWidth];
        addEventListener('resize', function () {
          if (__widths[__widths.length - 1] !== innerWidth) __widths.push(innerWidth);
        });
        </script>
        <h1>width probe</h1>
        """
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try html.write(to: file, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        return file
    }
}

///
///
@MainActor
private final class FrameWatcher {
    private var seen: [String] = []
    private var token: NSObjectProtocol?

    init(webView: NSView) {
        webView.postsFrameChangedNotifications = true
        record(webView)
        token = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: webView, queue: nil
        ) { [weak webView] _ in
            MainActor.assumeIsolated {
                guard let webView else { return }
                self.record(webView)
            }
        }
    }

    private func record(_ webView: NSView) {
        let width = "\(Int(webView.frame.width))"
        if seen.last != width { seen.append(width) }
    }

    func observed() -> [String] { seen }

    func stop() {
        if let token { NotificationCenter.default.removeObserver(token) }
        token = nil
    }
}

@MainActor
private final class TabSelection: ObservableObject {
    @Published var current: String
    init(_ current: String) { self.current = current }
}

private struct WebTabHarness: View {
    @ObservedObject var selection: TabSelection
    let panes: [String: WebPane]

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
                WebPaneView(pane: pane)
                    .id(selection.current)
            }
        }
    }
}
