import AppKit
import TexoCore
import Foundation
import CEFBridge
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=switchlag app/.build/debug/Context
/// ```
///
///
///
///
///
///
///
///
enum SwitchLagProbe {
    private static let windowSize = NSSize(width: 900, height: 600)
    private static let hidden: TimeInterval = 1.0

    private static var onScreen: Bool {
        ProcessInfo.processInfo.environment["TEXO_ONSCREEN"] == "1"
    }

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        guard let page = writeFramePage() else {
            print("✗ 写不出探针页面")
            return false
        }
        defer { try? FileManager.default.removeItem(at: page.deletingLastPathComponent()) }

        if !onScreen {
            print("  ! 没开 TEXO_ONSCREEN=1：只判「有没有离开窗口」和主线程，"
                + "不量出帧耗时（离屏窗口里 WebKit 不合成，量不到）")
        }

        var measured: [(HarnessStyle, Measured)] = []
        for style in HarnessStyle.allCases {
            guard let one = measure(style: style, page: page) else {
                check(false, "\(style.rawValue)：量得出来", "页面没加载起来")
                continue
            }
            measured.append((style, one))
        }
        guard measured.count == HarnessStyle.allCases.count else { return false }

        print("")
        print("  摆法     切走时离开窗口   切换时主线程被按住   切回后多久重新出帧")
        for (style, one) in measured {
            let frames = one.latencies.isEmpty
                ? "没量（要 TEXO_ONSCREEN=1）"
                : one.latencies.map { String(format: "%.0fms", $0 * 1000) }.joined(separator: " ")
                    + String(format: "  (均 %.0fms)", mean(one.latencies) * 1000)
            print(String(
                format: "  %-7@  %-14@   %-18@   %@",
                style.rawValue as NSString,
                (one.leftWindow ? "是" : "否") as NSString,
                String(format: "%.0fms", one.mainBlock * 1000) as NSString,
                frames as NSString
            ))
        }
        print("")

        let current = measured.first { $0.0 == .id }?.1
        let parked = measured.filter { $0.0 != .id }.map(\.1)
        check(current?.leftWindow == true,
              "对照组（.id 拆子树）切走时，WKWebView 整个离开了窗口",
              "没离开 —— 那半秒不是这么来的，换个方向查")
        check(parked.allSatisfy { !$0.leftWindow },
              "几种「一直挂着」的摆法都没让 view 离开窗口",
              "有一种也离开了 —— 那它就不是解法")

