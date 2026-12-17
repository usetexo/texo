import AppKit
import TexoCore
import Foundation
import Network

///
/// ```sh
/// TEXO_PROBE=webprofile app/.build/debug/Context
/// ```
///
///
enum WebProfileProbe {
    private static let alice = "A11CE000-0000-4000-8000-000000000001"
    private static let bob = "B0B00000-0000-4000-8000-000000000002"

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        guard let server = LoopbackServer() else {
            print("✗ 起不了本地 HTTP 服务")
            return false
        }
        defer { server.stop() }
        let page = "http://127.0.0.1:\(server.port)/"

        var aliceOne: WebPane? = open(page, profile: alice)
        var aliceTwo: WebPane? = open(page, profile: alice)
        let bobOne = open(page, profile: bob)
        let plain = open(page, profile: nil)
        for pane in [aliceOne!, aliceTwo!, bobOne, plain] { waitForLoad(pane) }

        check(
            WebEngine.chromiumCachePath(profile: alice) == WebEngine.chromiumCachePath(profile: alice),
            "同一份身份的两个 tab 共用同一个数据目录"
        )
        check(
            WebEngine.chromiumCachePath(profile: alice) != WebEngine.chromiumCachePath(profile: bob),
            "两份身份是两个数据目录"
        )
        check(
            WebEngine.chromiumCachePath(profile: nil) == nil,
            "默认身份使用全局默认目录"
        )

        run(js: "localStorage.setItem('texo', 'alice'); document.cookie = 'ctx=alice; path=/';",
            in: aliceOne!)

        reload(aliceTwo!, page)
        let shared = readEventually("localStorage.getItem('texo')", from: aliceTwo!, until: "alice")
        check(
            shared == "alice",
            "同一份身份里，另一个 tab 看得见刚写的 localStorage",
            "读到 \(shared ?? "nil")"
        )
        check(
            read("document.cookie", from: aliceTwo!)?.contains("ctx=alice") == true,
            "同一份身份里，cookie 也是通的",
            "读到 \(read("document.cookie", from: aliceTwo!) ?? "nil")"
        )

        for (pane, name) in [(bobOne, "另一份身份"), (plain, "默认身份")] {
            let storage = read("localStorage.getItem('texo')", from: pane)
            check(
                storage == nil || storage == "<null>",
                "\(name)里读不到别人的 localStorage",
                "读到 \(storage ?? "nil")"
            )
            let cookie = read("document.cookie", from: pane) ?? ""
            check(
                !cookie.contains("ctx=alice"),
                "\(name)里读不到别人的 cookie",
                "读到 \(cookie)"
            )
        }

        run(js: "localStorage.setItem('texo', 'bob');", in: bobOne)
        check(
            read("localStorage.getItem('texo')", from: aliceOne!) == "alice",
            "别人写同一个键，不会盖掉这份身份里的值",
            "读到 \(read("localStorage.getItem('texo')", from: aliceOne!) ?? "nil")"
        )

        //
        close(&aliceOne)
        close(&aliceTwo)

        let purge = Outcome()
        WebPane.forget(profile: alice) { purge.finish($0) }
        let purged = Date().addingTimeInterval(30)
        while Date() < purged, !purge.done {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        check(
            purge.done && purge.error == nil, "清除那份身份的数据没有报错",
            purge.done ? "\(purge.error!.localizedDescription)" : "30 秒内没有回音"
        )

        var fresh: WebPane? = open(page, profile: alice)
        waitForLoad(fresh!)
        let left = read("localStorage.getItem('texo')", from: fresh!)
        check(
            left == nil, "删掉一份身份之后，它那份 localStorage 真的没了",
            "还读得到 \(left ?? "nil")"
        )
        let leftCookie = read("document.cookie", from: fresh!) ?? ""
        check(
            !leftCookie.contains("ctx=alice"), "cookie 也一起清掉了",
            "还读得到 \(leftCookie)"
        )
        close(&fresh)

        return ok
    }


    @MainActor
    private static var windows: [ObjectIdentifier: NSWindow] = [:]

    @MainActor
    private static func open(_ url: String, profile: String?) -> WebPane {
        let pane = WebPane(
            sessionID: "profile-probe-\(profile ?? "default")", url: url, profile: profile
        )
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = pane.chromiumView
        window.makeKeyAndOrderFront(nil)
        windows[ObjectIdentifier(pane)] = window
        pane.start()
        return pane
    }

    @MainActor
    private static func close(_ pane: inout WebPane?) {
        guard let existing = pane else { return }
        let window = windows.removeValue(forKey: ObjectIdentifier(existing))
        existing.chromiumView?.stopLoading()
        window?.contentView = nil
        window?.close()
        pane = nil
        autoreleasepool {
            for _ in 0 ..< 10 {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
        }
    }

    ///
    @MainActor
    private static func reload(_ pane: WebPane, _ url: String) {
        run(js: "window.__ctxStale = 1;", in: pane)
        pane.load(url)
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
            if read("window.__ctxStale ? 'stale' : 'fresh'", from: pane) == "fresh",
               read("document.readyState", from: pane) == "complete"
            { return }
        }
        print("  ! 页面没在 20 秒内重新加载完：\(pane.currentURL)")
    }

