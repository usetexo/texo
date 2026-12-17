import AppKit
import CEFBridge
import TexoCore
import Foundation
import SwiftUI

///
///
enum ChromiumProbe {
    @MainActor
    static func run() -> Bool {
        let home = ProbeSupport.claimProbeRoot("chromium")
        defer { ProbeSupport.releaseProbeRoot(home) }
        guard ProbeSupport.prepareBrowserProbeHost() else { return false }
        let tally = Tally()
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            tally.check(passed, what, detail())
        }

        let scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("texo-chromium-probe-\(getpid())")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        WebEngine.bootstrap(rootCache: scratch.appendingPathComponent("chromium").path)
        check(
            WebEngine.current == .chromium, "Chromium 起来了",
            "TEXO_CHROMIUM_FRAMEWORKS=\(ProcessInfo.processInfo.environment["TEXO_CHROMIUM_FRAMEWORKS"] ?? "(没设)")"
        )
        guard WebEngine.current == .chromium else { return false }
        print("  Chromium \(CTXChromium.chromiumVersion())")
        check(CTXChromium.probeMessagePumpCoalescing(),
              "一千次立即调度只排一个主队列任务，后续延迟请求可取消它")
        check(CTXChromium.probeTranscriptScrollDeferral(),
              "原生滚动暂停消息泵，嵌套手势结束后只恢复一次")
        check(CTXChromium.messagePumpMetrics()["fallbackDelayMS"]?.intValue == 250,
              "没有页面时消息泵保留低频兜底")
        let idlePump = CTXChromium.messagePumpMetrics()["fallback"]?.intValue ?? 0
        wait(seconds: 1.2) { false }
        let idleTicks = (CTXChromium.messagePumpMetrics()["fallback"]?.intValue ?? 0) - idlePump
        check(idleTicks <= 8, "空闲消息泵不再每秒兜底三十次", "fallback=\(idleTicks)")
        print("METRIC chromium-idle seconds=1.2 fallback=\(idleTicks)")

        func writePage(_ name: String, title: String, body: String) -> URL {
            let url = scratch.appendingPathComponent(name)
            let html = """
            <!doctype html><html><head><meta charset="utf-8"><title>\(title)</title>
            <link rel="icon" href="probe-icon.png"></head>
            <body style="background:#123;color:#eee;font:20px system-ui"><h1 id="h">\(body)</h1></body></html>
            """
            try? html.write(to: url, atomically: true, encoding: .utf8)
            return url
        }
        let first = writePage("first.html", title: "探针页", body: "第一页")
        let second = writePage("second.html", title: "第二页", body: "第二页")

        let only = ProcessInfo.processInfo.environment["TEXO_PROBE_CHROMIUM_ONLY"]
        if let only {
            switch only {
            case "forms": runForms(tally)
            case "auth": runBasicAuth(tally)
            case "pip": runAutoPictureInPicture(tally, scratch: scratch)
            default: check(false, "不认识的 TEXO_PROBE_CHROMIUM_ONLY=\(only)")
            }
            return tally.ok
        }

        let pane = WebPane(sessionID: "probe-chromium", url: first.absoluteString)
        check(pane.engine == .chromium, "面板按当前内核建成了 Chromium")
        check(pane.chromiumView != nil, "面板里只有 Chromium 那只 view")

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
        var favicons: [FaviconCandidate] = []
        pane.onTitle = { titles.append($0) }
        pane.onNavigate = { urls.append($0) }
        pane.onLoadingChanged = { loading.append($0) }
        pane.onFaviconCandidates = { candidates, _ in favicons = candidates }
        pane.start()

        wait(seconds: 20) { loading.last == false && titles.contains("探针页") }
        check(pane.chromiumView?.hasBrowser == true, "browser 建出来了")
        check(CTXChromium.messagePumpMetrics()["fallbackDelayMS"]?.intValue == 33,
              "真实页面恢复正常消息泵频率")
        check(titles.contains("探针页"), "标题报上来了", "titles=\(titles)")
        check(loading.first == true && loading.last == false, "加载状态走完一个来回", "loading=\(loading)")
        check(
            urls.isEmpty, "第一页的地址没有重复上报（broker 本来就知道它）", "urls=\(urls)"
        )
        check(pane.currentURL == first.absoluteString, "currentURL 是第一页", pane.currentURL)
        let browserView = pane.chromiumView?.subviews.first
        check(
            browserView.map { $0.frame.width > 800 && $0.frame.height > 400 } ?? false,
            "Chromium 的 view 跟着容器长到了真尺寸",
            "frame=\(String(describing: browserView?.frame)) container=\(String(describing: pane.chromiumView?.bounds))"
        )
        check(
            favicons.contains { $0.href.hasSuffix("probe-icon.png") },
            "图标候选报上来了", "favicons=\(favicons)"
        )

