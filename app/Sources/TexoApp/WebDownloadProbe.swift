import AppKit
import TexoCore
import Foundation
import Network
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=download app/.build/debug/Context
/// ```
///
///
///
///
///
enum WebDownloadProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let escape = WebDownloads.sanitize("../../etc/passwd")
        let root = URL(fileURLWithPath: "/tmp/probe-dl")
        check(
            !escape.contains("/")
                && root.appendingPathComponent(escape).standardizedFileURL.path
                .hasPrefix(root.path + "/"),
            "建议名里的路径分隔符换掉了 —— 文件跑不出下载目录", escape
        )
        check(
            !WebDownloads.sanitize(".hidden").hasPrefix("."),
            "前导点去掉了 —— 不然造出来的是一个访达里看不见的文件",
            WebDownloads.sanitize(".hidden")
        )
        check(
            WebDownloads.sanitize("   ") == "下载文件",
            "什么都没建议时有个兜底名字", WebDownloads.sanitize("   ")
        )
        let long = WebDownloads.sanitize(String(repeating: "长", count: 400) + ".zip")
        check(
            long.utf8.count <= 255 && long.hasSuffix(".zip"),
            "名字太长时截主干、留扩展名",
            "\(long.utf8.count) 字节，结尾 \(long.suffix(4))"
        )

        guard let server = DownloadServer() else {
            check(false, "起得来那个探针 HTTP 服务")
            return false
        }
        defer { server.stop() }

        let directory = ProbeSupport.probeScratch("web-download")
        try? FileManager.default.removeItem(at: directory)
        let downloads = WebDownloads(directory: directory)

        let pane = WebPane(sessionID: "probe-download", url: WebAddress.blank, downloads: downloads)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = pane.chromiumView
        window.makeKeyAndOrderFront(nil)

        //
        var loading: [Bool] = []
        pane.onLoadingChanged = { loading.append($0) }

        wait(until: { server.port != 0 }, seconds: 5)
        guard server.port != 0 else {
            check(false, "探针服务拿到了端口")
            return false
        }


        loading.removeAll()
        pane.load(server.base + "blob.bin")
        wait(until: { downloads.items.first?.state == .finished }, seconds: 20)

        guard let first = downloads.items.first else {
            check(false, "点了一个显示不了的地址之后，清单里有了一条")
            return false
        }
        check(
            first.state == .finished, "第一个下载跑完了",
            "state=\(first.state) 清单 \(downloads.items.count) 条"
        )
        check(
            first.filename == "探针下载.bin",
            "文件名用的是 Content-Disposition 里那个，不是 URL 末段",
            first.filename
        )
        let landed = directory.appendingPathComponent("探针下载.bin")
        check(
            FileManager.default.fileExists(atPath: landed.path),
            "文件真的落在磁盘上了", landed.path
        )
        check(
            (try? Data(contentsOf: landed)) == DownloadServer.blob,
            "落下来的字节和服务器发的一模一样"
        )
        check(first.destination == landed, "清单记的落点就是磁盘上那一个", "\(first.destination?.path ?? "nil")")

        check(
            pane.failure == nil, "下载不会在页面上留一条失败横幅",
            pane.failure ?? ""
        )
        wait(until: { loading.last == false }, seconds: 5)
        check(
            loading.first == true && loading.last == false && !pane.isLoading,
            "转成下载之后，加载状态起了又落 —— 不是一直转着圈",
            "\(loading)"
        )


        pane.load(server.base + "blob.bin")
        wait(until: { downloads.items.count == 2 && downloads.items.first?.state == .finished },
             seconds: 20)
        let second = directory.appendingPathComponent("探针下载 2.bin")
        check(
            FileManager.default.fileExists(atPath: second.path),
            "同名再下一次，排到了「名字 2」而不是把第一个盖掉", second.path
        )
        check(
            FileManager.default.fileExists(atPath: landed.path),
            "第一个文件还在原处"
        )
        check(
            downloads.items.first?.filename == "探针下载 2.bin",
            "清单上写的也是改过号的那个名字 —— 人接下来要按这个名字去找它",
            downloads.items.first?.filename ?? "nil"
        )


        loading.removeAll()
        pane.load(server.base + "page.html")
        wait(until: { loading.first == true && loading.last == false }, seconds: 20)
        check(
            pane.currentURL.hasSuffix("page.html") && pane.failure == nil,
            "那一页打开了", "url=\(pane.currentURL) failure=\(pane.failure ?? "无")"
        )
        let before = downloads.items.count
        pane.chromiumView?.evaluateJavaScript("document.getElementById('named').click()")
        wait(
            until: { downloads.items.count > before && downloads.items.first?.state == .finished },
            seconds: 20
        )
        let renamed = directory.appendingPathComponent("页面改的名字.txt")
        check(
            FileManager.default.fileExists(atPath: renamed.path),
            "带 download 属性的链接也下得下来 —— 这条路上根本没有「显示不了」可言",
            "清单 \(downloads.items.count) 条，最新 \(downloads.items.first.map { "\($0.filename) \($0.state)" } ?? "无")"
        )
        check(
            (try? String(contentsOf: renamed, encoding: .utf8)) == DownloadServer.text,
            "内容对得上"
        )
        check(
            pane.currentURL.hasSuffix("page.html"),
            "下载没有把当前这一页顶走", pane.currentURL
        )


        let beforeCancel = downloads.items.count
        pane.load(server.base + "slow.bin")
        wait(
            until: { downloads.items.count > beforeCancel && downloads.items.first?.destination != nil },
            seconds: 20
        )
        guard let slow = downloads.items.first, slow.destination != nil else {
            check(false, "慢下载起来了", "清单 \(downloads.items.count) 条")
            return ok
        }
        check(slow.state == .running, "取消之前它在跑", "\(slow.state)")
        check(
            !pane.isRestorable,
            "还有东西在下的时候，这只 tab 不参与闲置回收",
            "loading=\(pane.isLoading) url=\(pane.currentURL)"
        )
        downloads.cancel(slow.id)
        check(
            downloads.items.first?.state == .cancelled,
            "按下取消当场就改了状态 —— 不等 WebKit 回调，不然按钮看着像没反应",
            "\(downloads.items.first?.state ?? .running)"
        )
        wait(until: { !downloads.hasRunning }, seconds: 10)
        check(
            downloads.items.first?.state == .cancelled,
            "WebKit 的取消回调回来之后，它仍然是「已取消」而不是「失败」",
            "\(downloads.items.first?.state ?? .running)"
        )
        check(!downloads.hasRunning, "没有下载还挂在跑着")
        check(pane.isRestorable, "下载结束之后这只 tab 又可以被回收了")


        let runningBefore = downloads.runningCount
        downloads.clearFinished()
        check(
            downloads.items.count == runningBefore,
            "清空之后只剩还在跑的那些", "\(downloads.items.count) 条"
        )
        check(
            FileManager.default.fileExists(atPath: landed.path),
            "清空清单不会把已经下好的文件删掉 —— 那些字节是用户要的东西"
        )

        try? FileManager.default.removeItem(at: directory)
        return ok
    }

    @MainActor
    private static func wait(until done: () -> Bool, seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !done() {
            _ = autoreleasepool {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
        }
    }
}


