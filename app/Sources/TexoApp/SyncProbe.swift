import TexoCore
import Foundation

///
/// ```sh
/// TEXO_SYNC_BIN=/path/to/texo-sync \
///   TEXO_PROBE=sync app/.build/debug/TexoApp
/// ```
///
///
///
enum SyncProbe {
    private final class PublicationPause: @unchecked Sendable {
        private let lock = NSLock()
        private let release = DispatchSemaphore(value: 0)
        private var used = false
        private var waiting = false
        private var mainThread = false
        var suspendedInBackground: Bool { lock.withLock { waiting && !mainThread } }
        func pauseOnce() {
            guard lock.withLock({
                if used { return false }
                used = true; waiting = true; mainThread = Thread.isMainThread
                return true
            }) else { return }
            _ = release.wait(timeout: .now() + 5)
            lock.withLock { waiting = false }
        }
        func resume() { release.signal() }
    }

    @MainActor static func localPublicationRun() -> Bool {
        let root = ProbeSupport.claimProbeRoot("sync-publication")
        defer { ProbeSupport.releaseProbeRoot(root) }
        guard let server = SyncServer.start() else { return false }
        defer { server.stop() }
        var ok = true
        func check(_ passed: Bool, _ what: String) { print(passed ? "✓ \(what)" : "✗ \(what)"); ok = ok && passed }
        let device = Device(server: server)
        let coordinator = SyncCoordinator(vault: device.vault)
        coordinator.configure(server: server.baseURL)
        let email = "publication-\(UUID())@example.com", password = "isolated publication fixture"
        runAsync { await coordinator.signUp(email: email, password: password) }
        check(coordinator.account != nil, "隔离发布账号已注册")
        let machine = MachineIdentity.id()
        coordinator.onCollectTasks = { [.init(machine: machine, machineName: "Mac", session: "task", task: "pending", cwd: "/tmp")] }
        coordinator.onCollectTabs = { [.init(machine: machine, machineName: "Mac", session: "tab", url: "https://example.com", title: "page")] }
        coordinator.onCollectSidebars = { [.init(machine: machine, machineName: "Mac", workspace: "w", workspaceName: "tree", current: true, nodes: [])] }
        let pause = PublicationPause()
        let onChange = device.vault.onChange
        device.vault.onChange = { pause.pauseOnce(); onChange?() }
        var completedUI = false
        coordinator.onVaultChanged = { _ in completedUI = true }
        let pending = Task { @MainActor in await coordinator.syncNow() }
        check(ProbeSupport.waitFor(timeout: 2) { pause.suspendedInBackground }, "真实协调层的写盘回调在后台挂起")
        var heartbeat = false
        DispatchQueue.main.async { heartbeat = true }
        check(ProbeSupport.waitFor(timeout: 1) { heartbeat }, "同步写盘尚未结束时主线程仍能响应")
        coordinator.configure(server: nil)
        pause.resume()
        runAsync { await pending.value }
        check(coordinator.state == .off && coordinator.account == nil, "迟到的后台发布不会恢复已关闭的同步")
        check(!completedUI, "旧发布不会调用新状态的界面完成回调")
        check(device.vault.syncedTasks(excluding: "other").first?.task == "pending", "已开始的任务写入完整保留")
        check(device.vault.syncedTabs(excluding: "other").first?.title == "page", "已开始的标签页写入完整保留")
        check(device.vault.syncedSidebars(excluding: "other").first?.workspaceName == "tree", "已开始的侧栏写入完整保留")
        device.vault.onChange = onChange
        coordinator.configure(server: server.baseURL)
        check(ProbeSupport.waitFor(timeout: 8) { completedUI }, "重新启用后正常完成真实同步")
        let peer = Device(server: server)
        runAsync { try? await peer.engine.login(email: email, password: password) }
        check(peer.vault.syncedTasks(excluding: "other").first?.task == "pending", "另一设备收到任务快照")
        check(peer.vault.syncedTabs(excluding: "other").first?.title == "page", "另一设备收到标签页快照")
        check(peer.vault.syncedSidebars(excluding: "other").first?.workspaceName == "tree", "另一设备收到侧栏快照")
        coordinator.onCollectTasks = { [.init(machine: machine, machineName: "Mac", session: "task", task: "changed", cwd: "/tmp")] }
        runAsync { await coordinator.syncNow() }
        let acknowledgedRuns = coordinator.syncRunCount
        ProbeSupport.settle(2.3)
        check(coordinator.syncRunCount == acknowledgedRuns, "已确认的本机写入不会由延迟事件重复同步")
        runAsync { await coordinator.syncNow() }
        check(coordinator.syncRunCount == acknowledgedRuns + 1, "没有待上传记录时仍执行显式手动同步")

        // Only suspend the loopback fixture process owned by this probe.
        if let ownedServer = server.process {
            guard ownedServer.suspend() else { return false }
            coordinator.onCollectTasks = { [.init(machine: machine, machineName: "Mac", session: "task", task: "during update", cwd: "/tmp")] }
            var finished = false
            Task { await coordinator.syncNow(); finished = true }
            var requestObserved = false
            let observe = Task {
                while !Task.isCancelled {
                    let tasks = await URLSession.shared.allTasks
                    if tasks.contains(where: { $0.originalRequest?.url == server.baseURL.appendingPathComponent("v2/replica/state") }) {
                        requestObserved = true
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
            check(ProbeSupport.waitFor(timeout: 4) { requestObserved }, "更新前同步正在等待真实网络请求")
            observe.cancel()
            coordinator.cancelTransfersForUpdate()
            check(ProbeSupport.waitFor(timeout: 4) { finished }, "服务仍暂停时取消网络同步")
            guard ownedServer.resume() else { return false }
            let resumed = SyncEngine(vault: device.vault, client: SyncClient(baseURL: server.baseURL))
            ok = run("恢复待上传改动") { try await resumed.sync(); try await peer.engine.sync() } && ok
            check(peer.vault.syncedTasks(excluding: "other").first?.task == "during update", "新的同步引擎补传更新前的本地改动")
        }
        coordinator.configure(server: nil)
        return ok
    }

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        guard let server = SyncServer.start() else {
            print("✗ Unable to start sync server. Set TEXO_SYNC_BIN to the sync binary path,"
                + " e.g. TEXO_SYNC_BIN=/path/to/texo-sync")
            return false
        }
        defer { server.stop() }
        print("  探针服务：\(server.baseURL)")

        let email = "probe-\(UUID().uuidString.prefix(8))@example.com"
        let password = "correct horse battery staple"
        let site = WebCredentialKey(
            profile: nil, scheme: "https", host: "intranet.example", port: 443, realm: "admin"
        )
        let other = WebCredentialKey(
            profile: nil, scheme: "https", host: "wiki.example", port: 443, realm: "wiki"
        )

        let one = Device(server: server)
        one.vault.save(WebCredential(user: "alice", password: "第一台"), for: site)
        guard run("注册", { try await one.engine.register(email: email, password: password) }) else { return false }
        check(
            one.engine.account == SyncAccount.normalizeEmail(email),
            "注册完就是登录状态，记的是归一化后的邮箱",
            "记的是 \(one.engine.account ?? "nil")，期望 \(SyncAccount.normalizeEmail(email))"
        )

        //
        let two = Device(server: server)
        two.vault.save(WebCredential(user: "alice", password: "本来就有的"), for: other)
        guard run("登录", { try await two.engine.login(email: email, password: password) }) else { return false }

        check(
            two.vault.credential(for: site)?.password == "第一台",
            "第二台设备拉到了第一台存的密码",
            "拿到的是 \(String(describing: two.vault.credential(for: site)))"
        )
        check(
            two.vault.credential(for: other)?.password == "本来就有的",
            "而它自己本来就有的那条没被冲掉",
            "登录换钥匙时把本地条目重新加密了才会有这个结果"
        )

        guard run("第一台再同步一次", { try await one.engine.sync() }) else { return false }
        check(
            one.vault.credential(for: other)?.password == "本来就有的",
            "第一台也拉到了第二台的那条"
        )

        //
        let before = one.vault.exportContainer()
        one.bytes.reset()
        guard run("空跑一次同步", { try await one.engine.sync() }) else { return false }
        check(
            one.vault.exportContainer() == before,
            "没有改动时同步不该动任何东西",
            "不幂等的话两台设备会永远互相认为对方有更新，每次整个重传"
        )
        let idle = one.bytes.received
        let full = before?.count ?? 0
        check(
            idle * 4 < full,
            "空跑一轮收到的字节（\(idle)）远小于整份容器（\(full)）",
            "和整份一个量级就说明条件请求没生效，每 30 秒还在传那几百 KB"
        )

        one.vault.save(WebCredential(user: "alice", password: "一号改的"), for: site)
        Thread.sleep(forTimeInterval: 0.05) // Give the two changes distinct timestamps.
        two.vault.save(WebCredential(user: "alice", password: "二号改的"), for: site)

        guard run("一号推", { try await one.engine.sync() }) else { return false }
        guard run("二号推（会撞版本）", { try await two.engine.sync() }) else { return false }
        guard run("一号再拉", { try await one.engine.sync() }) else { return false }

        check(
            one.vault.credential(for: site)?.password == "二号改的",
            "新的那份赢了",
            "一号看到的是 \(String(describing: one.vault.credential(for: site)?.password))"
        )
        check(
            two.vault.credential(for: site)?.password == "二号改的",
            "两边收敛到同一个值"
        )
        check(
            one.vault.history(for: site).contains { $0.password == "一号改的" },
            "输的那份没丢，进了历史",
            "历史是 \(one.vault.history(for: site).map(\.password))"
        )

        two.vault.remove(other)
        guard run("二号删完推", { try await two.engine.sync() }) else { return false }
        guard run("一号拉", { try await one.engine.sync() }) else { return false }
        check(
            one.vault.credential(for: other) == nil,
            "删掉的条目在另一台设备上也没了",
            "写墓碑而不是真删才会有这个结果 —— 真删的话它会从对面长回来"
        )

        runAsync { await two.engine.logout() }
        check(two.engine.account == nil, "退出登录了")
        check(
            two.vault.credential(for: site)?.password == "二号改的",
            "退出登录不清空本地凭据 —— 那是用户的东西，不是缓存"
        )

        //
        let watched = Device(server: server)
        let sync = SyncCoordinator(vault: watched.vault)
        sync.configure(server: server.baseURL)
        let autoEmail = "auto-\(UUID().uuidString.prefix(8))@example.com"
        runAsync { await sync.signUp(email: autoEmail, password: password) }
        check(sync.account == SyncAccount.normalizeEmail(autoEmail), "协调层注册成功")

        let auto = WebCredentialKey(
            profile: nil, scheme: "https", host: "auto.example", port: 443, realm: "r"
        )
        watched.vault.save(WebCredential(user: "me", password: "自动推上去的"), for: auto)

        let third = Device(server: server)
        var landed = false
        let deadline = Date().addingTimeInterval(10)
        while !landed, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
            runAsync { try? await third.engine.login(email: autoEmail, password: password) }
            landed = third.vault.credential(for: auto)?.password == "自动推上去的"
        }
        check(landed, "存完密码之后没人动手，它自己推上去了", "等了 10 秒还没出现在服务端")

        //
        let p1 = Device(server: server)
        let profile = WebProfile(name: "公司")
        p1.vault.putProfile(profile)
        let scoped = WebCredentialKey(
            profile: profile.token, scheme: "https", host: "intranet.example",
            port: 443, realm: "admin"
        )
        p1.vault.save(WebCredential(user: "me", password: "身份里的密码"), for: scoped)
        let profileEmail = "prof-\(UUID().uuidString.prefix(8))@example.com"
        guard run("身份那台注册", {
            try await p1.engine.register(email: profileEmail, password: password)
        }) else { return false }

        let p2 = Device(server: server)
        guard run("另一台登录", {
            try await p2.engine.login(email: profileEmail, password: password)
        }) else { return false }

        check(
            p2.vault.syncedProfiles().contains(profile),
            "浏览身份同步过去了",
            "对面拿到的是 \(p2.vault.syncedProfiles().map(\.name))"
        )
        check(
            p2.vault.credential(for: scoped)?.password == "身份里的密码",
            "按身份存的凭据在对面匹配得上",
            "身份没同步的话这条会是 nil —— 条目在，uuid 对不上"
        )

        let p1b = Device(server: server)
        guard run("同一账号第三台", {
            try await p1b.engine.login(email: profileEmail, password: password)
        }) else { return false }
        p1b.vault.removeProfile(id: profile.token)
        guard run("删完推", { try await p1b.engine.sync() }) else { return false }
        guard run("第二台拉", { try await p2.engine.sync() }) else { return false }
        check(p2.vault.syncedProfiles().isEmpty, "删掉的身份在别的设备上也没了")

        //
        let r1 = Device(server: server)
        let core = SyncedRemote(name: "core", host: "build.host", texoHome: nil, auto: true)
        r1.vault.putRemote(core)
        let remoteEmail = "rem-\(UUID().uuidString.prefix(8))@example.com"
        guard run("远端那台注册", {
            try await r1.engine.register(email: remoteEmail, password: password)
        }) else { return false }

        let r2 = Device(server: server)
        guard run("另一台登录拿远端清单", {
            try await r2.engine.login(email: remoteEmail, password: password)
        }) else { return false }
        check(
            r2.vault.syncedRemotes() == [core],
            "远端清单同步过去了",
            "对面拿到的是 \(r2.vault.syncedRemotes().map(\.name))"
        )

        r1.vault.removeRemote(name: "core")
        guard run("删完推", { try await r1.engine.sync() }) else { return false }
        guard run("对面拉", { try await r2.engine.sync() }) else { return false }
        check(r2.vault.syncedRemotes().isEmpty, "删掉的远端在别的设备上也没了")

        //
        let lost = Device(server: server)
        let lostKey = WebCredentialKey(
            profile: nil, scheme: "https", host: "bank.example", port: 443, realm: "r"
        )
        lost.vault.save(WebCredential(user: "me", password: "重要的密码"), for: lostKey)
        let lostEmail = "lost-\(UUID().uuidString.prefix(8))@example.com"

        let box = Box<RecoveryKey>()
        guard run("注册并拿到恢复卡", {
            box.value = try await lost.engine.register(email: lostEmail, password: "原来的密码")
        }) else { return false }
        guard let card = box.value else {
            print("✗ 注册没给出恢复密钥")
            return false
        }
        check(RecoveryKey(formatted: card.formatted) == card, "恢复卡抄下来再输回去是同一把")

        let rescued = Device(server: server)
        guard run("拿卡找回并设新密码", {
            try await rescued.engine.recover(
                email: lostEmail, recoveryKey: card, newPassword: "新的密码"
            )
        }) else { return false }
        check(
            rescued.vault.credential(for: lostKey)?.password == "重要的密码",
            "忘了主密码，靠恢复卡把凭据全拿回来了",
            "拿到的是 \(String(describing: rescued.vault.credential(for: lostKey)))"
        )

        let after = Device(server: server)
        guard run("用新密码登录", {
            try await after.engine.login(email: lostEmail, password: "新的密码")
        }) else { return false }
        check(after.vault.credential(for: lostKey)?.password == "重要的密码", "新密码登进去，东西都在")

        let stale = Device(server: server)
        let oldWorks = Box<Bool>()
        runAsync {
            do {
                try await stale.engine.login(email: lostEmail, password: "原来的密码")
                oldWorks.value = true
            } catch { oldWorks.value = false }
        }
        check(oldWorks.value == false, "旧密码已经不能用了")

        let again = Device(server: server)
        guard run("改完密码之后再用同一张卡", {
            try await again.engine.recover(
                email: lostEmail, recoveryKey: card, newPassword: "第三个密码"
            )
        }) else { return false }
        check(
            again.vault.credential(for: lostKey)?.password == "重要的密码",
            "同一张卡在改过密码之后依然有效"
        )

        let t1 = Device(server: server)
        let secret = "https://intranet.corp.example/项目"
        t1.vault.publishTabs([SyncedTab(
            machine: "tabs-a", machineName: "MacBook Pro",
            session: "w1", url: secret, title: "内部系统"
        )], from: "tabs-a")
        let tabEmail = "tab-\(UUID().uuidString.prefix(8))@example.com"
        guard run("开着网页那台注册", {
            try await t1.engine.register(email: tabEmail, password: password)
        }) else { return false }

        let t2 = Device(server: server)
        guard run("另一台登录", {
            try await t2.engine.login(email: tabEmail, password: password)
        }) else { return false }
        check(
            t2.vault.syncedTabs(excluding: "tabs-b").first?.url == secret,
            "别的机器上开着的网页看得见",
            "拿到的是 \(t2.vault.syncedTabs(excluding: "tabs-b").map(\.url))"
        )

        t1.vault.publishTabs([], from: "tabs-a")
        guard run("关掉之后推", { try await t1.engine.sync() }) else { return false }
        guard run("对面拉", { try await t2.engine.sync() }) else { return false }
        check(
            t2.vault.syncedTabs(excluding: "tabs-b").isEmpty,
            "关掉网页同步之后，已经传上去的被撤回了",
            "对面还看得见 \(t2.vault.syncedTabs(excluding: "tabs-b").count) 条"
        )

        return ok
    }

    ///
    /// ```sh
    /// TEXO_SYNC_URL=https://sync.example.org/sync TEXO_PROBE=synccheck …
    /// ```
    ///
    ///
    ///
    @MainActor
    static func check() -> Bool {
        guard let raw = ProcessInfo.processInfo.environment["TEXO_SYNC_URL"],
              let url = URL(string: raw)
        else {
            print("✗ 要 TEXO_SYNC_URL 指出要查哪个服务")
            return false
        }
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let client = SyncClient(baseURL: url)
        let build = Box<String>()
        _ = run("问构建基线", { build.value = try await client.health() })
        check(
            !(build.value ?? "").isEmpty,
            "服务活着，报得出自己是哪一版",
            "拿到的是 \(build.value ?? "nil")"
        )
        if let want = ProcessInfo.processInfo.environment["TEXO_SYNC_EXPECT"] {
            check(
                build.value == want,
                "线上跑的就是期望的那一版",
                "线上 \(build.value ?? "nil")，期望 \(want)"
            )
        }

        let unauthorized = Box<Bool>()
        runAsync {
            do {
                _ = try await client.vault(token: "")
                unauthorized.value = false
            } catch { unauthorized.value = true }
        }
        check(unauthorized.value == true, "没 token 拿不到保险库")

        print("  （只读检查，一个字都没往那边写）")
        return ok
    }


    ///
    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T?

        var value: T? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    ///
    private struct Device {
        let vault: WebCredentialVault
        let engine: SyncEngine
        let bytes: ReceivedBytes

        init(server: SyncServer) {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("texo-sync-probe-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            vault = WebCredentialVault(
                url: root.appendingPathComponent("web-credentials.json"),
                keySource: FileVaultKey(root: root.path)
            )
            let counter = ReceivedBytes()
            bytes = counter
            engine = SyncEngine(
                vault: vault,
                client: SyncClient(
                    baseURL: server.baseURL,
                    session: URLSession(
                        configuration: .ephemeral, delegate: counter, delegateQueue: nil
                    )
                ),
                stateURL: root.appendingPathComponent("sync-account.json")
            )
        }
    }

    @MainActor
    private final class EndpointLookup {
        var paused = false
        var pending: CheckedContinuation<SSHTarget.LocalEndpoint, Never>?
        func resolve() async -> SSHTarget.LocalEndpoint {
            if !paused { return await SSHTarget.localEndpoint() }
            return await withCheckedContinuation { pending = $0 }
        }
    }

    /// Real service + desktop model callback, in an isolated TEXO_HOME. No user credentials
    /// or running sessions are involved. This catches successful vault sync with an unchanged UI.
    @MainActor
    static func failureRun() -> Bool {
        let root = ProbeSupport.claimProbeRoot("sync-failure")
        defer { ProbeSupport.releaseProbeRoot(root) }
        guard let server = SyncServer.start() else { return false }
        defer { server.stop() }
        var ok = true
        func check(_ passed: Bool, _ what: String) { print(passed ? "✓ \(what)" : "✗ \(what)"); ok = ok && passed }
        let device = Device(server: server)
        let lookup = EndpointLookup()
        let coordinator = SyncCoordinator(vault: device.vault, endpointLookup: { await lookup.resolve() })
        coordinator.configure(server: server.baseURL)
        runAsync { await coordinator.signUp(email: "failure-\(UUID())@example.com", password: "isolated failure fixture") }
        check(coordinator.account != nil, "隔离账号已注册")

        let collectedKey = WebCredentialKey(profile: nil, scheme: "https", host: "collected.example", port: 443, realm: "test")
        let triggerKey = WebCredentialKey(profile: nil, scheme: "https", host: "trigger.example", port: 443, realm: "test")
        var didCollect = false
        var automaticCompleted = false
        coordinator.onCollectWorkspaces = {
            guard !didCollect else { return }
            didCollect = true
            device.vault.save(WebCredential(user: "fixture", password: "collected during sync"), for: collectedKey)
        }
        coordinator.onVaultChanged = { _ in if didCollect { automaticCompleted = true } }
        device.vault.save(WebCredential(user: "fixture", password: "start debounce"), for: triggerKey)
        let automaticDeadline = Date().addingTimeInterval(8)
        while !automaticCompleted, Date() < automaticDeadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        check(didCollect && automaticCompleted, "同步收集触发本地变化时，自动同步仍能完成")
        if case .idle = coordinator.state { check(true, "本地变化没有把正在执行的请求取消成失败") }
        else { check(false, "本地变化没有把正在执行的请求取消成失败") }
        let observer = Device(server: server)
        let testEmail = coordinator.account ?? "missing@example.com"
        runAsync { try? await observer.engine.login(email: testEmail, password: "isolated failure fixture") }
        check(observer.vault.credential(for: collectedKey)?.password == "collected during sync",
              "自动同步期间新增的条目已到达另一台隔离设备")
        coordinator.onCollectWorkspaces = nil
        coordinator.onVaultChanged = nil

        let huge = WebCredentialKey(profile: nil, scheme: "https", host: "oversize.example", port: 443, realm: "test")
        device.vault.save(WebCredential(user: "fixture", password: String(repeating: "x", count: 4_800_000)), for: huge)
        var collected = 0
        coordinator.onCollectWorkspaces = {
            collected += 1
            Task { await coordinator.syncNow() }
        }
        runAsync { await coordinator.syncNow() }
        if case .failed = coordinator.state { check(true, "容量拒绝显示失败状态") }
        else { check(false, "容量拒绝显示失败状态") }
        let deadline = Date().addingTimeInterval(3.5)
        while Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
        check(collected == 1, "失败后清掉排队重跑，未形成连续同步循环")
        if case .failed = coordinator.state { check(true, "失败提示保持可见") }
        else { check(false, "失败提示保持可见") }
        coordinator.onCollectWorkspaces = nil
        device.vault.remove(huge)
        runAsync { await coordinator.syncNow() }
        if case .idle = coordinator.state { check(true, "移除超限载荷后手动同步恢复") }
        else { check(false, "移除超限载荷后手动同步恢复") }
        let originalHosts = device.vault.syncedRemotes().filter { $0.desktop == true }.map(\.host).sorted()
        lookup.paused = true
        let pending = Task { @MainActor in await coordinator.syncNow() }
        let suspended = ProbeSupport.waitFor(timeout: 2) { lookup.pending != nil }
        check(suspended, "协调层等待本机地址查询，不同步阻塞主线程")
        var heartbeat = false
        DispatchQueue.main.async { heartbeat = true }
        check(ProbeSupport.waitFor(timeout: 1) { heartbeat }, "地址查询挂起时主线程心跳仍执行")
        coordinator.configure(server: nil)
        lookup.pending?.resume(returning: .init(target: "stale-probe.invalid", resolved: nil))
        lookup.pending = nil
        runAsync { await pending.value }
        check(device.vault.syncedRemotes().filter { $0.desktop == true }.map(\.host).sorted() == originalHosts,
              "切换配置后迟到查询不会覆盖本机地址")
        check(coordinator.state == .off && coordinator.account == nil,
              "迟到查询不会把关闭的同步重新置为运行状态")
        return ok
    }

    @MainActor
    static func workspaceRun() -> Bool {
        let root = ProbeSupport.claimProbeRoot("workspace-sync")
        defer { ProbeSupport.releaseProbeRoot(root) }
        // Prevent the legacy layout migration from reading the user's old app data.
        WorkspacesStore.save(Workspaces())
        guard let server = SyncServer.start() else { print("✗ Unable to start sync server"); return false }
        defer { server.stop() }
        var ok = true
        func check(_ passed: Bool, _ what: String) {
            print(passed ? "✓ \(what)" : "✗ \(what)")
            ok = ok && passed
        }
        let source = Device(server: server)
        let identity = WorkspaceSyncIdentity(machine: "mac-source",
            remoteMachines: ["receiving": MachineIdentity.relayName()])
        var layout = SidebarLayout()
        layout.folders = [.init(id: "parent", name: "项目", cwd: "/Users/source/project"),
                          .init(id: "child", name: "任务", parent: "parent", order: 1),
                          .init(id: "empty", name: "空分组", order: 2)]
        layout.placement["abc123"] = "child"
        var original = Workspaces(list: [.init(id: "shared", name: "源工作区", layout: layout,
            members: ["abc123"], cwd: "/Users/source/work")])
        source.vault.putRemote(.init(name: "sync-source", host: "relay:mac-source", texoHome: nil,
            auto: false, relayName: "mac-source", desktop: true))
        var before = WorkspaceSyncProjection(original, identity: identity)
        source.vault.publishWorkspaces(before, previous: nil, writer: identity.machine)
        let email = "workspace-\(UUID().uuidString)@example.com", password = "isolated workspace test"
        guard run("源 Mac 注册", { try await source.engine.register(email: email, password: password) }) else { return false }

        let model = WorkspaceModel()
        model.settings.syncServer = server.baseURL.absoluteString
        guard let brokerPath = ProbeSupport.locate("texo-broker") else {
            print("✗ 找不到工作区同步自检所需的 texo-broker")
            return false
        }
        let directory = URL(fileURLWithPath: brokerPath).deletingLastPathComponent()
        runAsync { await model.connectLocal(toolDirectory: directory, useEngineServices: true) }
        guard model.brokerLink == .connected else { print("✗ 隔离 Core 未连接"); return false }
        runAsync { await model.sync.signIn(email: email, password: password) }
        check(model.sync.account != nil, "目标 Mac 已登录")
        check(model.workspaces["shared"]?.name == "源工作区", "登录同步的回调把源 workspace 放进桌面模型")
        check(model.workspaces.list.count == 1, "新 Mac 的空默认 workspace 不制造共享副本")
        check(model.workspaces["shared"]?.layout.folder("child")?.parent == "parent", "group 层级同步到桌面")
        check(model.workspaces["shared"]?.layout.folder("empty") != nil, "没有会话的空 group 也同步")
        check(ProbeSupport.waitFor { model.workspaces["shared"]?.layout.placement["sync-source/abc123"] == "child" }, "broker 尚未回报会话也保留远端归属")
        check(model.workspaces["shared"]?.cwd == nil, "源机器目录没有误写成目标本机目录")
        model.workspaces.updateLayout(of: "shared") { $0.placement["sync-source/abc123"] = "empty" }
        model.workspaces.rename("shared", to: "接收端改名")
        model.workspaces.setCwd("/Users/receiving/work", for: "shared")
        var landed = false
        let deadline = Date().addingTimeInterval(10)
        while !landed, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
            _ = run("源端拉取", { try await source.engine.sync() })
            let peer = source.vault.syncedWorkspaces()?.applying(to: original, identity: identity)["shared"]
            landed = peer?.name == "接收端改名" && peer?.layout.placement["abc123"] == "empty"
        }
        check(landed, "桌面编辑触发防抖自动上传，源 Mac 收到新名称和 tab 分组")
        if let projection = source.vault.syncedWorkspaces() {
            original = projection.applying(to: original, identity: identity)
            check(original["shared"]?.cwd == "/Users/source/work", "源 Mac 保留自己的本机目录")
            check(original["shared"]?.remoteCwds?["receiving"] == "/Users/receiving/work", "接收端目录按机器映射回源 Mac")
        }
        // Create a new member after login. No local edit, foreground switch or
        // manual pull on the receiving Mac should be needed to place it.
        before = WorkspaceSyncProjection(original, identity: identity)
        _ = original.adopt("newtab", into: "shared")
        original.updateLayout(of: "shared") { $0.placement["newtab"] = "child" }
        func uploadEdit(from previous: WorkspaceSyncProjection, to current: Workspaces) -> Bool {
            let updated = WorkspaceSyncProjection(current, identity: identity)
            return run("源端保存并上传布局编辑") {
                try source.vault.recordWorkspaceEdit(from: previous, to: updated, writer: identity.machine)
                try await source.engine.sync()
            }
        }
        guard uploadEdit(from: before, to: original) else { return false }
        func hasNewTab(_ value: Workspaces?) -> Bool {
            guard let workspace = value?["shared"] else { return false }
            return workspace.members.contains("sync-source/newtab") && workspace.layout.placement["sync-source/newtab"] == "child"
        }
        check(ProbeSupport.waitFor(timeout: 45) { hasNewTab(model.workspaces) }, "已连接 Core 时，接收端自动将新 tab 放入源分组")
        check(ProbeSupport.flushWorkspaceWrites(model) && hasNewTab(WorkspacesStore.load()), "自动接收的 tab 归属保存到本机布局")
        before = WorkspaceSyncProjection(original, identity: identity)
        original.updateLayout(of: "shared") { _ = $0.removeFolder("child") }
        guard uploadEdit(from: before, to: original) else { return false }
        runAsync { await model.sync.syncNow() }
        check(ProbeSupport.waitFor { model.workspaces["shared"]?.layout.folder("child") == nil }, "源 Mac 的 group 删除应用到桌面")
        runAsync { await model.sync.signOut() }
        return ok
    }