        var answer: Any?
        var jsError: Error?
        var jsDone = false
        pane.chromiumView?.evaluateJavaScript("document.title + '|' + (1 + 2)") { result, error in
            answer = result
            jsError = error
            jsDone = true
        }
        wait(seconds: 10) { jsDone }
        check(
            (answer as? String) == "探针页|3", "DevTools 协议跑 JS 拿得回结果",
            "answer=\(String(describing: answer)) error=\(String(describing: jsError))"
        )
        var mediaAnswered = false
        var media = true
        Task { @MainActor in
            media = await pane.isPlayingMedia()
            mediaAnswered = true
        }
        wait(seconds: 10) { mediaAnswered }
        check(mediaAnswered && !media, "isPlayingMedia 问得到答案且是「没在放」")

        pane.load(second.absoluteString)
        wait(seconds: 20) { urls.last == second.absoluteString && titles.last == "第二页" && loading.last == false }
        check(urls.last == second.absoluteString, "换页之后地址报上来了", "urls=\(urls)")
        check(titles.last == "第二页", "换页之后标题报上来了", "titles=\(titles)")
        wait(seconds: 3) { pane.canGoBack }
        check(pane.canGoBack, "有了后退历史")

        let helpers = helperProcessCount()
        check(helpers >= 2, "Chromium 的子进程在跑（渲染、GPU…）", "count=\(helpers)")

        check(pane.developerToolsCanEmbed, "当前网页面板满足 DevTools 嵌入尺寸")
        check(pane.showDeveloperTools(placement: .embedded, remember: false), "「调试」能按嵌入模式打开 DevTools")
        wait(seconds: 10) { pane.developerToolsVisible && pane.developerToolsWindow?.parent === window }
        check(pane.developerToolsVisible, "DevTools 真的显示了")
        check(pane.developerToolsEmbedded, "DevTools 真嵌进了网页宿主窗口")
        check(pane.developerToolsWindow?.parent === window, "嵌入的 DevTools 停靠成了网页宿主窗口的子窗")
        let pageFrame = pane.developerToolsAttachmentFrame
        let containerBounds = pane.developerToolsContainerBounds
        check(
            pageFrame.map { frame in containerBounds.map { frame.height < $0.height } ?? false } ?? false,
            "嵌入后网页真的给 DevTools 让出了空间",
            "page=\(String(describing: pageFrame)) container=\(String(describing: containerBounds))"
        )
        check(pane.showDeveloperTools(placement: .detached, remember: false), "已嵌入的 DevTools 能切到独立窗口")
        wait(seconds: 10) { pane.developerToolsDetachedWindow?.isVisible == true }
        check(pane.developerToolsDetachedWindow?.isVisible == true, "切换后出现独立 DevTools 窗口")
        pane.closeDeveloperTools()
        wait(seconds: 10) { !pane.developerToolsVisible }
        check(!pane.developerToolsVisible, "DevTools 关得掉")

        let before = pane.chromiumView
        pane.discard()
        wait(seconds: 10) { pane.isDiscarded }
        check(pane.isDiscarded, "回收之后面板算作已回收")
        check(CTXChromium.messagePumpMetrics()["fallbackDelayMS"]?.intValue == 250,
              "全部页面卸载后回到低频兜底")
        check(pane.chromiumView === before && pane.hostedView == nil, "回收没拆 browser，只是从容器里撤下来了")
        check(pane.currentURL == second.absoluteString, "回收期间 currentURL 没被空白页顶掉", pane.currentURL)
        pane.restore()
        check(!pane.isDiscarded && pane.chromiumView === before, "恢复是原地换回来，还是同一只 view")
        check(CTXChromium.messagePumpMetrics()["fallbackDelayMS"]?.intValue == 33,
              "恢复页面立即恢复正常消息泵频率")
        wait(seconds: 20) { pane.chromiumView?.title == "第二页" && !pane.isLoading }
        check(
            pane.chromiumView?.title == "第二页", "恢复之后回到了回收前那一页",
            "title=\(pane.chromiumView?.title ?? "nil") url=\(pane.currentURL)"
        )
        check(pane.currentURL == second.absoluteString, "恢复之后 currentURL 没变", pane.currentURL)
        wait(seconds: 5) { pane.canGoBack }
        check(pane.canGoBack, "恢复之后前进后退历史还在")

        window.orderOut(nil)

