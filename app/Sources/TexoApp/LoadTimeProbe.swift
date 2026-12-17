import AppKit
import CEFBridge
import TexoCore
import Foundation
import Network
import SwiftUI

///
/// ```sh
/// TEXO_WEB_ENGINE=webkit TEXO_PROBE=loadtime app/.build/debug/Context
/// TEXO_CHROMIUM_FRAMEWORKS=<bundle>/Contents/Frameworks TEXO_PROBE=loadtime app/.build/debug/Context
/// TEXO_PROBE_URLS=a,b,c  TEXO_PROBE_ROUNDS=4  TEXO_PROBE_OUT=/tmp/loadtime-webkit.json
/// ```
///
///
enum LoadTimeProbe {
    static let defaultURLs = [
        "https://www.bilibili.com/",
        "https://www.bilibili.com/video/BV13s4k63Ew8/",
        "https://github.com/",
        "https://www.zhihu.com/",
        "https://example.org/",
        "https://www.youtube.com/",
        "https://www.baidu.com/",
        "https://news.ycombinator.com/",
    ]

    struct Sample: Codable {
        var engine: String
        var url: String
        var round: Int
        var wallMs: Double
        var timing: [String: Double]
        var protocolName: String
        var visibility: String
        var finalURL: String
        var title: String
        var loadingStartedMs: Double
        var slow: [Resource]
        var resources: [Resource]
    }

    struct Resource: Codable {
        var name: String
        var start: Double
        var end: Double
        var proto: String = ""
        var size: Double = 0
    }

    private static let timingScript = """
    (function () {
      var nav = performance.getEntriesByType('navigation')[0];
      if (!nav) return null;
      var out = {
        redirect: nav.redirectEnd - nav.redirectStart,
        dns: nav.domainLookupEnd - nav.domainLookupStart,
        connect: nav.connectEnd - nav.connectStart,
        tls: nav.secureConnectionStart > 0 ? nav.connectEnd - nav.secureConnectionStart : 0,
        ttfb: nav.responseStart - nav.requestStart,
        response: nav.responseEnd - nav.responseStart,
        responseEnd: nav.responseEnd,
        domInteractive: nav.domInteractive,
        dcl: nav.domContentLoadedEventEnd,
        load: nav.loadEventEnd,
        transfer: nav.transferSize || 0,
        resources: performance.getEntriesByType('resource').length
      };
      var paints = performance.getEntriesByType('paint');
      for (var i = 0; i < paints.length; i++) {
        out[paints[i].name === 'first-contentful-paint' ? 'fcp' : 'fp'] = paints[i].startTime;
      }
      var slow = performance.getEntriesByType('resource').map(function (r) {
        return { name: r.name.slice(0, 100), start: r.startTime, end: r.responseEnd };
      }).sort(function (x, y) { return y.end - x.end; }).slice(0, 5);
      var all = performance.getEntriesByType('resource').slice(0, 400).map(function (r) {
        return { name: r.name.slice(0, 120), start: r.startTime, end: r.responseEnd,
                 proto: r.nextHopProtocol || '', size: r.transferSize || 0 };
      });
      return {
        timing: out,
        slow: slow,
        all: all,
        protocol: nav.nextHopProtocol || '',
        visibility: document.visibilityState,
        url: location.href,
        title: document.title
      };
    })()
    """

