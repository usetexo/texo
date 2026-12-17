import AppKit
import TexoCore
import Foundation
import Network

///
/// ```sh
/// TEXO_PROBE=webauth app/.build/debug/Context
/// ```
///
///
///
enum WebAuthProbe {
    private static let user = "demo"
    private static let password = "hunter2"
    private static let realm = "probe-area"

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        //
        var servers: [BasicAuthServer] = []
        defer { servers.forEach { $0.stop() } }
        func newServer() -> BasicAuthServer? {
            guard let server = BasicAuthServer(user: user, password: password, realm: realm)
            else { return nil }
            servers.append(server)
            guard wait(until: { server.port != 0 }) else { return nil }
            return server
        }

        guard let first = newServer() else {
            print("✗ 探针服务起不来")
            return false
        }

        let vault = freshVault()
        let pane = makePane(url: first.base, vault: vault)
        defer { pane.window.close() }
        pane.pane.start()

        guard wait(until: { pane.pane.authPrompt != nil }) else {
            print("✗ 服务器要求登录，但没弹框（当前地址 \(pane.pane.currentURL)，"
                + "失败信息 \(pane.pane.failure ?? "无")）")
            return false
        }
        let prompt = pane.pane.authPrompt!
        check(prompt.host == "127.0.0.1", "弹框上写着是谁在要密码", "写的是 \(prompt.host)")
        check(prompt.realm == realm, "realm 原样显示", "显示的是「\(prompt.realm)」")
        check(prompt.insecure, "http 上的登录被标成不安全")
        check(!prompt.retry, "第一次问不该说「密码不对」")

        pane.pane.authUser = user
        pane.pane.authPassword = password
        pane.pane.authRemember = true
        pane.pane.submitAuth()

        check(
            wait(until: { pane.pane.chromiumView?.title == "登录成功" }),
            "填对密码之后页面真的加载出来了",
            "标题停在 \(pane.pane.chromiumView?.title ?? "nil")"
        )
        check(first.authorizedHits > 0, "服务器收到了带凭据的请求")

        check(
            vault.credential(for: first.key) == WebCredential(user: user, password: password),
            "登录成功之后密码进了保险库",
            "存到的是 \(String(describing: vault.credential(for: first.key)))"
        )

        //
        guard let known = newServer() else {
            print("✗ 第二台探针服务起不来")
            return false
        }
        let knownVault = freshVault()
        knownVault.save(WebCredential(user: user, password: password), for: known.key)
        let second = makePane(url: known.base, vault: knownVault)
        defer { second.window.close() }
        second.pane.start()
        check(
            wait(until: { second.pane.chromiumView?.title == "登录成功" }),
            "保险库里存过的站点，不用再登一次",
            "标题停在 \(second.pane.chromiumView?.title ?? "nil")，"
                + "弹框 \(second.pane.authPrompt == nil ? "没出现" : "又出现了")"
        )
        check(second.pane.authPrompt == nil, "而且没有再弹框")

        guard let seededServer = newServer() else {
            print("✗ 第三台探针服务起不来")
            return false
        }
        let seeded = makePane(
            url: "http://\(user):\(password)@127.0.0.1:\(seededServer.port)/",
            vault: freshVault()
        )
        defer { seeded.window.close() }
        seeded.pane.start()
        check(
            wait(until: { seeded.pane.chromiumView?.title == "登录成功" }),
            "地址里内嵌的账号密码照旧能登进去",
            "标题停在 \(seeded.pane.chromiumView?.title ?? "nil")"
        )
        check(
            !seeded.pane.currentURL.contains(password),
            "但密码没有留在地址里",
            "地址是 \(seeded.pane.currentURL)"
        )
        check(
            !seeded.pane.address.contains(password),
            "地址栏里也看不到密码",
            "地址栏是 \(seeded.pane.address)"
        )

