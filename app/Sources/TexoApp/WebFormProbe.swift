import AppKit
import TexoCore
import Foundation
import Network

///
/// ```sh
/// TEXO_PROBE=webform app/.build/debug/Context
/// ```
///
///
///
enum WebFormProbe {
    private static let user = "demo"
    private static let password = "hunter2"

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        var servers: [FormLoginServer] = []
        defer { servers.forEach { $0.stop() } }
        func newServer(
            spa: Bool = false, loginState: FormLoginServer.LoginState = .ready
        ) -> FormLoginServer? {
            guard let server = FormLoginServer(
                user: user, password: password, spa: spa, loginState: loginState
            )
            else { return nil }
            servers.append(server)
            guard wait(until: { server.port != 0 }) else { return nil }
            return server
        }

        guard let known = newServer() else {
            print("✗ 探针服务起不来")
            return false
        }
        let knownVault = freshVault()
        knownVault.saveForm(WebCredential(user: user, password: password), for: known.site)
        let auto = makePane(url: known.base, vault: knownVault)
        defer { auto.window.close() }
        auto.pane.start()

        check(
            wait(until: { value(in: auto.pane, "#u") == user }),
            "存过的账号名被自动填进去了",
            "框里是「\(value(in: auto.pane, "#u") ?? "nil")」"
        )
        check(
            value(in: auto.pane, "#p") == password,
            "密码也填进去了",
            "框里是「\(value(in: auto.pane, "#p") ?? "nil")」"
        )
        _ = eval(in: auto.pane, "document.querySelector('#u').value = ''; 1")
        _ = wait(until: { false }, timeout: 0.8)
        check(
            value(in: auto.pane, "#u") == "",
            "手动清掉之后不会被再填一次",
            "又变成了「\(value(in: auto.pane, "#u") ?? "nil")」"
        )

        let transitions: [(FormLoginServer.LoginState, String, String)] = [
            (.hidden, "document.querySelector('#f').className = ''", "切换到密码登录"),
            (.readOnly, "document.querySelector('#p').readOnly = false", "解除密码框只读"),
            (.disabled, "document.querySelector('#p').disabled = false", "启用密码框"),
            (.textPassword, "document.querySelector('#p').type = 'password'", "密码框改变 type"),
        ]
        for (state, reveal, label) in transitions {
            guard let dynamic = newServer(loginState: state) else { return false }
            let dynamicVault = freshVault()
            dynamicVault.saveForm(WebCredential(user: user, password: password), for: dynamic.site)
            let delayed = makePane(url: dynamic.base, vault: dynamicVault)
            defer { delayed.window.close() }
            delayed.pane.start()
            guard wait(until: { delayed.pane.chromiumView?.title == "要登录" }) else { return false }
            _ = wait(until: { false }, timeout: 0.5)
            check(value(in: delayed.pane, "#p") == "", "\(label)：不可填时不写密码")
            _ = eval(in: delayed.pane, "\(reveal); 1")
            check(
                wait(until: { value(in: delayed.pane, "#p") == password }, timeout: 3),
                "\(label)：只改属性也会自动填充"
            )
            check(value(in: delayed.pane, "#u") == user, "\(label)：用户名一并填入")
            _ = eval(in: delayed.pane, """
            document.querySelector('#p').value = '';
            document.querySelector('#f').style.padding = '1px'; 1
            """)
            _ = wait(until: { false }, timeout: 0.5)
            check(value(in: delayed.pane, "#p") == "", "\(label)：清空后不反复填回")
        }

        guard let fresh = newServer() else {
            print("✗ 第二台探针服务起不来")
            return false
        }
        let vault = freshVault()
        let save = makePane(url: fresh.base, vault: vault)
        defer { save.window.close() }
        save.pane.start()
        guard wait(until: { save.pane.chromiumView?.title == "要登录" }) else {
            print("✗ 登录页没打开（标题停在 \(save.pane.chromiumView?.title ?? "nil")）")
            return false
        }
        submit(in: save.pane, user: user, password: password)