    ///
    @MainActor
    @discardableResult
    private static func run(
        _ what: String, _ work: @escaping @Sendable () async throws -> Void
    ) -> Bool {
        var failure: (any Error)?
        var done = false
        Task { @MainActor in
            do { try await work() } catch { failure = error }
            done = true
        }
        let deadline = Date().addingTimeInterval(30)
        while !done, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        if let failure {
            print("✗ \(what)失败：\(failure)")
            return false
        }
        if !done {
            print("✗ \(what)超时")
            return false
        }
        return true
    }

    @MainActor
    private static func runAsync(_ work: @escaping @Sendable () async -> Void) {
        var done = false
        Task { @MainActor in
            await work()
            done = true
        }
        let deadline = Date().addingTimeInterval(30)
        while !done, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }
}

///
private final class ReceivedBytes: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64 = 0

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        let received = metrics.transactionMetrics
            .reduce(Int64(0)) { $0 + $1.countOfResponseBodyBytesReceived }
        lock.lock()
        total += received
        lock.unlock()
    }

    var received: Int {
        lock.lock()
        defer { lock.unlock() }
        return Int(total)
    }

    func reset() {
        lock.lock()
        total = 0
        lock.unlock()
    }
}

private final class SyncServer {
    let baseURL: URL
    let process: Process?
    private let home: URL?

