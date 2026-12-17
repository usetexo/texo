import AppKit
import CEFBridge
import TexoCore
import SwiftUI

enum AgentVisualizationProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ value: Bool) {
            print("\(value ? "✓" : "✗") \(name)")
            ok = ok && value
        }
        func reference(_ path: String) -> String {
            let data = try! JSONSerialization.data(withJSONObject: ["path": path, "mode": "wide"])
            return "\u{e200}visualize\u{e202}\(String(decoding: data, as: UTF8.self))\u{e201}"
        }
        func previews(_ text: String) -> Int {
            AgentMarkdown.parse(text).filter { if case .visualization = $0 { true } else { false } }.count
        }
        let sample = reference("/tmp/预览.html")
        check("独占一行的引用从相邻正文中分出预览", previews("前文\n\(sample)\n后文") == 1)
        check("多份预览分别渲染", previews(sample + "\n" + sample) == 2)
        for text in ["```html\n\(sample)\n```", "~~~\n\(sample)\n~~~",
                     "````\n```\n\(sample)\n```\n````", "`\(sample)`",
                     "    \(sample)", String(sample.dropLast())] {
            check("代码或流式半截不执行（\(text.prefix(12))）", previews(text) == 0)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-visualize-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("预览.html")
        func fixture(_ version: String) -> String {
            """
            <div class="viz-carousel"><section data-variant="方案一">
            <button id="tap" onclick="document.getElementById('result').textContent='clicked'">点我</button>
            <output id="result">before</output></section><section data-variant="方案二">第二套方案</section></div>
            <script>
            document.body.dataset.version='\(version)';
            window.addEventListener('message', event => {
              if (event.source !== parent || event.data !== 'probe-preview') return;
              let isolated = false;
              try { void parent.document.body; } catch (e) { isolated = e.name === 'SecurityError'; }
              const output = document.getElementById('result');
              const before = output.textContent;
              document.getElementById('tap').click();
              const carousel = document.querySelector('.viz-carousel');
              const panels = carousel.querySelectorAll(':scope > [data-variant]');
              const choices = carousel.querySelectorAll(':scope > nav > button');
              function selected(index) {
                return choices.length === 2 && panels.length === 2 &&
                  carousel.dataset.activeVariant === panels[index].dataset.variant &&
                  Array.from(choices).every((button, i) =>
                    button.textContent === panels[i].dataset.variant &&
                    button.getAttribute('aria-pressed') === String(i === index) &&
                    panels[i].hidden === (i !== index));
              }
              const initial = selected(0);
              choices[1]?.click();
              parent.postMessage({
                version: document.body.dataset.version, isolated, initial, switched: selected(1),
                clicked: before === 'before' && output.textContent === 'clicked'
              }, '*');
            });
            </script>
            """
        }
        try! fixture("v1").write(to: file, atomically: true, encoding: .utf8)
        let host = NSHostingView(rootView: AgentMarkdownView(text: "下面可以切换两种布局、点击任务。\n" + reference(file.path) + "\n预览后的正文。"))
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1000, height: 660),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        func webView(_ view: NSView) -> CTXChromiumView? {
            if let web = view as? CTXChromiumView { return web }
            return view.subviews.lazy.compactMap(webView).first
        }
        check("消息中的本地 HTML 实际创建 Chromium 预览", wait { webView(host) != nil })
        guard let web = webView(host) else { return false }
        // Chromium evaluates in the main frame. Let the sandboxed fixture report
        // its own DOM state without granting same-origin access or a native bridge.
        let inspect = """
        (() => {
          const frame = document.querySelector('iframe[srcdoc]');
          if (!frame || document.readyState !== 'complete') return null;
          return new Promise(resolve => {
            function receive(event) {
              if (event.source !== frame.contentWindow) return;
              window.removeEventListener('message', receive);
              resolve({...event.data, isolated: event.data.isolated && event.origin === 'null' &&
                frame.getAttribute('sandbox') === 'allow-scripts'});
            }
            window.addEventListener('message', receive);
            frame.contentWindow.postMessage('probe-preview', '*');
          });
        })()
        """
        func checkPreview(_ version: String, replacing previousURL: String? = nil) {
            var result: [String: Any]?
            var pending = false
            var evaluationError: NSError?
            let loaded = wait {
                if result != nil { return true }
                guard !pending, web.hasBrowser, !web.isLoading,
                      web.currentURL.hasPrefix("data:"), web.currentURL != previousURL else { return false }
                pending = true
                web.evaluateJavaScript(inspect) { value, error in
                    evaluationError = error as NSError?
                    result = value as? [String: Any]
                    pending = false
                }
                return result != nil
            }
            if !loaded {
                let error = evaluationError.map { "\($0.domain) \($0.code)" } ?? "none"
                print("PREVIEW \(version) browser=\(web.hasBrowser) loading=\(web.isLoading) " +
                      "data=\(web.currentURL.hasPrefix("data:")) changed=\(web.currentURL != previousURL) " +
                      "pending=\(pending) error=\(error)")
            }
            check("\(version)：页面完成加载并收到预览回执", loaded)
            check("\(version)：沙箱阻止读取宿主页面", result?["isolated"] as? Bool == true)
            check("\(version)：按钮点击更新内容", result?["clicked"] as? Bool == true)
            check("\(version)：两种方案默认选中第一种", result?["initial"] as? Bool == true)
            check("\(version)：切换到第二种方案", result?["switched"] as? Bool == true)
            check("\(version)：显示当前文件内容", result?["version"] as? String == version)
        }
        checkPreview("v1")
        let firstURL = web.currentURL
        do {
            try fixture("v2").write(to: file, atomically: true, encoding: .utf8)
        } catch {
            print("✗ 无法更新预览文件：\(error.localizedDescription)")
            return false
        }
        guard let refresh = web.superview?.subviews.compactMap({ $0 as? NativeCustomButton })
            .first(where: { $0.accessibilityCustomLabel == "Refresh Preview" && $0.isEnabled }) else {
            print("✗ 找不到可用的预览刷新按钮")
            return false
        }
        refresh.performClick(nil)
        checkPreview("v2", replacing: firstURL)
        if let output = ProcessInfo.processInfo.environment["TEXO_VISUALIZE_PANEL_SHOT"] {
            host.layoutSubtreeIfNeeded()
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: output))
                }
            }
            check("正文与预览卡片间距截图", FileManager.default.fileExists(atPath: output))
        }
        return ok
    }

    @MainActor
    private static func wait(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }
}