        check(
            wait(until: { save.pane.chromiumView?.title == "登录成功" }),
            "表单提交之后真的登进去了",
            "标题停在 \(save.pane.chromiumView?.title ?? "nil")"
        )
        check(
            wait(until: { save.pane.formSave != nil }),
            "登录成功之后问了「要保存吗」"
        )
        check(
            vault.formCredentials(for: fresh.site).isEmpty,
            "在人点「保存」之前，一个字都没落盘",
            "已经存了 \(vault.formCredentials(for: fresh.site).count) 条"
        )
        check(save.pane.formSave?.isUpdate == false, "第一次存，措辞是「保存」不是「更新」")
        save.pane.saveForm()
        check(
            vault.formCredentials(for: fresh.site) == [
                WebCredential(user: user, password: password),
            ],
            "点了「保存」之后才进保险库",
            "存到的是 \(vault.formCredentials(for: fresh.site))"
        )

        //
        guard let strict = newServer() else {
            print("✗ 第三台探针服务起不来")
            return false
        }
        let wrongVault = freshVault()
        let wrong = makePane(url: strict.base, vault: wrongVault)
        defer { wrong.window.close() }
        wrong.pane.start()
        guard wait(until: { wrong.pane.chromiumView?.title == "要登录" }) else {
            print("✗ 填错密码这一段：登录页没打开")
            return false
        }
        submit(in: wrong.pane, user: user, password: "错的")
        check(
            wait(until: { wrong.pane.chromiumView?.title == "密码不对" }),
            "填错之后服务器把登录页发回来了",
            "标题停在 \(wrong.pane.chromiumView?.title ?? "nil")"
        )
        _ = wait(until: { wrong.pane.formSave != nil }, timeout: 2)
        check(wrong.pane.formSave == nil, "密码错了不问「要保存吗」")
        check(wrongVault.formCredentials(for: strict.site).isEmpty, "更没有存下来")

        guard let multi = newServer() else {
            print("✗ 第四台探针服务起不来")
            return false
        }
        let multiVault = freshVault()
        multiVault.saveForm(WebCredential(user: "alice", password: "a"), for: multi.site)
        multiVault.saveForm(WebCredential(user: "bob", password: "b"), for: multi.site)
        let picker = makePane(url: multi.base, vault: multiVault)
        defer { picker.window.close() }
        picker.pane.start()
        guard wait(until: { picker.pane.chromiumView?.title == "要登录" }) else {
            print("✗ 多账号这一段：登录页没打开")
            return false
        }
        _ = wait(until: { false }, timeout: 0.8)
        check(
            value(in: picker.pane, "#u") == "",
            "有两个账号时不替人选一个",
            "自作主张填了「\(value(in: picker.pane, "#u") ?? "nil")」"
        )
        _ = eval(in: picker.pane, "document.querySelector('#u').focus(); 1")
        check(
            wait(until: { picker.pane.formPicker != nil }),
            "点进输入框弹出选择列表"
        )
        check(
            picker.pane.formPicker?.candidates.count == 2,
            "列表里两个账号都在",
            "列了 \(picker.pane.formPicker?.candidates.count ?? 0) 个"
        )
        if let chosen = picker.pane.formPicker?.candidates.first(where: { $0.user == "bob" }) {
            picker.pane.chooseFormCredential(chosen)
            check(
                wait(until: { value(in: picker.pane, "#u") == "bob" }),
                "选中的那个被填进去了",
                "框里是「\(value(in: picker.pane, "#u") ?? "nil")」"
            )
            check(value(in: picker.pane, "#p") == "b", "填的是它自己那份密码")
            check(picker.pane.formPicker == nil, "选完列表就收起来")
        } else {
            check(false, "列表里找得到 bob")
        }

        guard let never = newServer() else {
            print("✗ 第五台探针服务起不来")
            return false
        }
        let neverVault = freshVault()
        let blocked = makePane(url: never.base, vault: neverVault)
        defer { blocked.window.close() }
        blocked.pane.start()
        guard wait(until: { blocked.pane.chromiumView?.title == "要登录" }) else {
            print("✗ 永不保存这一段：登录页没打开")
            return false
        }
        submit(in: blocked.pane, user: user, password: password)
        guard wait(until: { blocked.pane.formSave != nil }) else {
            print("✗ 永不保存这一段：第一次就没问")
            return false
        }
        blocked.pane.neverSaveForm()
        check(neverVault.isFormBlocked(never.site), "「永不保存」记进了保险库")
        check(neverVault.formCredentials(for: never.site).isEmpty, "而且没顺手存下来")

        blocked.pane.load(never.base)
        guard wait(until: { blocked.pane.chromiumView?.title == "要登录" }) else {
            print("✗ 永不保存这一段：第二次登录页没打开")
            return false
        }
        submit(in: blocked.pane, user: user, password: password)
        _ = wait(until: { blocked.pane.formSave != nil }, timeout: 2)
        check(blocked.pane.formSave == nil, "说过「永不保存」之后不再问")