    private init(baseURL: URL, process: Process?, home: URL?) {
        self.baseURL = baseURL
        self.process = process
        self.home = home
    }

    ///
    @MainActor
    static func start() -> SyncServer? {
        //
        if let explicit = ProcessInfo.processInfo.environment["TEXO_SYNC_URL"],
           let url = URL(string: explicit)
        {
            //
            //
            let host = url.host ?? ""
            guard host == "127.0.0.1" || host == "::1" || host == "localhost" else {
                print("✗ TEXO_SYNC_URL 指向 \(host)，不是本机。")
                print("  这套自检会注册账号、推密文，而且不会清理 —— 不该对生产跑。")
                print("  要验线上服务，用 TEXO_PROBE=synccheck（只读，不写任何东西）。")
                return nil
            }
            print("  用现成的服务：\(url)")
            return SyncServer(baseURL: url, process: nil, home: nil)
        }
        guard let binary = locate() else { return nil }
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-sync-probe-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)

        let port = 30000 + Int(ProcessInfo.processInfo.processIdentifier % 20000)
        let process = Process()
        process.executableURL = binary
        process.environment = [
            "COAI_SYNC_BIND": "127.0.0.1:\(port)",
            "COAI_SYNC_DB": "sqlite://\(home.path)/probe.db",
            "RUST_LOG": "warn",
            "COAI_SYNC_RATE_LIMIT": "off",
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }

        let baseURL = URL(string: "http://127.0.0.1:\(port)")!
        let server = SyncServer(baseURL: baseURL, process: process, home: home)
        guard server.waitUntilReady() else {
            server.stop()
            return nil
        }
        return server
    }

    ///
    @MainActor
    private func waitUntilReady() -> Bool {
        let client = SyncClient(baseURL: baseURL)
        let outcome = Outcome()
        let deadline = Date().addingTimeInterval(15)
        Task { @MainActor in
            while Date() < deadline {
                if (try? await client.health()) != nil {
                    outcome.ready = true
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        while !outcome.ready, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return outcome.ready
    }

    @MainActor
    private final class Outcome {
        var ready = false
    }

    private static func locate() -> URL? {
        guard let explicit = ProcessInfo.processInfo.environment["TEXO_SYNC_BIN"], !explicit.isEmpty else {
            return nil
        }
        let url = URL(fileURLWithPath: explicit).standardizedFileURL
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    func stop() {
        process?.terminate()
        if let home { try? FileManager.default.removeItem(at: home) }
    }
}