    @MainActor
    static func run() -> Bool {
        let env = ProcessInfo.processInfo.environment
        let urls = env["TEXO_PROBE_URLS"].map {
            $0.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        } ?? defaultURLs
        let rounds = max(1, Int(env["TEXO_PROBE_ROUNDS"] ?? "") ?? 3)
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("texo-loadtime-\(getpid())")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        if env["TEXO_WEB_ENGINE"]?.lowercased() != "webkit" {
            WebEngine.bootstrap(rootCache: scratch.appendingPathComponent("chromium").path)
        }
        let engine = WebEngine.current
        let engineName = engine == .chromium ? "chromium" : "webkit"
        print("内核：\(engine == .chromium ? "Chromium \(CTXChromium.chromiumVersion())" : "WebKit")  轮数：\(rounds)  页面：\(urls.count)")

        let profileID = UUID()
        let profile = profileID.uuidString.lowercased()
        let vault = WebFormProbe.freshVault()
        let downloads = WebDownloads(directory: scratch.appendingPathComponent("downloads"))

        let window = NSWindow(
            contentRect: NSRect(x: 60, y: 60, width: 1200, height: 800),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.level = .floating
        window.isOpaque = false
        window.backgroundColor = .clear
        window.alphaValue = 0.001
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        print("窗口 occlusion=\(window.occlusionState.contains(.visible) ? "visible" : "occluded")")

        var samples: [Sample] = []
        print(String(format: "%-4@ %8@ %6@ %6@ %6@ %6@ %6@ %6@ %8@ %8@ %6@ %-6@ %@",
                     "轮", "墙钟", "起步", "dns", "建连", "tls", "首字节", "下载", "DCL", "load", "FCP", "协议", "visibility"))
        for (index, url) in urls.enumerated() {
            print("── \(url)")
            var pane: WebPane?
            for round in 1...rounds {
                var loadedAt: Date?
                var startedAt: Date?
                let t0 = Date()
                let onLoading: (Bool) -> Void = { loading in
                    if loading {
                        if startedAt == nil { startedAt = Date() }
                    } else if startedAt != nil, loadedAt == nil {
                        loadedAt = Date()
                    }
                }
                let current: WebPane
                if let existing = pane {
                    current = existing
                    current.onLoadingChanged = onLoading
                    current.load(url)
                } else {
                    current = WebPane(
                        sessionID: "loadtime-\(index)", url: url, profile: profile,
                        credentials: vault, downloads: downloads
                    )
                    current.onLoadingChanged = onLoading
                    let host = NSHostingView(rootView: WebPaneView(pane: current))
                    host.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
                    window.contentView = host
                    host.layoutSubtreeIfNeeded()
                    current.start()
                    pane = current
                }
                wait(seconds: 45) { loadedAt != nil }
                let wall = loadedAt.map { $0.timeIntervalSince(t0) * 1000 } ?? -1
                let started = startedAt.map { $0.timeIntervalSince(t0) * 1000 } ?? -1

                var sample = Sample(
                    engine: engineName, url: url, round: round, wallMs: wall, timing: [:],
                    protocolName: "", visibility: "", finalURL: "", title: "",
                    loadingStartedMs: started, slow: [], resources: []
                )
                let deadline = Date().addingTimeInterval(30)
                while Date() < deadline {
                    if let reply = eval(current, timingScript) as? [String: Any],
                       let timing = reply["timing"] as? [String: Any]
                    {
                        var parsed: [String: Double] = [:]
                        for (key, value) in timing {
                            if let number = value as? NSNumber { parsed[key] = number.doubleValue }
                        }
                        sample.timing = parsed
                        sample.protocolName = reply["protocol"] as? String ?? ""
                        sample.visibility = reply["visibility"] as? String ?? ""
                        sample.finalURL = reply["url"] as? String ?? ""
                        sample.title = reply["title"] as? String ?? ""
                        sample.slow = ((reply["slow"] as? [[String: Any]]) ?? []).map {
                            Resource(
                                name: $0["name"] as? String ?? "",
                                start: ($0["start"] as? NSNumber)?.doubleValue ?? 0,
                                end: ($0["end"] as? NSNumber)?.doubleValue ?? 0
                            )
                        }
                        if round == 1 {
                            sample.resources = ((reply["all"] as? [[String: Any]]) ?? []).map {
                                Resource(
                                    name: $0["name"] as? String ?? "",
                                    start: ($0["start"] as? NSNumber)?.doubleValue ?? 0,
                                    end: ($0["end"] as? NSNumber)?.doubleValue ?? 0,
                                    proto: $0["proto"] as? String ?? "",
                                    size: ($0["size"] as? NSNumber)?.doubleValue ?? 0
                                )
                            }
                        }
                        if (parsed["load"] ?? 0) > 0 { break }
                    }
                    wait(seconds: 0.3) { false }
                }
                samples.append(sample)
                func ms(_ key: String) -> String {
                    guard let value = sample.timing[key] else { return "-" }
                    return String(format: "%.0f", value)
                }
                print(String(format: "%-4d %8.0f %6.0f %6@ %6@ %6@ %6@ %6@ %8@ %8@ %6@ %-6@ %@",
                             round, wall, started, ms("dns"), ms("connect"), ms("tls"), ms("ttfb"), ms("response"),
                             ms("dcl"), ms("load"), ms("fcp"), sample.protocolName, sample.visibility))
                if let last = sample.slow.first {
                    print(String(format: "       尾巴：%.0f ms 完成  %@", last.end, last.name))
                }
                if index == 0, round == 1 {
                    print("窗口 occlusion（首页加载后）=\(window.occlusionState.contains(.visible) ? "visible" : "occluded")")
                }
                wait(seconds: 1) { false }
            }
            window.contentView = nil
            pane = nil
        }

        if let out = env["TEXO_PROBE_OUT"] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(samples) {
                try? data.write(to: URL(fileURLWithPath: out))
                print("写到 \(out)")
            }
        }

        return !samples.isEmpty
    }

    @MainActor
    private static func eval(_ pane: WebPane, _ script: String) -> Any? {
        var out: Any?
        var done = false
        guard let view = pane.chromiumView, view.hasBrowser else { return nil }
        view.evaluateJavaScript(script) { result, _ in
            out = result
            done = true
        }
        wait(seconds: 10) { done }
        return out
    }

    @MainActor
    private static func wait(seconds: TimeInterval, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !done() {
            while let event = NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }
}
