import AppKit
import CEFBridge
import TexoCore
import SwiftUI

/// Exercises the real windowed CEF child view, rather than an offscreen texture.
enum NativeCEFProbe {
    @MainActor static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("cef-native")
        defer { ProbeSupport.releaseProbeRoot(root) }
        guard ProbeSupport.prepareBrowserProbeHost() else { return false }
        let tally = ChromiumProbe.Tally()
        func check(_ value: Bool, _ label: String, _ detail: String = "") { tally.check(value, label, detail) }
        WebEngine.bootstrap(rootCache: root.appendingPathComponent("chromium").path)
        check(WebEngine.current == .chromium, "原生 CEF 初始化")
        guard WebEngine.current == .chromium,
              let base = ProcessInfo.processInfo.environment["TEXO_PROBE_CEF_MEDIA_URL"] else { return false }
        print("  Chromium \(CTXChromium.chromiumVersion())")
        let page = root.appendingPathComponent("native.html")
        try? """
        <!doctype html><meta charset="utf-8"><title>Native CEF</title>
        <style>html,body{margin:0;background:#123456;color:white;font:20px system-ui}body{height:2000px}
        #link,#edit,#click{position:absolute;left:20px;width:280px;height:40px}#link{top:30px}#edit{top:90px}#click{top:150px}
        video{position:absolute;left:350px;top:30px}</style>
        <a id="link" href="#native">Native hand cursor</a><input id="edit">
        <button id="click" onclick="this.textContent='clicked'">Click</button>
        <video id="video" src="\(base)/av.mp4" autoplay muted loop width="320"></video>
        """.write(to: page, atomically: true, encoding: .utf8)
        let downloads = WebDownloads(directory: root.appendingPathComponent("downloads"))
        let pane = WebPane(sessionID: "cef-native", url: page.absoluteString,
            credentials: WebFormProbe.freshVault(), downloads: downloads, engine: .chromium)
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 600),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: WebPaneView(pane: pane))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        window.contentView = host
        window.acceptsMouseMovedEvents = true
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        pane.start()
        defer { pane.chromiumView?.closeBrowser(); window.orderOut(nil); window.contentView = nil }
        guard let view = pane.chromiumView else { check(false, "原生 CEF view 存在"); return false }
        check(ProbeSupport.waitFor(timeout: 20) { view.hasBrowser && view.title == "Native CEF" }, "分栏打开真实页面")
        guard view.hasBrowser else { return false }
        func eval(_ expression: String) -> Any? {
            var done = false; var value: Any?
            view.evaluateJavaScript(expression) { result, _ in value = result; done = true }
            _ = ProbeSupport.waitFor(timeout: 10) { done }
            return value
        }
        func cdp(_ method: String, _ params: [String: Any] = [:]) -> [AnyHashable: Any]? {
            var done = false; var value: [AnyHashable: Any]?
            view.executeDevToolsMethod(method, params: params) { result, _ in value = result; done = true }
            _ = ProbeSupport.waitFor(timeout: 10) { done }
            return value
        }
        check(!view.subviews.isEmpty && view.subviews.first?.window === window, "Chromium 原生 NSView 位于 texo 分栏内")
        let scale = eval("devicePixelRatio") as? Double ?? 0
        check(scale == window.backingScaleFactor, "原生栅格倍率跟随窗口屏幕", "dpr=\(scale), screen=\(window.backingScaleFactor)")
        if let capture = cdp("Page.captureScreenshot", ["format": "png", "captureBeyondViewport": false]),
           let encoded = capture["data"] as? String, let bytes = Data(base64Encoded: encoded),
           let bitmap = NSBitmapImageRep(data: bytes), let cssWidth = eval("innerWidth") as? Double {
            check(abs(Double(bitmap.pixelsWide) - cssWidth * scale) <= 2, "实际页面像素覆盖 Retina 视口", "pixels=\(bitmap.pixelsWide), css=\(cssWidth)")
            if let output = ProcessInfo.processInfo.environment["TEXO_PROBE_CEF_OUTPUT"] {
                try? bytes.write(to: URL(fileURLWithPath: output).appendingPathComponent("native-cef.png"))
            }
        } else { check(false, "捕获原生 CEF 页面像素") }
        check((eval("typeof require+'|'+typeof process") as? String) == "undefined|undefined", "网页没有 Node API")
        check(ProbeSupport.waitFor(timeout: 10) {
            (eval("video.getVideoPlaybackQuality().totalVideoFrames") as? Int ?? 0) > 5
        }, "原生分栏实际解码播放 H.264/AAC 视频")
        let aac = eval("""
        (async()=>{let c=new OfflineAudioContext(1,48000,48000);
        let b=await c.decodeAudioData(await(await fetch('\(base)/audio.m4a')).arrayBuffer());
        return b.duration>.9 && b.getChannelData(0).some(x=>Math.abs(x)>.01)})()
        """) as? Bool
        check(aac == true, "AAC 解码得到非静音 PCM")
        let mse = eval("""
        (async()=>{video.pause();video.loop=false;let m=new MediaSource();video.src=URL.createObjectURL(m);
        await new Promise(r=>m.addEventListener('sourceopen',r,{once:true}));
        let b=m.addSourceBuffer('video/mp4; codecs="avc1.42c01e,mp4a.40.2"');
        let data=await(await fetch('\(base)/av.mp4')).arrayBuffer();
        let done=new Promise((r,j)=>{b.onupdateend=r;b.onerror=j});b.appendBuffer(data);await done;m.endOfStream();await video.play();return true})()
        """) as? Bool
        check(mse == true && ProbeSupport.waitFor(timeout: 8) {
            (eval("video.currentTime") as? Double ?? 0) > 0.4
                && (eval("video.getVideoPlaybackQuality().totalVideoFrames") as? Int ?? 0) > 5
        }, "MSE 分段 MP4 实际解码播放")

        // Deliver Cocoa events to Chromium's own hit-tested child view.
        func mouse(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) {
            let local = NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y)
            let point = view.convert(local, to: nil)
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
                let target = view.hitTest(view.convert(local, to: view.superview)) else { return }
            switch type {
            case .mouseMoved: target.mouseMoved(with: event)
            case .leftMouseDown: target.mouseDown(with: event)
            case .leftMouseUp: target.mouseUp(with: event)
            default: break
            }
        }
        // An offscreen window must not change the user's global OS cursor.
        // Observe the real NSCursor supplied by CEF, leaving default handling intact.
        _ = cdp("Input.dispatchMouseEvent", ["type": "mouseMoved", "x": 80, "y": 45])
        check(ProbeSupport.waitFor(timeout: 5) { view.nativeCursorForProbe?.image.tiffRepresentation == NSCursor.pointingHand.image.tiffRepresentation }, "链接悬停产生 Chromium 原生手型")
        mouse(.leftMouseDown, x: 80, y: 170)
        mouse(.leftMouseUp, x: 80, y: 170)
        check(ProbeSupport.waitFor(timeout: 5) { (eval("document.querySelector('#click').textContent") as? String) == "clicked" }, "原生鼠标点击到达网页")
        mouse(.leftMouseDown, x: 80, y: 110)
        mouse(.leftMouseUp, x: 80, y: 110)
        view.focus() // Production pane/tab focus must preserve the native input responder.
        ProbeSupport.settle(0.1)
        print("  Native input responder: \(String(describing: window.firstResponder))")
        if let input = window.firstResponder as? any NSTextInputClient {
            input.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            check(ProbeSupport.waitFor(timeout: 5) { (eval("document.querySelector('#edit').value") as? String) == "zhong" }, "Chromium 原生输入法显示组合文本", "value=\(String(describing: eval("document.querySelector('#edit').value")))")
            input.insertText("中文🙂", replacementRange: NSRange(location: NSNotFound, length: 0))
            check(ProbeSupport.waitFor(timeout: 5) { (eval("document.querySelector('#edit').value") as? String) == "中文🙂" }, "Chromium 原生输入法提交中文与 Emoji", "value=\(String(describing: eval("document.querySelector('#edit').value")))")
        } else { check(false, "Chromium 原生输入法响应者存在", "\(String(describing: window.firstResponder))") }
        let oldWidth = eval("innerWidth") as? Double ?? 0
        window.setContentSize(NSSize(width: 720, height: 520))
        host.layoutSubtreeIfNeeded()
        check(ProbeSupport.waitFor(timeout: 5) { (eval("innerWidth") as? Double ?? oldWidth) < oldWidth }, "分栏尺寸改变后原生页面跟随")
        _ = cdp("Input.dispatchMouseEvent", ["type": "mouseWheel", "x": 600, "y": 300, "deltaX": 0, "deltaY": 250])
        check(ProbeSupport.waitFor(timeout: 5) { (eval("scrollY") as? Double ?? 0) > 0 }, "网页滚动正常")
        _ = eval("(()=>{let a=document.createElement('a');a.href=URL.createObjectURL(new Blob(['native-cef-download']));a.download='native.txt';a.click();return true})()")
        let destination = downloads.directory.appendingPathComponent("native.txt")
        check(ProbeSupport.waitFor(timeout: 10) { (try? String(contentsOf: destination, encoding: .utf8)) == "native-cef-download" }, "原生 CEF 下载写入指定位置")
        view.closeBrowser()
        window.orderOut(nil)
        ChromiumProbe.runForms(tally)
        ChromiumProbe.runBasicAuth(tally)
        sharedVault(tally)
        return tally.ok
    }

    @MainActor static func sharedVault(_ tally: ChromiumProbe.Tally, chromiumEngine: WebEngine = .chromium) {
        let sample = "shared-password"
        guard let server = FormLoginServer(user: "fixture", password: sample, spa: false) else {
            tally.check(false, "密码共用测试服务启动"); return
        }
        defer { server.stop() }
        guard ProbeSupport.waitFor(timeout: 5, { server.port != 0 }) else { tally.check(false, "密码共用服务就绪"); return }
        let vault = WebFormProbe.freshVault()
        let profile = UUID().uuidString.lowercased()
        let site = WebFormSite(profile: profile, scheme: "http", host: "127.0.0.1", port: Int(server.port))
        vault.saveForm(WebCredential(user: "fixture", password: sample), for: site)
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.orderOut(nil); window.contentView = nil }
        for (engine, identity) in [(chromiumEngine, profile), (chromiumEngine, UUID().uuidString.lowercased())] {
            let pane = WebPane(sessionID: "shared-\(engine)-\(identity)", url: server.base,
                profile: identity, credentials: vault, engine: engine)
            let host = NSHostingView(rootView: WebPaneView(pane: pane))
            window.contentView = host; window.makeKeyAndOrderFront(nil); host.layoutSubtreeIfNeeded(); pane.start()
            func value() -> String? {
                var done = false; var result: String?
                let callback: (Any?, Error?) -> Void = { value, _ in result = value as? String; done = true }
                let expression = "document.querySelector('#p')?.value"
                pane.chromiumView?.evaluateJavaScript(expression, completion: callback)
                _ = ProbeSupport.waitFor(timeout: 5) { done }; return result
            }
            if identity == profile {
                tally.check(ProbeSupport.waitFor(timeout: 15) { value() == sample }, "同一身份 \(engine.label) 使用同一份密码保险库")
            } else {
                _ = ProbeSupport.waitFor(timeout: 8) { value() != nil }; ProbeSupport.settle(0.5)
                tally.check(value() == "", "另一身份不自动填入共用密码")
            }
            pane.chromiumView?.closeBrowser(); window.contentView = nil
        }
    }
}