        guard let strict = newServer() else {
            print("✗ 第四台探针服务起不来")
            return false
        }
        let wrong = makePane(url: strict.base, vault: freshVault())
        defer { wrong.window.close() }
        wrong.pane.start()
        guard wait(until: { wrong.pane.authPrompt != nil }) else {
            print("✗ 填错密码这一段：第一次就没弹框")
            return false
        }
        let before = strict.authorizedHits
        wrong.pane.authUser = user
        wrong.pane.authPassword = "错的"
        wrong.pane.authRemember = true
        wrong.pane.submitAuth()

        check(
            wait(until: { wrong.pane.authPrompt?.retry == true }),
            "密码填错之后重新问，并且说明填错了",
            "弹框状态 \(String(describing: wrong.pane.authPrompt))"
        )
        wrong.pane.cancelAuth()
        check(
            strict.authorizedHits == before,
            "错的那份没有被拿去反复撞",
            "服务器又收到了 \(strict.authorizedHits - before) 次带凭据的请求"
        )
        check(
            wrong.vault.credential(for: strict.key) == nil,
            "填错的密码没有被记住"
        )

        return ok
    }


    private struct Harness {
        let pane: WebPane
        let window: NSWindow
        let vault: WebCredentialVault
    }

    @MainActor
    private static func makePane(url: String, vault: WebCredentialVault) -> Harness {
        let pane = WebPane(sessionID: "webauth-probe", url: url, credentials: vault)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = pane.chromiumView
        window.makeKeyAndOrderFront(nil)
        return Harness(pane: pane, window: window, vault: vault)
    }

    private static func freshVault() -> WebCredentialVault {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-webauth-probe-\(UUID().uuidString)")
            .appendingPathComponent("web-credentials.json")
        return WebCredentialVault(url: url, keySource: FixedVaultKey())
    }

    @MainActor
    private static func wait(
        until done: () -> Bool, timeout: TimeInterval = 15
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if done() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return done()
    }
}


///
final class BasicAuthServer: @unchecked Sendable {
    private let listener: NWListener
    private let host: String
    private let queue = DispatchQueue(label: "com.usetexo.app.probe.authserver")
    private let expected: String
    private let realm: String
    private let lock = NSLock()
    private var _port: UInt16 = 0
    private var _authorizedHits = 0

    var port: UInt16 { lock.withLock { _port } }
    var authorizedHits: Int { lock.withLock { _authorizedHits } }

    var base: String { "http://\(host):\(port)/" }

    var key: WebCredentialKey {
        WebCredentialKey(
            profile: nil, scheme: "http", host: host, port: Int(port), realm: realm
        )
    }

    init?(user: String, password: String, realm: String, host: String = "127.0.0.1") {
        self.realm = realm
        self.host = host
        expected = Data("\(user):\(password)".utf8).base64EncodedString()
        guard let listener = try? NWListener(using: .tcp, on: .any) else { return nil }
        self.listener = listener

        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state, let port = listener.port else { return }
            lock.withLock { _port = port.rawValue }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: queue)
            serve(connection, received: Data())
        }
        listener.start(queue: queue)
    }

    func stop() {
        listener.cancel()
    }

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
        let authorized = request
            .split(separator: "\r\n")
            .contains { line in
                line.lowercased().hasPrefix("authorization:")
                    && line.hasSuffix(expected)
            }
        if authorized { lock.withLock { _authorizedHits += 1 } }

        let body = authorized
            ? "<html><head><title>登录成功</title></head><body>ok</body></html>"
            : "<html><head><title>要登录</title></head><body>401</body></html>"
        let bytes = Data(body.utf8)
        var head = authorized ? "HTTP/1.1 200 OK\r\n" : "HTTP/1.1 401 Unauthorized\r\n"
        if !authorized {
            head += "WWW-Authenticate: Basic realm=\"\(realm)\"\r\n"
        }
        head += "Content-Type: text/html; charset=utf-8\r\n"
        head += "Content-Length: \(bytes.count)\r\n"
        head += "Connection: close\r\n\r\n"

        connection.send(
            content: Data(head.utf8) + bytes,
            completion: .contentProcessed { _ in connection.cancel() }
        )
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