        //
        guard let spa = newServer(spa: true) else {
            print("✗ 第六台探针服务起不来")
            return false
        }
        let spaVault = freshVault()
        let single = makePane(url: spa.base, vault: spaVault)
        defer { single.window.close() }
        single.pane.start()
        guard wait(until: { single.pane.chromiumView?.title == "要登录" }) else {
            print("✗ 单页应用这一段：登录页没打开")
            return false
        }
        submit(in: single.pane, user: user, password: password)
        check(
            wait(until: { single.pane.formSave != nil }, timeout: 10),
            "单页应用登录（没有导航）也问了「要保存吗」"
        )

        for state in [FormLoginServer.LoginState.twoStep, .removedUsername] {
            guard let steps = newServer(loginState: state) else { return false }
            let stepsVault = freshVault()
            stepsVault.saveForm(WebCredential(user: user, password: password), for: steps.site)
            let flow = makePane(url: steps.base, vault: stepsVault)
            defer { flow.window.close() }
            flow.pane.start()
            check(wait(until: { value(in: flow.pane, "#u") == user }), "分步登录：第一步自动填账号")
            check(value(in: flow.pane, "#p") == "", "分步登录：不向隐藏的密码框写密码")
            check(eval(in: flow.pane, "window.loginState.user") as? String == user, "分步登录：页面受控状态收到了账号")
            _ = eval(in: flow.pane, "document.querySelector('#next').click(); 1")
            check(wait(until: { value(in: flow.pane, "#p") == password }), "分步登录：隐藏或移除账号后仍能填密码")
            check(eval(in: flow.pane, "window.loginState.password") as? String == password, "分步登录：页面受控状态收到了密码")
            _ = eval(in: flow.pane, "document.querySelector('#p').value = ''; document.querySelector('#f').style.padding = '1px'; 1")
            _ = wait(until: { false }, timeout: 0.5)
            check(value(in: flow.pane, "#p") == "", "分步登录：清空密码后不自动填回")
        }

        for state in [FormLoginServer.LoginState.twoStep, .removedUsername] {
            guard let steps = newServer(spa: true, loginState: state) else { return false }
            let stepsVault = freshVault()
            let flow = makePane(url: steps.base, vault: stepsVault)
            defer { flow.window.close() }
            flow.pane.start()
            guard wait(until: { value(in: flow.pane, "#u") != nil }) else { return false }
            _ = eval(in: flow.pane, """
            document.querySelector('#u').value = \(quoted(user));
            document.querySelector('#u').dispatchEvent(new Event('input', {bubbles:true}));
            document.querySelector('#next').click(); 1
            """)
            _ = eval(in: flow.pane, """
            document.querySelector('#p').value = \(quoted(password));
            document.querySelector('#p').dispatchEvent(new Event('input', {bubbles:true}));
            document.querySelector('#go').click(); 1
            """)
            check(wait(until: { flow.pane.formSave != nil }), "分步登录：账号隐藏或移除后仍询问保存")
            check(flow.pane.formSave?.credential == WebCredential(user: user, password: password), "分步登录：保存的是完整账号和密码")
            flow.pane.saveForm()
            check(stepsVault.formCredentials(for: steps.site) == [WebCredential(user: user, password: password)], "分步登录：保存后可再次匹配")
        }

        guard let steps = newServer(loginState: .twoStep) else { return false }
        let choices = freshVault()
        choices.saveForm(WebCredential(user: "alice", password: "a"), for: steps.site)
        choices.saveForm(WebCredential(user: "bob", password: "b"), for: steps.site)
        let flow = makePane(url: steps.base, vault: choices)
        defer { flow.window.close() }
        flow.pane.start()
        guard wait(until: { value(in: flow.pane, "#u") != nil }) else { return false }
        _ = eval(in: flow.pane, "document.querySelector('#u').value = 'bo'; document.querySelector('#u').focus(); 1")
        check(wait(until: { flow.pane.formPicker != nil }), "分步多账号：第一步能选择账号")
        flow.pane.chooseFormCredential(WebCredential(user: "bob", password: "b"))
        check(wait(until: { value(in: flow.pane, "#u") == "bob" }), "分步多账号：填入所选账号")
        _ = eval(in: flow.pane, "document.querySelector('#next').click(); 1")
        check(wait(until: { value(in: flow.pane, "#p") == "b" }), "分步多账号：第二步匹配第一步所选账号")