        runForms(tally)
        runBasicAuth(tally)
        runAutoPictureInPicture(tally, scratch: scratch)
        return tally.ok
    }

    @MainActor
    static func runBasicAuth(_ tally: Tally, engine: WebEngine = .chromium) {
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            tally.check(passed, what, detail())
        }
        let user = "bob"
        let password = "pa55-密码"
        let realm = "probe-area"
        var servers: [BasicAuthServer] = []
        defer { servers.forEach { $0.stop() } }
        func newServer() -> BasicAuthServer? {
            guard let server = BasicAuthServer(user: user, password: password, realm: realm) else { return nil }
            servers.append(server)
            wait(seconds: 5) { server.port != 0 }
            return server.port != 0 ? server : nil
        }
        func makePane(url: String, vault: WebCredentialVault) -> (pane: WebPane, window: NSWindow) {
            let pane = WebPane(sessionID: "chromium-auth-probe", url: url, credentials: vault, engine: engine)
            let window = NSWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 600),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            let host = NSHostingView(rootView: WebPaneView(pane: pane))
            host.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            host.layoutSubtreeIfNeeded()
            pane.start()
            return (pane, window)
        }

        guard let first = newServer() else {
            check(false, "basic auth 探针服务起不来", "")
            return
        }
        let vault = WebFormProbe.freshVault()
        let ask = makePane(url: first.base, vault: vault)
        defer { ask.window.orderOut(nil) }
        wait(seconds: 15) { ask.pane.authPrompt != nil }
        check(ask.pane.authPrompt != nil, "（Chromium）服务器要密码时弹了登录框", "")
        check(ask.pane.authPrompt?.realm == realm, "（Chromium）realm 原样显示", ask.pane.authPrompt?.realm ?? "nil")
        check(vault.credential(for: first.key) == nil, "（Chromium）弹框时保险库里还没有这一条", "")
        ask.pane.authUser = user
        ask.pane.authPassword = password
        ask.pane.authRemember = true
        ask.pane.submitAuth()
        wait(seconds: 15) { ask.pane.chromiumView?.title == "登录成功" }
        check(ask.pane.chromiumView?.title == "登录成功", "（Chromium）填了密码之后登进去了", ask.pane.chromiumView?.title ?? "nil")
        wait(seconds: 5) { vault.credential(for: first.key) != nil }
        check(
            vault.credential(for: first.key) == WebCredential(user: user, password: password),
            "（Chromium）登录成功之后密码才进保险库", String(describing: vault.credential(for: first.key))
        )

        guard let known = newServer() else {
            check(false, "第二台 basic auth 探针服务起不来", "")
            return
        }
        let knownVault = WebFormProbe.freshVault()
        knownVault.save(WebCredential(user: user, password: password), for: known.key)
        let auto = makePane(url: known.base, vault: knownVault)
        defer { auto.window.orderOut(nil) }
        wait(seconds: 15) { auto.pane.chromiumView?.title == "登录成功" }
        check(auto.pane.chromiumView?.title == "登录成功", "（Chromium）保险库里存过的密码自动送出去，直接登进去了", auto.pane.chromiumView?.title ?? "nil")
        check(auto.pane.authPrompt == nil, "（Chromium）存过的那一处没有弹框", "")
        check(known.authorizedHits >= 1, "（Chromium）服务器确实收到了带密码的请求", "hits=\(known.authorizedHits)")

        guard let strict = newServer() else {
            check(false, "第三台 basic auth 探针服务起不来", "")
            return
        }
        let wrongVault = WebFormProbe.freshVault()
        wrongVault.save(WebCredential(user: user, password: "wrong"), for: strict.key)
        let wrong = makePane(url: strict.base, vault: wrongVault)
        defer { wrong.window.orderOut(nil) }
        wait(seconds: 15) { wrong.pane.authPrompt != nil }
        check(wrong.pane.authPrompt != nil, "（Chromium）存的密码被拒之后改成问人", "")
        check(wrong.pane.authPrompt?.retry == true, "（Chromium）问的时候说明了「刚才那份不对」", "")
        check(wrong.pane.authUser == user, "（Chromium）用户名预填了存过的那个", wrong.pane.authUser)
    }

    ///
    @MainActor
    static func persist() -> Bool {
        let tally = Tally()
        let env = ProcessInfo.processInfo.environment
        guard let phase = env["TEXO_PROBE_PERSIST"], let url = env["TEXO_PROBE_PERSIST_URL"] else {
            tally.check(false, "要 TEXO_PROBE_PERSIST=write|read 和 TEXO_PROBE_PERSIST_URL")
            return false
        }
        guard ProbeSupport.prepareBrowserProbeHost() else { return false }
        let profile = env["TEXO_PROBE_PERSIST_PROFILE"].flatMap { $0.isEmpty ? nil : $0 }
        WebEngine.bootstrap()
        tally.check(WebEngine.current == .chromium, "Chromium 起来了")
        guard WebEngine.current == .chromium else { return false }
        let pane = WebPane(sessionID: "persist-probe", url: url, profile: profile)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let host = NSHostingView(rootView: WebPaneView(pane: pane))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        pane.start()
        wait(seconds: 20) { pane.chromiumView?.hasBrowser == true && !pane.isLoading && pane.chromiumView?.title != "" }
        tally.check(!pane.isLoading, "页面开了", pane.chromiumView?.title ?? "nil")
        func eval(_ script: String) -> Any? {
            var out: Any?
            var done = false
            pane.chromiumView?.evaluateJavaScript(script) { r, _ in
                out = r
                done = true
            }
            wait(seconds: 5) { done }
            return out
        }
        if phase == "write" {
            _ = eval("""
            document.cookie = 'sess=login-\(profile ?? "global")';
            document.cookie = 'persist=yes; max-age=86400';
            localStorage.setItem('token', 'ls-\(profile ?? "global")');
            document.cookie
            """)
            wait(seconds: 3) { false }
            let written = eval("document.cookie") as? String ?? ""
            tally.check(written.contains("sess=login"), "写进去了", written)
            CTXChromium.shutdown()
        } else {
            let cookie = eval("document.cookie") as? String ?? ""
            let token = eval("localStorage.getItem('token')") as? String ?? ""
            tally.check(cookie.contains("persist=yes"), "持久 cookie 回来了", cookie)
            tally.check(cookie.contains("sess=login"), "会话 cookie（登录态那种）回来了", cookie)
            tally.check(token.hasPrefix("ls-"), "localStorage 回来了", token)
        }
        window.orderOut(nil)
        return tally.ok
    }

    final class Tally {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail)")
            ok = ok && passed
        }
    }

    @MainActor
    static func wait(seconds: TimeInterval, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !done() {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }

    @MainActor
    static func runForms(_ tally: Tally, engine: WebEngine = .chromium) {
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            tally.check(passed, what, detail())
        }
        let user = "alice"
        let password = "s3cret-密码"
        var servers: [FormLoginServer] = []
        defer { servers.forEach { $0.stop() } }
        func newServer(spa: Bool = false) -> FormLoginServer? {
            guard let server = FormLoginServer(user: user, password: password, spa: spa) else { return nil }
            servers.append(server)
            wait(seconds: 5) { server.port != 0 }
            return server.port != 0 ? server : nil
        }
        func makePane(url: String, vault: WebCredentialVault) -> (pane: WebPane, window: NSWindow) {
            let pane = WebPane(sessionID: "chromium-form-probe", url: url, credentials: vault, engine: engine)
            let window = NSWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 600),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            let host = NSHostingView(rootView: WebPaneView(pane: pane))
            host.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            host.layoutSubtreeIfNeeded()
            pane.start()
            return (pane, window)
        }
        func eval(_ pane: WebPane, _ script: String) -> Any? {
            guard let view = pane.chromiumView else { return nil }
            var done = false
            var out: Any?
            view.evaluateJavaScript(script) { result, _ in
                out = result
                done = true
            }
            wait(seconds: 5) { done }
            return out
        }
        func value(_ pane: WebPane, _ selector: String) -> String? {
            eval(pane, "(document.querySelector('\(selector)') || {}).value") as? String
        }
        func quoted(_ value: String) -> String {
            String(data: (try? JSONEncoder().encode(value)) ?? Data("\"\"".utf8), encoding: .utf8) ?? "\"\""
        }

        guard let known = newServer() else {
            check(false, "表单探针服务起不来", "")
            return
        }
        let knownVault = WebFormProbe.freshVault()
        knownVault.saveForm(WebCredential(user: user, password: password), for: known.site)
        let auto = makePane(url: known.base, vault: knownVault)
        defer { auto.window.orderOut(nil) }
        wait(seconds: 20) { value(auto.pane, "#u") == user }
        check(value(auto.pane, "#u") == user, "（Chromium）存过的账号名被自动填进去了", "框里是「\(value(auto.pane, "#u") ?? "nil")」")
        check(value(auto.pane, "#p") == password, "（Chromium）密码也填进去了", "框里是「\(value(auto.pane, "#p") ?? "nil")」")
        _ = eval(auto.pane, "document.querySelector('#u').value = ''; 1")
        wait(seconds: 0.8) { false }
        check(value(auto.pane, "#u") == "", "（Chromium）手动清掉之后不会被再填一次", "又变成了「\(value(auto.pane, "#u") ?? "nil")」")

        guard let fresh = newServer() else {
            check(false, "第二台表单探针服务起不来", "")
            return
        }
        let vault = WebFormProbe.freshVault()
        let save = makePane(url: fresh.base, vault: vault)
        defer { save.window.orderOut(nil) }
        wait(seconds: 20) { save.pane.chromiumView?.title == "要登录" }
        check(save.pane.chromiumView?.title == "要登录", "（Chromium）登录页打开了", save.pane.chromiumView?.title ?? "nil")
        wait(seconds: 5) { (eval(save.pane, "typeof window.__ctxForms") as? String) != "object" ? false : true }
        _ = eval(save.pane, """
        (function () {
          var u = document.querySelector('#u');
          var p = document.querySelector('#p');
          u.value = \(quoted(user));
          p.value = \(quoted(password));
          u.dispatchEvent(new Event('input', { bubbles: true }));
          p.dispatchEvent(new Event('input', { bubbles: true }));
          document.querySelector('#go').click();
          return 1;
        })()
        """)
        wait(seconds: 20) { save.pane.chromiumView?.title == "登录成功" }
        check(save.pane.chromiumView?.title == "登录成功", "（Chromium）表单提交之后真的登进去了", save.pane.chromiumView?.title ?? "nil")
        wait(seconds: 10) { save.pane.formSave != nil }
        check(save.pane.formSave != nil, "（Chromium）登录成功之后问了「要保存吗」", "")
        check(vault.formCredentials(for: fresh.site).isEmpty, "（Chromium）在人点「保存」之前，一个字都没落盘", "已经存了 \(vault.formCredentials(for: fresh.site).count) 条")
        save.pane.saveForm()
        check(
            vault.formCredentials(for: fresh.site) == [WebCredential(user: user, password: password)],
            "（Chromium）点了「保存」之后才进保险库", "存到的是 \(vault.formCredentials(for: fresh.site))"
        )

        guard let spa = newServer(spa: true) else {
            check(false, "第三台表单探针服务起不来", "")
            return
        }
        let spaVault = WebFormProbe.freshVault()
        let single = makePane(url: spa.base, vault: spaVault)
        defer { single.window.orderOut(nil) }
        wait(seconds: 20) { (eval(single.pane, "typeof window.__ctxForms") as? String) == "object" || value(single.pane, "#u") != nil }
        wait(seconds: 5) { (eval(single.pane, "typeof window.__ctxForms") as? String) != "object" ? false : true }
        _ = eval(single.pane, """
        (function () {
          var u = document.querySelector('#u');
          var p = document.querySelector('#p');
          u.value = \(quoted(user));
          p.value = \(quoted(password));
          u.dispatchEvent(new Event('input', { bubbles: true }));
          p.dispatchEvent(new Event('input', { bubbles: true }));
          document.querySelector('#go').click();
          return 1;
        })()
        """)
        wait(seconds: 20) { single.pane.formSave != nil }
        check(single.pane.formSave != nil, "（Chromium）单页应用登录（不导航）之后也问了「要保存吗」", "")
        return
    }

    ///
    @MainActor
    private static func runAutoPictureInPicture(_ tally: Tally, scratch: URL) {
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            tally.check(passed, what, detail())
        }
        let video = """
        <video id="v" src="\(tinyWebMDataURL)" loop autoplay \
        style="width:400px;height:225px;background:#222"></video>
        """
        let page = scratch.appendingPathComponent("pip.html")
        try? """
        <!doctype html><html><head><meta charset="utf-8"><title>画中画探针</title></head>
        <body style="background:#000;margin:0">\(video)</body></html>
        """.write(to: page, atomically: true, encoding: .utf8)
        try? """
        <!doctype html><html><head><meta charset="utf-8"><title>子框架</title></head>
        <body style="background:#000;margin:0">\(video)</body></html>
        """.write(to: scratch.appendingPathComponent("pip-frame.html"), atomically: true, encoding: .utf8)
        let outer = scratch.appendingPathComponent("pip-outer.html")
        try? """
        <!doctype html><html><head><meta charset="utf-8"><title>外层页</title></head>
        <body style="background:#123;margin:0"><h1 style="color:#eee">外层没有视频</h1>
        <iframe src="pip-frame.html" style="width:480px;height:300px;border:0"></iframe></body></html>
        """.write(to: outer, atomically: true, encoding: .utf8)

        let pane = WebPane(sessionID: "chromium-pip-probe", url: page.absoluteString)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let visibility = ProbeVisibility()
        let host = NSHostingView(rootView: PictureInPictureHarness(visibility: visibility, pane: pane))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil) }
        var returned = 0
        pane.autoPictureInPicture.onReturnToTab = { returned += 1 }
        pane.start()

        func eval(_ script: String, world: String? = nil) -> Any? {
            guard let view = pane.chromiumView else { return nil }
            var done = false
            var out: Any?
            if let world {
                view.evaluateJavaScript(script, inWorld: world) { result, _ in
                    out = result
                    done = true
                }
            } else {
                view.evaluateJavaScript(script) { result, _ in
                    out = result
                    done = true
                }
            }
            wait(seconds: 5) { done }
            return out
        }
        func show(_ visible: Bool) {
            visibility.shown = visible
            host.layoutSubtreeIfNeeded()
        }
        func inPictureInPicture() -> Bool {
            (eval("!!document.pictureInPictureElement") as? NSNumber)?.boolValue ?? false
        }
        func pageState() -> String {
            String(describing: eval("window.__ctxVideo && window.__ctxVideo.state()", world: WebVideoScript.world))
        }
        func visibleWindows() -> Int { NSApp.windows.filter(\.isVisible).count }
        let auto = pane.autoPictureInPicture

        wait(seconds: 20) { auto.hasCandidate }
        check(auto.hasCandidate, "（画中画）注入脚本认出了正在放的 <video>", pageState())
        let windowsBefore = visibleWindows()
        show(false)
        wait(seconds: 10) { pane.pictureInPictureActive }
        check(pane.pictureInPictureActive, "（画中画）藏起来之后视频进了画中画", "lastFailure=\(auto.lastFailure ?? "nil") \(pageState())")
        check(inPictureInPicture(), "（画中画）页面自己也说 pictureInPictureElement 有了", pageState())
        check(
            (eval("document.visibilityState") as? String) == "hidden",
            "（画中画）藏起来的面板在页面眼里是 hidden", String(describing: eval("document.visibilityState"))
        )
        wait(seconds: 5) { visibleWindows() > windowsBefore }
        check(visibleWindows() > windowsBefore, "（画中画）Chromium 真开了一扇画中画窗", "before=\(windowsBefore) now=\(visibleWindows())")
        show(true)
        wait(seconds: 10) { !pane.pictureInPictureActive }
        check(!pane.pictureInPictureActive, "（画中画）露出来之后收回去了", pageState())
        wait(seconds: 5) { !inPictureInPicture() }
        check(!inPictureInPicture(), "（画中画）页面里 pictureInPictureElement 也空了", pageState())
        wait(seconds: 5) { visibleWindows() == windowsBefore }
        check(visibleWindows() == windowsBefore, "（画中画）画中画窗关了", "before=\(windowsBefore) now=\(visibleWindows())")
        check(auto.hasCandidate, "（画中画）收回来之后视频还在放", pageState())

        _ = eval("document.getElementById('v').pause(); 1")
        wait(seconds: 5) { !auto.hasCandidate }
        check(!auto.hasCandidate, "（画中画）暂停之后脚本报「没有了」", pageState())
        show(false)
        wait(seconds: 2) { pane.pictureInPictureActive }
        check(!pane.pictureInPictureActive, "（画中画）停着的视频切走不弹", pageState())
        show(true)

        _ = eval("var v = document.getElementById('v'); v.muted = true; v.play(); 1")
        wait(seconds: 2) { false }
        check(!auto.hasCandidate, "（画中画）静音的视频不算「正在看」", pageState())
        show(false)
        wait(seconds: 2) { pane.pictureInPictureActive }
        check(!pane.pictureInPictureActive, "（画中画）静音的视频切走不弹", pageState())
        show(true)
        _ = eval("document.getElementById('v').muted = false; 1")
        wait(seconds: 5) { auto.hasCandidate }
        check(auto.hasCandidate, "（画中画）取消静音之后又算了", pageState())

        show(false)
        wait(seconds: 10) { pane.pictureInPictureActive }
        check(pane.pictureInPictureActive, "（画中画）第二次切走又进了画中画", "lastFailure=\(auto.lastFailure ?? "nil")")
        _ = eval("document.exitPictureInPicture(); 1")
        wait(seconds: 5) { returned == 1 }
        check(returned == 1, "（画中画）视频没停就关窗 = 「回到标签页」，报回来了", "returned=\(returned)")
        check(!pane.pictureInPictureActive, "（画中画）Swift 这侧知道画中画没了", pageState())
        show(true)
        wait(seconds: 2) { false }

        show(false)
        wait(seconds: 10) { pane.pictureInPictureActive }
        check(pane.pictureInPictureActive, "（画中画）第三次切走又进了画中画", "lastFailure=\(auto.lastFailure ?? "nil")")
        _ = eval("document.exitPictureInPicture().then(function () { document.getElementById('v').pause(); }); 1")
        wait(seconds: 5) { !pane.pictureInPictureActive }
        check(!pane.pictureInPictureActive, "（画中画）点 × 之后 Swift 这侧也知道了", pageState())
        wait(seconds: 2) { false }
        check(returned == 1, "（画中画）点 ×（视频停了）不算「回到标签页」", "returned=\(returned)")
        check(!pane.pictureInPictureActive, "（画中画）关了窗的这一轮不再自己弹回去", pageState())
        show(true)
        _ = eval("document.getElementById('v').play(); 1")
        wait(seconds: 5) { auto.hasCandidate }

        auto.enabled = false
        show(false)
        wait(seconds: 2) { pane.pictureInPictureActive }
        check(!pane.pictureInPictureActive, "（画中画）设置里关掉之后切走不弹", pageState())
        show(true)
        auto.enabled = true

        pane.load(outer.absoluteString)
        wait(seconds: 20) { pane.chromiumView?.title == "外层页" && auto.hasCandidate }
        check(auto.hasCandidate, "（画中画）iframe 里的视频也认出来了", "frames=\(auto.frames)")
        show(false)
        wait(seconds: 10) { pane.pictureInPictureActive }
        check(pane.pictureInPictureActive, "（画中画）iframe 里的视频切走也进了画中画", "lastFailure=\(auto.lastFailure ?? "nil")")
        check(!inPictureInPicture(), "（画中画）外层页自己没有画中画元素（是子框架的）")
        wait(seconds: 5) { visibleWindows() > windowsBefore }
        check(visibleWindows() > windowsBefore, "（画中画）iframe 那次也真开了一扇窗", "before=\(windowsBefore) now=\(visibleWindows())")
        show(true)
        wait(seconds: 10) { !pane.pictureInPictureActive }
        check(!pane.pictureInPictureActive, "（画中画）切回来收回去了（iframe）")
    }

    @MainActor
    final class ProbeVisibility: ObservableObject {
        @Published var shown = true
    }

    struct PictureInPictureHarness: View {
        @ObservedObject var visibility: ProbeVisibility
        let pane: WebPane

        var body: some View {
            WebPaneView(pane: pane, isVisible: visibility.shown)
        }
    }

    ///
    private static let tinyWebMDataURL = "data:video/webm;base64,GkXfo59ChoEBQveBAULygQRC84EIQoKEd2VibUKHgQRChYECGFOAZwEAAAAAAAyfEU2bdLpNu4tTq4QVSalmU6yBoU27i1OrhBZUrmtTrIHYTbuMU6uEElTDZ1OsggGLTbuMU6uEHFO7a1OsggyJ7AEAAAAAAABZAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAVSalmsirXsYMPQkBNgI1MYXZmNjIuMTIuMTAxV0GNTGF2ZjYyLjEyLjEwMUSJiECngAAAAAAAFlSua0CtrgEAAAAAAAA/14EBc8WIpTfj4UR390ScgQAitZyDdW5kiIEAhoVWX1ZQOIOBASPjg4QL68IA4JCwgUC6gSSagQJVsIRVuYEBrgEAAAAAAABc14ECc8WIwWXgRSDixD+cgQAitZyDdW5kiIEAhoZBX09QVVNWqoNjLqBWu4QExLQAg4EC4ZGfgQG1iEC/QAAAAAAAYmSBEGOik09wdXNIZWFkAQE4AUAfAAAAAAASVMNnQNZzc6BjwIBnyJpFo4dFTkNPREVSRIeNTGF2ZjYyLjEyLjEwMXNz1mPAi2PFiKU34+FEd/dEZ8ihRaOHRU5DT0RFUkSHlExhdmM2Mi4yOC4xMDEgbGlidnB4Z8ihRaOIRFVSQVRJT05Eh5MwMDowMDowMy4wMDAwMDAwMDAAc3PXY8CLY8WIwWXgRSDixD9nyKJFo4dFTkNPREVSRIeVTGF2YzYyLjI4LjEwMSBsaWJvcHVzZ8ihRaOIRFVSQVRJT05Eh5MwMDowMDowMy4wMDgwMDAwMDAAH0O2dUoc54EAo4uCAACACAvmOyOrYKPFgQAAgHADAJ0BKkAAJAAARwiFhYiZhIgCggLsugP4AgghIrDCiY4ikAD++0KD/8Ka+FNfCmv+FNf/Rh/DD+GH94ePPNuoo4qCABWACAissw7Go4qCACmACAissw7Go4qCAD2ACAissw7Go4qCAFGACAissw7Go4qCAGWACAissw7Go4qCAHmACAissw7Go4qCAI2ACAissw7Go4qCAKGACAissw7Go4qCALWACAissw7Go4qCAMmACAissw7Go6+BAMgAMQIAAxBgABgAHlf0DAA9CbjwRAD+8Bvf/5Ka/xty1fubjrUTrZ34gj5Y4KOKggDdgAgIrLMOxqOKggDxgAgIrLMOxqOKggEFgAgIrLMOxqOKggEZgAgIrLMOxqOKggEtgAgIrLMOxqOKggFBgAgIrLMOxqOKggFVgAgIrLMOxqOKggFpgAgIrLMOxqOKggF9gAgIrLMOxqOKggGRgAgIrLMOxqOrgQGQABECAAMQSAAYABpP9AwAFPqqqID+8NcD/5miY5j9q//FKfSOfSrdgKOKggGlgAgIrLMOxqOKggG5gAgIrLMOxqOKggHNgAgIrLMOxqOKggHhgAgIrLMOxqOKggH1gAgIrLMOxqOKggIJgAgIrLMOxqOKggIdgAgIrLMOxqOKggIxgAgIrLMOxqOKggJFgAgIrLMOxqOKggJZgAgIrLMOxqOsgQJYABECAAMQNAAYABpP9AwAFPqqqID+9Bi3/0mzxNnibPkkf/hVuGIZOgCjioICbYAICKyzDsajioICgYAICKyzDsajioIClYAICKyzDsajioICqYAICKyzDsajioICvYAICKyzDsajioIC0YAICKyzDsajioIC5YAICKyzDsajioIC+YAICKyzDsajioIDDYAICKyzDsajioIDIYAICKyzDsajrYEDIAARAgADECQAGAAaT/QMABT6qqiA/vhff/+2h/Wh/Wh/1Hf/ylXgsbm+AKOKggM1gAgIrLMOxqOKggNJgAgIrLMOxqOKggNdgAgIrLMOxqOKggNxgAgIrLMOxqOKggOFgAgIrLMOxqOKggOZgAgIrLMOxqOKggOtgAgIrLMOxqOKggPBgAgIrLMOxqOKggPVgAgIrLMOxqOKggPpgAgIrLMOxqOygQPoADECAAMQGAAYAB5X9AwAPQm48EQA/vpFy/++gHvQD3oB/i//+dg2JdrwFPaoG/CjioID/YAICKyzDsajioIEEYAICKyzDsajioIEJYAICKyzDsajioIEOYAICKyzDsajioIETYAICKyzDsajioIEYYAICKyzDsajioIEdYAICKyzDsajioIEiYAICKyzDsajioIEnYAICKyzDsajioIEsYAICKyzDsajsIEEsAARAgADEBAAGAAaT/QMABT6qqiA/vxeZ//loXy0L5aF/y0L/9ZX8yv5lf7uwKOKggTFgAgIrLMOxqOKggTZgAgIrLMOxqOKggTtgAgIrLMOxqOKggUBgAgIrLMOxqOKggUVgAgIrLMOxqOKggUpgAgIrLMOxqOKggU9gAgIrLMOxqOKggVRgAgIrLMOxqOKggVlgAgIrLMOxqOKggV5gAgIrLMOxqOwgQV4ABECAAMQEAAYABpP9AwAFPqqqID+/F5n/+WhfLQvloX/LQv/1lfzK/mV/u7Ao4qCBY2ACAissw7Go4qCBaGACAissw7Go4qCBbWACAissw7Go4qCBcmACAissw7Go4qCBd2ACAissw7Go4qCBfGACAissw7Go4qCBgWACAissw7Go4qCBhmACAissw7Go4qCBi2ACAissw7Go4qCBkGACAissw7Go7CBBkAAEQIAAxAQABgAGk/0DAAU+qqogP78Xmf/5aF8tC+Whf8tC//WV/Mr+ZX+7sCjioIGVYAICKyzDsajioIGaYAICKyzDsajioIGfYAICKyzDsajioIGkYAICKyzDsajioIGpYAICKyzDsajioIGuYAICKyzDsajioIGzYAICKyzDsajioIG4YAICKyzDsajioIG9YAICKyzDsajioIHCYAICKyzDsajsIEHCAARAgADEBAAGAAaT/QMABT6qqiA/vxeZ//loXy0L5aF/y0L/9ZX8yv5lf7uwKOKggcdgAgIrLMOxqOKggcxgAgIrLMOxqOKggdFgAgIrLMOxqOKggdZgAgIrLMOxqOKggdtgAgIrLMOxqOKggeBgAgIrLMOxqOKggeVgAgIrLMOxqOKggepgAgIrLMOxqOKgge9gAgIrLMOxqOKggfRgAgIrLMOxqOwgQfQABECAAMQEAAYABpP9AwAFPqqqID+/F5n/+WhfLQvloX/LQv/1lfzK/mV/u7Ao4qCB+WACAissw7Go4qCB/mACAissw7Go4qCCA2ACAissw7Go4qCCCGACAissw7Go4qCCDWACAissw7Go4qCCEmACAissw7Go4qCCF2ACAissw7Go4qCCHGACAissw7Go4qCCIWACAissw7Go4qCCJmACAissw7Go7CBCJgAEQIAAxAQABgAGk/0DAAU+qqogP78Xmf/5aF8tC+Whf8tC//WV/Mr+ZX+7sCjioIIrYAICKyzDsajioIIwYAICKyzDsajioII1YAICKyzDsajioII6YAICKyzDsajioII/YAICKyzDsajioIJEYAICKyzDsajioIJJYAICKyzDsajioIJOYAICKyzDsajioIJTYAICKyzDsajioIJYYAICKyzDsajsIEJYAARAgADEBAAGAAaT/QMABT6qqiA/vxeZ//loXy0L5aF/y0L/9ZX8yv5lf7uwKOKggl1gAgIrLMOxqOKggmJgAgIrLMOxqOKggmdgAgIrLMOxqOKggmxgAgIrLMOxqOKggnFgAgIrLMOxqOKggnZgAgIrLMOxqOKggntgAgIrLMOxqOKggoBgAgIrLMOxqOKggoVgAgIrLMOxqOKggopgAgIrLMOxqOwgQooABECAAMQEAAYABpP9AwAFPqqqID+/F5n/+WhfLQvloX/LQv/1lfzK/mV/u7Ao4qCCj2ACAissw7Go4qCClGACAissw7Go4qCCmWACAissw7Go4qCCnmACAissw7Go4qCCo2ACAissw7Go4qCCqGACAissw7Go4qCCrWACAissw7Go4qCCsmACAissw7Go4qCCt2ACAissw7Go4qCCvGACAissw7Go7CBCvAAEQIAAxAQABgAGk/0DAAU+qqogP78Xmf/5aF8tC+Whf8tC//WV/Mr+ZX+7sCjioILBYAICKyzDsajioILGYAICKyzDsajioILLYAICKyzDsajioILQYAICKyzDsajioILVYAICKyzDsajioILaYAICKyzDsajioILfYAICKyzDsajioILkYAICKyzDsajioILpYAICKyzDsaglqGKggu5AAgIrLMOxpuBB3WihADN/mAcU7trkbuPs4EAt4r3gQHxggJn8IEQ"

    private static func silentWAVDataURL() -> String {
        let sampleRate: UInt32 = 8000
        let samples = UInt32(sampleRate / 2)
        let dataSize = samples * 2
        var bytes = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) }
        }
        bytes.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + dataSize))
        bytes.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(sampleRate)
        append(sampleRate * 2)
        append(UInt16(2))
        append(UInt16(16))
        bytes.append(contentsOf: Array("data".utf8))
        append(dataSize)
        bytes.append(Data(count: Int(dataSize)))
        return "data:audio/wav;base64," + bytes.base64EncodedString()
    }

    private static func helperProcessCount() -> Int {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-f", "Texo Helper"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try? process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").count
    }
}