///
/// |---|---|
private final class DownloadServer: @unchecked Sendable {
    static let blob: Data = {
        var bytes = [UInt8]()
        bytes.reserveCapacity(64 * 1024)
        for i in 0 ..< (64 * 1024) {
            bytes.append(UInt8((i &* 31 &+ 7) % 251))
        }
        return Data(bytes)
    }()
    static let text = "带 download 属性的链接下下来的内容\n"

    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.usetexo.app.probe.downloadserver")
    private let lock = NSLock()
    private var _port: UInt16 = 0

    var port: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return _port
    }

    var base: String { "http://127.0.0.1:\(port)/" }

    init?() {
        guard let listener = try? NWListener(using: .tcp, on: .any) else { return nil }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state, let port = listener.port else { return }
            lock.lock()
            _port = port.rawValue
            lock.unlock()
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: queue)
            serve(connection, received: Data())
        }
        listener.start(queue: queue)
    }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection, received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) {
            [weak self] chunk, _, isComplete, error in
            guard let self else { return }
            var buffer = received
            if let chunk { buffer.append(chunk) }
            guard let text = String(data: buffer, encoding: .utf8) else {
                connection.cancel()
                return
            }
            guard text.contains("\r\n\r\n") else {
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    serve(connection, received: buffer)
                }
                return
            }
            respond(to: text, on: connection)
        }
    }

    private func respond(to request: String, on connection: NWConnection) {
        let requestLine: Substring = request.split(separator: "\r\n").first ?? ""
        let words: [Substring] = requestLine.split(separator: " ")
        let path: String = words.count > 1 ? String(words[1]) : "/"

        switch path {
        case "/blob.bin":
            send(
                head: [
                    "Content-Type: application/octet-stream",
                    "Content-Disposition: attachment; filename=\"探针下载.bin\"",
                ],
                body: Self.blob, on: connection
            )
        case "/text.txt":
            send(head: ["Content-Type: text/plain; charset=utf-8"],
                 body: Data(Self.text.utf8), on: connection)
        case "/page.html":
            let html = """
            <!doctype html><meta charset=utf-8><title>下载探针页</title>
            <a id="plain" href="/blob.bin">显示不了的东西</a>
            <a id="named" href="/text.txt" download="页面改的名字.txt">页面自己改名的下载</a>
            """
            send(head: ["Content-Type: text/html; charset=utf-8"],
                 body: Data(html.utf8), on: connection)
        case "/slow.bin":
            sendSlowly(on: connection)
        default:
            send(head: ["Content-Type: text/plain"], body: Data("no".utf8), on: connection)
        }
    }

    private func send(head extra: [String], body: Data, on connection: NWConnection) {
        var head = "HTTP/1.1 200 OK\r\n"
        for line in extra { head += line + "\r\n" }
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        connection.send(
            content: Data(head.utf8) + body,
            completion: .contentProcessed { _ in connection.cancel() }
        )
    }

    ///
    private func sendSlowly(on connection: NWConnection) {
        let chunk = Data(repeating: 0x41, count: 64 * 1024)
        let total = 8 * 1024 * 1024
        var head = "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: application/octet-stream\r\n"
        head += "Content-Disposition: attachment; filename=\"慢的.bin\"\r\n"
        head += "Content-Length: \(total)\r\n"
        head += "Connection: close\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] _ in
            self?.trickle(chunk, remaining: total, on: connection)
        })
    }

    private func trickle(_ chunk: Data, remaining: Int, on connection: NWConnection) {
        guard remaining > 0 else {
            connection.cancel()
            return
        }
        let piece = chunk.prefix(min(chunk.count, remaining))
        connection.send(content: piece, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            queue.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                self?.trickle(chunk, remaining: remaining - piece.count, on: connection)
            }
        })
    }
}