        guard let other = newServer(loginState: .twoStep) else { return false }
        let otherVault = freshVault()
        otherVault.saveForm(WebCredential(user: user, password: password), for: other.site)
        let mismatch = makePane(url: other.base, vault: otherVault)
        defer { mismatch.window.close() }
        mismatch.pane.start()
        guard wait(until: { value(in: mismatch.pane, "#u") == user }) else { return false }
        _ = eval(in: mismatch.pane, """
        document.querySelector('#u').value = 'someone-else';
        document.querySelector('#u').dispatchEvent(new Event('input', {bubbles:true}));
        document.querySelector('#next').click(); 1
        """)
        _ = wait(until: { false }, timeout: 0.7)
        check(value(in: mismatch.pane, "#p") == "", "分步登录：不把其他账号的密码填给当前账号")

        return ok
    }


    private struct Harness {
        let pane: WebPane
        let window: NSWindow
    }

    @MainActor
    private static func makePane(url: String, vault: WebCredentialVault) -> Harness {
        let pane = WebPane(sessionID: "webform-probe", url: url, credentials: vault)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = pane.chromiumView
        window.makeKeyAndOrderFront(nil)
        return Harness(pane: pane, window: window)
    }

    static func freshVault() -> WebCredentialVault {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-webform-probe-\(UUID().uuidString)")
            .appendingPathComponent("web-credentials.json")
        return WebCredentialVault(url: url, keySource: FixedVaultKey())
    }

    ///
    @MainActor
    private static func submit(in pane: WebPane, user: String, password: String) {
        let script = """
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
        """
        _ = eval(in: pane, script)
    }

    private static func quoted(_ value: String) -> String {
        let data = (try? JSONEncoder().encode(value)) ?? Data("\"\"".utf8)
        return String(data: data, encoding: .utf8) ?? "\"\""
    }

    @MainActor
    private static func value(in pane: WebPane, _ selector: String) -> String? {
        eval(in: pane, "(document.querySelector('\(selector)') || {}).value") as? String
    }

    @MainActor
    private static func eval(in pane: WebPane, _ script: String) -> Any? {
        guard let webView = pane.chromiumView else { return nil }
        var done = false
        var out: Any?
        webView.evaluateJavaScript(script) { result, _ in
            out = result
            done = true
        }
        _ = wait(until: { done }, timeout: 5)
        return out
    }

    @MainActor
    private static func wait(until done: () -> Bool, timeout: TimeInterval = 15) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if done() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return done()
    }
}


///
final class FormLoginServer: @unchecked Sendable {
    enum LoginState { case ready, hidden, readOnly, disabled, textPassword, twoStep, removedUsername }
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.usetexo.app.probe.formserver")
    private let user: String
    private let password: String
    private let spa: Bool
    private let loginState: LoginState
    private let lock = NSLock()
    private var _port: UInt16 = 0