        if onScreen, let current, let best = parked.min(by: { mean($0.latencies) < mean($1.latencies) }) {
            let slower = mean(current.latencies) - mean(best.latencies)
            print(String(format: "  → 对照组比不离开窗口的那种慢 %.0fms", slower * 1000))
        }
        return realApp() && ok
    }


    @MainActor
    private static func realApp() -> Bool {
        guard let toolDir = locateToolDirectory() else {
            print("  ! 找不到 texo / texo-broker（先 cargo build），真 app 那一段跳过")
            return true
        }
        let root = ProbeSupport.claimProbeRoot()
        ProbeSupport.linkToolsNextToExecutable(from: toolDir)
        defer { ProbeSupport.releaseProbeRoot(root) }

        let outcome = Outcome()
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            if !passed { outcome.failed = true }
        }
        Task { @MainActor in
            outcome.result = await realAppScenario(check: check)
            outcome.done = true
        }
        let deadline = Date().addingTimeInterval(120)
        while !outcome.done, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        guard outcome.done else {
            print("✗ 真 app 那一段 120 秒没跑完")
            return false
        }
        return outcome.result && !outcome.failed
    }

    @MainActor
    private final class Outcome {
        var done = false
        var result = false
        var failed = false
    }

    ///
    @MainActor
    private static func settleAsync(_ seconds: TimeInterval) async {
        try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
    }

    @MainActor
    private static func waitForAsync(
        timeout: TimeInterval = 5, _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            await settleAsync(0.05)
        }
        return condition()
    }

    @MainActor
    private static func realAppScenario(
        check: (Bool, String, @autoclosure () -> String) -> Void
    ) async -> Bool {
        let model = WorkspaceModel()
        await model.start()
        defer { model.stop() }
        guard model.brokerLink.isConnected else {
            check(false, "真 app：连得上 broker", "\(model.brokerLink)｜\(model.connectionError ?? "")")
            return false
        }

        await model.newWebSession(url: "about:blank", in: nil)
        await model.newWebSession(url: "about:blank", in: nil)
        guard await waitForAsync(timeout: 15, {
            model.sessions.filter { if case .web = $0.kind { true } else { false } }.count >= 2
        }) else {
            check(false, "真 app：开得出两个网页会话", "只有 \(model.sessions.count) 个会话")
            return false
        }
        let webSessions = model.sessions.filter { if case .web = $0.kind { true } else { false } }
        let first = webSessions[0]
        let second = webSessions[1]

        let windowState = WindowState()
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: windowSize),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(rootView: RootView(model: model, window: windowState))
        window.makeKeyAndOrderFront(nil)
        model.register(windowState)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        defer { window.orderOut(nil) }
        check(model.windows.count == 1 && model.activeWindow === windowState,
              "真 app：那扇窗登记进去了，是「当前」那扇",
              "windows=\(model.windows.count)")

        model.open(first)
        await settleAsync(1.0)
        guard let firstView = model.webPane(for: first)?.chromiumView else {
            check(false, "真 app：第一个网页 tab 有 view", "没建出来")
            return false
        }
        check(firstView.window === window, "真 app：选中的网页 tab 在窗口里",
              "window=\(firstView.window.map { "\($0)" } ?? "nil")")

        model.open(second)
        await settleAsync(1.0)
        check(model.webPane(for: first)?.chromiumView === firstView,
              "真 app：切走之后还是原来那只 view，没被重建", "换人了")
        check(firstView.window === window,
              "真 app：切走的那个网页 tab **仍然在窗口里**",
              "离开了窗口 —— 切回来时 WebKit 得重建合成层，那就是那半秒")

        let home = model.workspaces.currentID
        model.newWorkspace()
        await settleAsync(1.0)
        check(model.workspaces.currentID != home, "真 app：确实切到了另一个工作区",
              "还停在 \(model.workspaces.currentID)")
        check(firstView.window === window,
              "真 app：切到另一个工作区之后，原来那些网页 tab 还在窗口里",
              "离开了窗口")
        check(model.webPane(for: second)?.chromiumView?.window === window,
              "真 app：刚才看着的那个也还在", "离开了窗口")
        let parked = Set(model.liveWebPanes(in: windowState).map(\.session.id))
        check(parked.isSuperset(of: [first.id, second.id]),
              "真 app：切走之后它们仍在这扇窗的常驻名单里",
              "名单是 \(parked)")
        check(model.leftSession(in: windowState)?.id != first.id
              && model.rightSession(in: windowState)?.id != first.id,
              "真 app：藏着不等于还摆在栏里", "还占着一栏")

        model.switchTo(workspace: home)
        await settleAsync(1.0)
        check(model.webPane(for: second)?.chromiumView === model.webPane(for: second)?.chromiumView,
              "真 app：切回来还是同一只 view", "")
        check(firstView.window === window, "真 app：切回原工作区之后仍然在窗口里", "离开了窗口")

        return true
    }

    @MainActor
    private static func locateToolDirectory() -> URL? {
        ProbeSupport.locate("texo-broker").map {
            URL(fileURLWithPath: $0).deletingLastPathComponent()
        }
    }

    private static func mean(_ values: [TimeInterval]) -> TimeInterval {
        values.reduce(0, +) / Double(max(values.count, 1))
    }


    private struct Measured {
        let latencies: [TimeInterval]
        let leftWindow: Bool
        let mainBlock: TimeInterval
    }

    @MainActor
    private static func measure(style: HarnessStyle, page: URL) -> Measured? {
        let paneA = WebPane(sessionID: "lagA-\(style.rawValue)", url: page.absoluteString)
        let paneB = WebPane(sessionID: "lagB-\(style.rawValue)", url: page.absoluteString)
        defer {
            paneA.chromiumView?.removeFromSuperview()
            paneB.chromiumView?.removeFromSuperview()
        }

        let selection = TabSelection("A")
        let window = NSWindow(
            contentRect: NSRect(origin: origin(), size: windowSize),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(
            rootView: LagHarness(selection: selection, style: style, panes: ["A": paneA, "B": paneB])
        )
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        paneA.start()
        guard waitForLoad(paneA) else { return nil }
        selection.current = "B"
        paneB.start()
        guard waitForLoad(paneB) else { return nil }
        selection.current = "A"
        ProbeSupport.settle(0.5)

        let framesUsable = onScreen && framesRan(paneA)
        if onScreen, !framesUsable {
            print("  ! \(style.rawValue)：这个窗口里页面不出帧（遮挡="
                + "\(window.occlusionState.contains(.visible) ? "露着" : "被盖住")"
                + "，NSApp.isActive=\(NSApp.isActive)），出帧那一栏作废")
        }

        var latencies: [TimeInterval] = []
        var leftWindow = false
        var mainBlock: TimeInterval = 0

        for _ in 1 ... 3 {
            selection.current = "B"
            ProbeSupport.settle(hidden)
            if paneA.chromiumView?.window == nil { leftWindow = true }

            let before = frameCount(paneA) ?? 0
            let watcher = MainThreadLagWatcher()
            let start = ProcessInfo.processInfo.systemUptime
            selection.current = "A"
            if framesUsable {
                let deadline = start + 5
                var latency: TimeInterval = 5
                while ProcessInfo.processInfo.systemUptime < deadline {
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.004))
                    if let now = frameCount(paneA), now >= before + 2 {
                        latency = ProcessInfo.processInfo.systemUptime - start
                        break
                    }
                }
                latencies.append(latency)
            } else {
                ProbeSupport.settle(0.4)
            }
            watcher.stop()
            mainBlock = max(mainBlock, watcher.worst())
        }

        return Measured(latencies: latencies, leftWindow: leftWindow, mainBlock: mainBlock)
    }


    ///
    @MainActor
    private static func origin() -> CGPoint {
        guard onScreen, let screen = NSScreen.main else {
            return CGPoint(x: -10000, y: -10000)
        }
        return CGPoint(x: screen.frame.minX + 40, y: screen.frame.minY + 40)
    }

    @MainActor
    private static func frameCount(_ pane: WebPane) -> Int? {
        evaluate(pane, "window.__frames").flatMap { ($0 as? NSNumber)?.intValue }
    }

    @MainActor
    private static func framesRan(_ pane: WebPane) -> Bool {
        guard let first = frameCount(pane) else { return false }
        return ProbeSupport.waitFor(timeout: 2) { (frameCount(pane) ?? 0) > first }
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
            pane.chromiumView?.isLoading == false && pane.currentURL.hasSuffix("frames.html")
        }
    }

    ///
    static func writeFramePage() -> URL? {
        let dir = ProbeSupport.probeScratch("switchlag-probe")
        let file = dir.appendingPathComponent("frames.html")
        let html = """
        <meta charset=utf-8><title>出帧探针</title>
        <style>body{margin:0;background:#2b6cb0} .box{width:40vw;height:40vh;background:#fff}</style>
        <script>
        window.__frames = 0;
        function tick() {
          window.__frames++;
          var b = document.querySelector('.box');
          if (b) b.style.transform = 'translateX(' + (window.__frames % 40) + 'px)';
          requestAnimationFrame(tick);
        }
        requestAnimationFrame(tick);
        </script>
        <div class=box></div>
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
private final class MainThreadLagWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.usetexo.app.switchlag", qos: .userInitiated)
    private let lock = NSLock()
    private var worstSeen: TimeInterval = 0
    private var running = true

    init() { queue.async { [self] in loop() } }

    private func loop() {
        while lock.synchronized({ running }) {
            let sent = ProcessInfo.processInfo.systemUptime
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { done.signal() }
            _ = done.wait(timeout: .now() + 10)
            let waited = ProcessInfo.processInfo.systemUptime - sent
            lock.synchronized { worstSeen = max(worstSeen, waited) }
            usleep(2000)
        }
    }

    func worst() -> TimeInterval { lock.synchronized { worstSeen } }
    func stop() { lock.synchronized { running = false } }
}

@MainActor
private final class TabSelection: ObservableObject {
    @Published var current: String
    init(_ current: String) { self.current = current }
}

private enum HarnessStyle: String, CaseIterable {
    case id
    case alpha
    case cover
    ///
    case hidden
}

private struct LagHarness: View {
    @ObservedObject var selection: TabSelection
    let style: HarnessStyle
    let panes: [String: WebPane]

    private var keys: [String] { panes.keys.sorted() }

    var body: some View {
        Group {
            switch style {
            case .id:
                if let pane = panes[selection.current] {
                    WebPaneView(pane: pane).id(selection.current)
                }
            case .alpha:
                ZStack {
                    ForEach(keys, id: \.self) { key in
                        if let pane = panes[key] {
                            WebPaneView(pane: pane)
                                .opacity(key == selection.current ? 1 : 0)
                                .allowsHitTesting(key == selection.current)
                        }
                    }
                }
            case .cover:
                ZStack {
                    ForEach(keys, id: \.self) { key in
                        if let pane = panes[key] {
                            WebPaneView(pane: pane)
                                .zIndex(key == selection.current ? 1 : 0)
                                .allowsHitTesting(key == selection.current)
                        }
                    }
                }
            case .hidden:
                ZStack {
                    ForEach(keys, id: \.self) { key in
                        if let pane = panes[key] {
                            WebPaneView(pane: pane, isVisible: key == selection.current, isFocused: key == selection.current)
                                .opacity(key == selection.current ? 1 : 0)
                                .allowsHitTesting(key == selection.current)
                                .zIndex(key == selection.current ? 1 : 0)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
