import AppKit
import TexoCore
import Foundation
import CEFBridge
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=web app/.build/debug/Context
/// ```
///
///
///
enum WebProbe {
    @MainActor
    static func run() -> Bool {
        guard let page = writeProbePage() else {
            print("✗ 写不出探针页面")
            return false
        }

        let pane = WebPane(sessionID: "probe", url: page.absoluteString)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let host = NSHostingView(rootView: WebPaneView(pane: pane))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()

        var titles: [String?] = []
        var urls: [String] = []
        var loading: [Bool] = []
        pane.onTitle = { titles.append($0) }
        pane.onNavigate = { urls.append($0) }
        pane.onLoadingChanged = { loading.append($0) }
        pane.start()

        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, loading.last != false || titles.isEmpty {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }

        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        check(pane.developerToolsCanEmbed, "当前网页面板满足 DevTools 嵌入尺寸")
        check(
            pane.showDeveloperTools(placement: .embedded, remember: false),
            "页面上的「调试」能按嵌入模式打开 Web Inspector"
        )
        let inspectorDeadline = Date().addingTimeInterval(3)
        while Date() < inspectorDeadline,
              !pane.developerToolsVisible || !pane.developerToolsEmbedded
        {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        check(pane.developerToolsVisible, "Web Inspector 调试界面真的显示了")
        check(pane.developerToolsEmbedded, "Web Inspector 真嵌进了网页宿主窗口")
        check(
            pane.developerToolsWindow === window,
            "嵌入 Inspector 和网页住在同一扇窗口"
        )
        let embeddedFrame = pane.developerToolsAttachmentFrame
        let containerBounds = pane.developerToolsContainerBounds
        check(
            embeddedFrame.map { frame in
                containerBounds.map { bounds in frame.width < bounds.width || frame.height < bounds.height }
                    ?? false
            } ?? false,
            "嵌入后网页真的给 Inspector 让出了空间",
            "page=\(String(describing: embeddedFrame)), container=\(String(describing: containerBounds))"
        )

        check(
            pane.showDeveloperTools(placement: .detached, remember: false),
            "已嵌入的 Inspector 能切到独立窗口"
        )
        let detachDeadline = Date().addingTimeInterval(3)
        while Date() < detachDeadline,
              pane.developerToolsDetachedWindow?.isVisible != true
        {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        check(
            pane.developerToolsDetachedWindow?.isVisible == true,
            "切换后出现独立 Inspector 窗口"
        )

        check(
            pane.showDeveloperTools(placement: .embedded, remember: false),
            "独立 Inspector 能重新嵌回页面"
        )
        let reattachDeadline = Date().addingTimeInterval(3)
        while Date() < reattachDeadline, !pane.developerToolsEmbedded {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        check(pane.developerToolsEmbedded, "独立/嵌入可以来回切换")

        window.setContentSize(NSSize(width: 480, height: 600))
        host.layoutSubtreeIfNeeded()
        let narrowDeadline = Date().addingTimeInterval(3)
        while Date() < narrowDeadline,
              pane.developerToolsDetachedWindow?.isVisible != true
        {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        check(!pane.developerToolsCanEmbed, "窄网页面板会禁用嵌入")
        check(
            pane.developerToolsDetachedWindow?.isVisible == true,
            "网页面板过窄时自动切到独立 Inspector",
            "visible=\(pane.developerToolsVisible), embedded=\(pane.developerToolsEmbedded), "
                + "window=\(String(describing: pane.developerToolsWindow)), "
                + "attachment=\(String(describing: pane.developerToolsAttachmentFrame)), "
                + "container=\(String(describing: pane.developerToolsContainerBounds))"
        )
        pane.closeDeveloperTools()

        check(
            titles.contains("探针页"), "页面报的标题传到了侧边栏那条线上",
            "收到的是 \(titles)"
        )
        if let second = writeSecondPage() {
            urls.removeAll()
            pane.load(second.absoluteString)
            let navigated = Date().addingTimeInterval(15)
            while Date() < navigated, !urls.contains(where: { $0.hasSuffix("second.html") }) {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
            check(
                urls.contains { $0.hasSuffix("second.html") },
                "换一页之后，新地址报了出来",
                "收到的是 \(urls)"
            )
            check(
                pane.currentURL.hasSuffix("second.html"),
                "面板自己也跟到了新那一页",
                "url=\(pane.currentURL)"
            )
            pane.load(page.absoluteString)
            let back = Date().addingTimeInterval(15)
            while Date() < back,
                  !pane.currentURL.hasSuffix("probe.html") || pane.isLoading
            {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
        } else {
            check(false, "写得出第二个探针页面")
        }
        check(
            loading.first == true && loading.last == false, "加载状态先起后落",
            "收到的是 \(loading)"
        )
        check(
            pane.currentURL.hasSuffix("probe.html") && !pane.isLoading,
            "面板自己的状态也停在了正确的地方",
            "url=\(pane.currentURL) loading=\(pane.isLoading)"
        )
        check(
            pane.address == WebAddress.forDisplay(pane.currentURL),
            "地址栏显示的和实际停留的是同一页",
            "address=\(pane.address)"
        )

        let blank = WebPane(sessionID: "probe-blank", url: WebAddress.blank)
        check(blank.address.isEmpty, "新开的空白 tab 地址栏是空的", "address=\(blank.address)")

        guard let oldView = pane.chromiumView else {
            check(false, "面板此刻有一只活着的 chromiumView")
            return false
        }
        let siblingView = blank.chromiumView
        let retainedURL = pane.currentURL
        pane.chromiumView(oldView, renderProcessTerminated: 1)
        check(
            pane.chromiumView === oldView && !pane.contentProcessStopped,
            "内容进程退出的处理不会同步重入当前回调"
        )
        let terminationDeadline = Date().addingTimeInterval(2)
        while Date() < terminationDeadline, !pane.contentProcessStopped {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        check(
            pane.contentProcessStopped && pane.chromiumView !== oldView,
            "退出后只替换这一只 tab 的视图"
        )
        check(
            pane.currentURL == retainedURL,
            "保留原地址但不自动重载危险页面",
            "current=\(pane.currentURL)"
        )
        check(
            blank.chromiumView === siblingView && !blank.contentProcessStopped,
            "相邻 tab 不受内容进程退出影响"
        )

        ok = checkIdleDiscard(page: page, window: window) && ok
        ok = (awaitAnswer { await checkMemoryPressure(page: page, window: window) } ?? false) && ok

        try? FileManager.default.removeItem(at: page.deletingLastPathComponent())
        return ok
    }

    ///
    @MainActor
    private static func checkIdleDiscard(page: URL, window: NSWindow) -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }
        func wait(until done: @escaping () -> Bool, seconds: TimeInterval) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline, !done() {
                _ = autoreleasepool {
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
                }
            }
        }

        guard let second = writeSecondPage() else {
            check(false, "写得出第二个探针页面")
            return ok
        }

        var pane: WebPane!
        //
        autoreleasepool {
            pane = WebPane(sessionID: "probe-idle", url: page.absoluteString)
            window.contentView = pane.hostedView
            var loadedOnce = false
            pane.onLoadingChanged = { if !$0 { loadedOnce = true } }
            pane.start()
            wait(until: { loadedOnce && pane.currentURL.hasSuffix("probe.html") }, seconds: 15)
            pane.load(second.absoluteString)
            wait(until: { pane.currentURL.hasSuffix("second.html") && pane.canGoBack }, seconds: 15)
        }
        check(pane.canGoBack, "回收之前这个 tab 有后退历史", "canGoBack=\(pane.canGoBack)")

        let blank = WebPane(sessionID: "probe-idle-blank", url: WebAddress.blank)
        check(!blank.isRestorable, "空白 tab 不参与回收")
        check(pane.isRestorable, "停在页面上的 tab 可以回收")

        pane.discard()
        wait(until: { pane.isDiscarded }, seconds: 5)
        check(pane.isDiscarded && pane.hostedView == nil, "回收之后视图已卸掉")
        window.contentView = nil

        pane.restore()
        check(pane.hostedView != nil, "恢复后视图重新可用")
        wait(
            until: { pane.currentURL.hasSuffix("second.html") && pane.canGoBack && !pane.isLoading },
            seconds: 15
        )
        check(
            pane.currentURL.hasSuffix("second.html"),
            "恢复之后仍然停在回收前那一页",
            "url=\(pane.currentURL)"
        )
        check(
            pane.canGoBack,
            "前进后退历史跟着一起回来了（不是重新加载一张白页）",
            "canGoBack=\(pane.canGoBack)"
        )
        check(ask(pane) == false, "静止的页面不会被当成在放音视频")
        pane.chromiumView?.evaluateJavaScript(
            """
            var fake = document.createElement('video');
            Object.defineProperty(fake, 'paused', { value: false });
            Object.defineProperty(fake, 'ended', { value: false });
            Object.defineProperty(fake, 'currentTime', { value: 5 });
            document.body.appendChild(fake);
            """
        )
        check(ask(pane) == true, "页面里有在播的媒体元素时答得出来 —— 这种 tab 不该被收")

        return ok
    }

    ///
    ///
    @MainActor
    private static func checkMemoryPressure(page: URL, window: NSWindow) async -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        model.settings.webIdleMinutes = 60

        let json = Data("""
        {"id":"pressure-probe","title":"pressure","kind":"web",
         "url":"\(page.absoluteString)","state":"idle","liveness":"restorable"}
        """.utf8)
        guard let session = try? JSONDecoder().decode(Session.self, from: json) else {
            check(false, "造得出一个网页会话")
            return ok
        }

        model.prepareWebPane(for: session)
        guard let pane = model.webPane(for: session) else {
            check(false, "面板建出来了")
            return ok
        }
        window.contentView = pane.hostedView
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, pane.isLoading || pane.chromiumView?.hasBrowser != true {
            _ = autoreleasepool {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
        }
        check(pane.isRestorable, "这个 tab 现在可以被回收", "loading=\(pane.isLoading)")

        pane.touch(Date().addingTimeInterval(-10 * 60))
        await model.sweepIdleWebPanes()
        check(!pane.isDiscarded, "闲了 10 分钟、门槛 60 分钟 —— 平时不动它")

        pane.touch(Date().addingTimeInterval(-10 * 60))
        await model.sweepIdleWebPanes(pressure: .warning)
        check(pane.isDiscarded, "系统报内存吃紧时，同一个 tab 当场就收了")

        model.prepareWebPane(for: session)
        guard let restored = model.webPane(for: session) else {
            check(false, "收完还能恢复回来")
            return ok
        }
        model.selection = DragPayload.session(session.id).text
        restored.touch(Date().addingTimeInterval(-10 * 60))
        await model.sweepIdleWebPanes(pressure: .critical)
        check(!restored.isDiscarded, "压力最大时也不收正选中的那个")

        return ok
    }

    @MainActor
    private static func awaitAnswer(_ work: @escaping () async -> Bool) -> Bool? {
        let box = ProbeAnswer()
        Task { box.value = await work() }
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline, box.value == nil {
            _ = autoreleasepool {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
        }
        return box.value
    }

    ///
    @MainActor
    private static func ask(_ pane: WebPane) -> Bool? {
        let box = ProbeAnswer()
        Task { box.value = await pane.isPlayingMedia() }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, box.value == nil {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return box.value
    }

    static func writeProbePage() -> URL? {
        let dir = ProbeSupport.probeScratch("web-probe")
        let file = dir.appendingPathComponent("probe.html")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try "<meta charset=utf-8><title>探针页</title><h1>hi</h1>"
                .write(to: file, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        return file
    }

    static func writeSecondPage() -> URL? {
        let dir = ProbeSupport.probeScratch("web-probe")
        let file = dir.appendingPathComponent("second.html")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try "<meta charset=utf-8><title>第二页</title><h1>second</h1>"
                .write(to: file, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        return file
    }
}

@MainActor
private final class ProbeAnswer {
    var value: Bool?
}