    var port: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return _port
    }

    private let host: String

    var base: String { "http://\(host):\(port)/" }

    var site: WebFormSite {
        WebFormSite(profile: nil, scheme: "http", host: host, port: Int(port))
    }

    init?(
        user: String, password: String, spa: Bool, host: String = "127.0.0.1",
        loginState: LoginState = .ready
    ) {
        self.user = user
        self.password = password
        self.spa = spa
        self.loginState = loginState
        self.host = host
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
            if ProcessInfo.processInfo.environment["TEXO_CHROMIUM_DEBUG"] != nil {
                print("[formserver :\(port)] connection from \(connection.endpoint)")
            }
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
            if ProcessInfo.processInfo.environment["TEXO_CHROMIUM_DEBUG"] != nil {
                let hex = buffer.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " ")
                print("[formserver] recv \(buffer.count) bytes complete=\(isComplete) error=\(String(describing: error)) head=\(hex)")
            }
            guard let text = String(data: buffer, encoding: .utf8) else {
                connection.cancel()
                return
            }
            guard let headerEnd = text.range(of: "\r\n\r\n") else {
                if isComplete || error != nil { connection.cancel() } else {
                    serve(connection, received: buffer)
                }
                return
            }
            let head = String(text[text.startIndex ..< headerEnd.lowerBound])
            let body = String(text[headerEnd.upperBound...])
            if body.utf8.count < contentLength(of: head), !isComplete, error == nil {
                serve(connection, received: buffer)
                return
            }
            respond(head: head, body: body, on: connection)
        }
    }

    private func contentLength(of head: String) -> Int {
        for line in head.split(separator: "\r\n") where line.lowercased()
            .hasPrefix("content-length:")
        {
            return Int(line.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) ?? 0
        }
        return 0
    }

    private func respond(head: String, body: String, on connection: NWConnection) {
        if ProcessInfo.processInfo.environment["TEXO_CHROMIUM_DEBUG"] != nil {
            print("[formserver :\(port)] \(head.split(separator: "\r\n").first ?? "")")
        }
        let isPost = head.hasPrefix("POST")
        let fields = parse(body)
        let authorized = isPost && fields["user"] == user && fields["password"] == password

        let html: String
        if authorized {
            // See `WebPane.resolveFormAfterNavigation`.
            html = "<html><head><title>登录成功</title></head><body>ok</body></html>"
        } else if isPost {
            html = page(title: "密码不对")
        } else {
            html = page(title: "要登录")
        }

        let bytes = Data(html.utf8)
        var response = "HTTP/1.1 200 OK\r\n"
        response += "Content-Type: text/html; charset=utf-8\r\n"
        response += "Content-Length: \(bytes.count)\r\n"
        response += "Connection: close\r\n\r\n"
        connection.send(
            content: Data(response.utf8) + bytes,
            completion: .contentProcessed { _ in connection.cancel() }
        )
    }

    private func page(title: String) -> String {
        if loginState == .twoStep || loginState == .removedUsername { return steppedPage(title: title) }
        let formClass = loginState == .hidden ? "login-hidden" : ""
        let passwordType = loginState == .textPassword ? "text" : "password"
        let passwordAttribute = loginState == .readOnly ? "readonly"
            : loginState == .disabled ? "disabled" : ""
        let script = spa
            ? """
            <script>
            document.getElementById('f').addEventListener('submit', function (e) {
              e.preventDefault();
              setTimeout(function () { document.getElementById('f').remove(); }, 50);
            });
            </script>
            """
            : ""
        return """
        <html><head><title>\(title)</title>
        <style>.login-hidden { display: none; }</style></head><body>
        <form id="f" class="\(formClass)" method="post" action="/login">
          <input id="u" name="user" type="text" style="width:200px;height:24px">
          <input id="p" name="password" type="\(passwordType)" \(passwordAttribute) style="width:200px;height:24px">
          <button id="go" type="submit">登录</button>
        </form>
        \(script)
        </body></html>
        """
    }

    private func steppedPage(title: String) -> String {
        let removeUser = loginState == .removedUsername ? "document.querySelector('#u').remove();" : ""
        let submission = spa ? """
        document.querySelector('#f').addEventListener('submit', function (e) {
          e.preventDefault(); document.querySelector('#f').remove();
        });
        """ : ""
        return """
        <html><head><title>\(title)</title></head><body>
        <form id="f" method="post" action="/login">
          <div id="username-step">
            <input id="u" name="user" autocomplete="username" style="width:200px;height:24px">
            <button id="next" type="button">下一步</button>
          </div>
          <div id="password-step" style="display:none">
            <input id="p" name="password" type="password" autocomplete="current-password" style="width:200px;height:24px">
            <button id="go" type="submit">登录</button>
          </div>
        </form>
        <script>
        window.loginState = {user:'', password:''};
        document.querySelector('#u').addEventListener('input', function(e) { window.loginState.user = e.target.value; });
        document.querySelector('#p').addEventListener('input', function(e) { window.loginState.password = e.target.value; });
        document.querySelector('#next').addEventListener('click', function() {
          if (!window.loginState.user) return;
          document.querySelector('#username-step').style.display = 'none';
          \(removeUser)
          document.querySelector('#password-step').style.display = '';
          document.querySelector('#p').focus();
        });
        \(submission)
        </script>
        </body></html>
        """
    }

    private func parse(_ body: String) -> [String: String] {
        var out: [String: String] = [:]
        for pair in body.split(separator: "&") {
            let halves = pair.split(separator: "=", maxSplits: 1)
            guard halves.count == 2 else { continue }
            let key = String(halves[0]).replacingOccurrences(of: "+", with: " ")
            let value = String(halves[1]).replacingOccurrences(of: "+", with: " ")
            out[key.removingPercentEncoding ?? key] = value.removingPercentEncoding ?? value
        }
        return out
    }
}