    ///
    ///
    @MainActor
    private static func waitForLoad(_ pane: WebPane) {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
            if read("document.readyState", from: pane) == "complete",
               read("location.protocol", from: pane) == "http:"
            { return }
        }
        print("  ! 页面没在 20 秒内加载完：\(pane.currentURL) failure=\(pane.failure ?? "nil")")
    }

    @MainActor
    @discardableResult
    private static func run(js: String, in pane: WebPane) -> String? {
        read(js, from: pane)
    }

    @MainActor
    private static func readEventually(
        _ js: String, from pane: WebPane, until expected: String, timeout: TimeInterval = 10
    ) -> String? {
        var last: String?
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            last = read(js, from: pane)
            if last == expected { return last }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return last
    }

    @MainActor
    private static func read(_ js: String, from pane: WebPane) -> String? {
        var result: String?
        var done = false
        pane.chromiumView?.evaluateJavaScript(js) { value, _ in
            if let value, !(value is NSNull) { result = "\(value)" }
            done = true
        }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, !done {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return result
    }


    ///
    /// ```sh
    /// TEXO_PROBE=webkit-persist TEXO_PROBE_PERSIST=write \
    ///   TEXO_PROBE_PERSIST_PROFILE=<uuid> app/.build/debug/Context
    /// TEXO_PROBE=webkit-persist TEXO_PROBE_PERSIST=read \
    ///   TEXO_PROBE_PERSIST_PROFILE=<uuid> app/.build/debug/Context
    /// ```
    ///
    ///
    ///
    ///
    @MainActor
    static func persist() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }
        func spin(_ seconds: TimeInterval) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
        }

        let env = ProcessInfo.processInfo.environment
        guard let phase = env["TEXO_PROBE_PERSIST"], phase == "write" || phase == "read" else {
            check(false, "要 TEXO_PROBE_PERSIST=write|read")
            return false
        }
        guard let profile = env["TEXO_PROBE_PERSIST_PROFILE"], UUID(uuidString: profile) != nil else {
            check(
                false,
                "要 TEXO_PROBE_PERSIST_PROFILE=<uuid> —— WebKit 的 cookie 罐不在 TEXO_HOME 底下，"
                    + "默认身份就是用户自己那一份，探针不往那儿写"
            )
            return false
        }
        guard let server = LoopbackServer() else {
            check(false, "起不了本地 HTTP 服务")
            return false
        }
        defer { server.stop() }
        let page = "http://127.0.0.1:\(server.port)/"

        if phase == "write" {
            WebPane.forget(profile: profile)
            spin(2)
        }

        var pane: WebPane? = open(page, profile: profile)
        waitForLoad(pane!)

        if phase == "write" {
            let written = run(
                js: """
                document.cookie = 'sess=login-ticket';
                document.cookie = 'persist=yes; max-age=86400';
                document.cookie
                """,
                in: pane!
            ) ?? ""
            check(written.contains("sess=login-ticket"), "写进去了", written)
            spin(4)
            check(true, "（诊断）写阶段结束时 cookie 罐里的样子：\n\(cookieState(profile))")
        } else {
            let cookie = read("document.cookie", from: pane!) ?? ""
            check(cookie.contains("persist=yes"), "持久 cookie 回来了", cookie)
            check(
                cookie.contains("sess=login-ticket"),
                "会话 cookie（登录态那种）回来了", cookie
            )
            check(true, "（诊断）读阶段看到的 cookie 罐：\n\(cookieState(profile))")
        }

        close(&pane)
        if phase == "read" {
            WebPane.forget(profile: profile)
            spin(2)
        }
        return ok
    }

    @MainActor
    private static func cookieState(_ profile: String) -> String {
        "      （Chromium 身份目录：\(WebEngine.chromiumCachePath(profile: profile) ?? "default")）"
    }
}

private final class Outcome: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var failure: (any Error)?

    var done: Bool { lock.withLock { finished } }
    var error: (any Error)? { lock.withLock { failure } }

    func finish(_ error: (any Error)?) {
        lock.withLock {
            finished = true
            failure = error
        }
    }
}

///
private final class LoopbackServer {
    let port: UInt16
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ctx.probe.http")

    init?() {
        guard let listener = try? NWListener(using: .tcp, on: .any) else { return nil }
        self.listener = listener

        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case let .failed(error) = state {
                print("  ! 本地 HTTP 服务起不来：\(error)")
                ready.signal()
            }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: DispatchQueue(label: "ctx.probe.http.conn"))
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, _ in
                let body = "<meta charset=utf-8><title>身份探针</title><h1>hi</h1>"
                let response = """
                    HTTP/1.1 200 OK\r
                    Content-Type: text/html; charset=utf-8\r
                    Content-Length: \(body.utf8.count)\r
                    Connection: close\r
                    \r
                    \(body)
                    """
                connection.send(
                    content: Data(response.utf8),
                    completion: .contentProcessed { _ in connection.cancel() }
                )
            }
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success,
              let assigned = listener.port?.rawValue, assigned != 0
        else {
            listener.cancel()
            return nil
        }
        port = assigned
    }

    func stop() { listener.cancel() }
}