extension WebDownloadProbe {
    ///
    /// ```sh
    /// TEXO_PROBE=dlshot app/.build/debug/Context
    /// ```
    ///
    ///
    @MainActor
    static func shot() -> Bool {
        let full = WebDownloads(directory: ProbeSupport.probeScratch("web-download-shot"))
        full.seedForShot([
            WebDownloads.Item(
                id: UUID(), sessionID: "shot", filename: "Xcode_16.4_Release_Candidate.xip",
                source: "https://developer.apple.com/", destination: nil,
                state: .running, received: 3_400_000_000, total: 7_900_000_000
            ),
            WebDownloads.Item(
                id: UUID(), sessionID: "shot", filename: "没有 Content-Length 的那种.tar.gz",
                source: "https://example.com/", destination: nil,
                state: .running, received: 812_000, total: -1
            ),
            WebDownloads.Item(
                id: UUID(), sessionID: "shot", filename: "2026 上半年复盘 · 终版 2.pdf",
                source: "https://example.com/", destination: nil,
                state: .finished, received: 2_300_000, total: 2_300_000
            ),
            WebDownloads.Item(
                id: UUID(), sessionID: "shot", filename: "半路断了的东西.dmg",
                source: "https://example.com/", destination: nil,
                state: .failed("网络连接已中断"), received: 12_000, total: 900_000
            ),
            WebDownloads.Item(
                id: UUID(), sessionID: "shot", filename: "自己按掉的.zip",
                source: "https://example.com/", destination: nil,
                state: .cancelled, received: 4000, total: 500_000
            ),
        ])

        let blank = WebDownloads(directory: ProbeSupport.probeScratch("web-download-shot"))

        let base = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-downloads.png"
        let emptyPath = (base as NSString).deletingPathExtension + "-empty."
            + ((base as NSString).pathExtension.isEmpty ? "png" : (base as NSString).pathExtension)

        return draw(full, at: base, height: 460) && draw(blank, at: emptyPath, height: 200)
    }

    ///
    @MainActor
    private static func draw(_ downloads: WebDownloads, at path: String, height: CGFloat) -> Bool {
        let size = NSSize(width: 380, height: height)
        let pane = WebPane(sessionID: "shot", url: WebAddress.blank, downloads: downloads)
        let hosting = NSHostingView(
            rootView: ZStack {
                AppTheme.canvas
                VStack(spacing: 0) {
                    WebDownloadsControl(downloads: downloads, source: WebPaneView(pane: pane, isFocused: false))
                    WebDownloadsList(downloads: downloads)
                    Spacer(minLength: 0)
                }
            }
            .frame(width: size.width, height: size.height)
            .preferredColorScheme(.dark)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.4)

        let rep: NSBitmapImageRep?
        if let shot = UIGallery.grab(window) {
            let scale = CGFloat(shot.width) / hosting.bounds.width
            let h = (hosting.bounds.height * scale).rounded()
            let rect = CGRect(x: 0, y: CGFloat(shot.height) - h, width: CGFloat(shot.width), height: h)
            rep = shot.cropping(to: rect).map { NSBitmapImageRep(cgImage: $0) }
        } else {
            rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds)
            if let rep { hosting.cacheDisplay(in: hosting.bounds, to: rep) }
        }
        guard let png = rep?.representation(using: .png, properties: [:]) else {
            print("✗ 编不出 PNG")
            return false
        }
        try? png.write(to: URL(fileURLWithPath: path))
        print("✓ 画在 \(path)")
        return true
    }
}
