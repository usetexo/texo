import TexoCore
import Foundation

///
///    See [`reconnectScenario`].
///
/// ```sh
/// cargo build && swift build --package-path app
/// TEXO_PROBE=broker app/.build/debug/Context
/// ```
///
///
///
///
enum BrokerProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        guard let toolDir = locateToolDirectory() else {
            print("✗ 找不到 texo / texo-broker，先 cargo build")
            return false
        }

        let root = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(root) }

        let outcome = Outcome()
        Task { @MainActor in
            outcome.result = await scenario(toolDir: toolDir, check: check)
            outcome.done = true
        }
        let deadline = Date().addingTimeInterval(150)
        while !outcome.done, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        guard outcome.done else {
            print("✗ 自检 150 秒没跑完，多半卡在某一步的等待上")
            return false
        }
        return ok && outcome.result
    }

    @MainActor
    private final class Outcome {
        var done = false
        var result = false
    }

    @MainActor
    private static func scenario(
        toolDir: URL,
        check: (Bool, String, @autoclosure () -> String) -> Void
    ) async -> Bool {
        guard let first = try? await BrokerClient.connect(toolDirectory: toolDir),
              let firstID = await first.identify()
        else {
            print("✗ 起不来第一个 broker")
            return false
        }
        check(true, "起得来 broker（\(firstID.build) pid \(firstID.pid)）", "")

        guard let again = try? await BrokerClient.connect(
            toolDirectory: toolDir, currentBuild: firstID.build
        ), let againID = await again.identify() else {
            print("✗ 同版重连失败")
            return false
        }
        check(againID.pid == firstID.pid, "版本一致时原样复用，不重起", "pid 从 \(firstID.pid) 变成 \(againID.pid)")

        guard let session = try? await again.request(
            .createSession(command: ["sleep", "300"], cwd: "/tmp", title: "probe", login: false)
        ), case let .session(created) = session, case let .hosted(_, hostPID) = created.liveness
        else {
            print("✗ 建不出终端会话")
            return false
        }
        check(true, "会话起来了（\(created.id) host pid \(hostPID)）", "")
        check(
            created.hostBuild == firstID.build,
            "会话记下了「是哪一版起的」",
            "记的是 \(created.hostBuild ?? "nil")，broker 是 \(firstID.build)"
        )

        //
        let pretend = "deadbee"
        do {
            _ = try await BrokerClient.connect(toolDirectory: toolDir, currentBuild: pretend)
            check(false, "版本对不上时该报出来", "居然静悄悄地接受了")
            return false
        } catch {
            check(true, "版本对不上时不闷着往下走", "")
        }

        check(kill(pid_t(firstID.pid), 0) != 0, "旧 broker 真的退了", "pid \(firstID.pid) 还在")

        guard let third = try? await BrokerClient.connect(toolDirectory: toolDir),
              let thirdID = await third.identify()
        else {
            print("✗ 换掉之后连不上新 broker")
            return false
        }
        check(thirdID.pid != firstID.pid, "换上来的是另一个进程", "pid 还是 \(thirdID.pid)")

        guard let sessions = try? await third.sessions() else {
            print("✗ 新 broker 列不出会话")
            return false
        }
        guard let survivor = sessions.first(where: { $0.id == created.id }) else {
            check(false, "换 broker 不该弄丢会话", "\(created.id) 不见了，剩 \(sessions.count) 个")
            return false
        }
        check(true, "换 broker 之后会话还在", "")
        guard case let .hosted(_, survivorPID) = survivor.liveness else {
            check(false, "会话还该是活着的", "liveness 变成了 \(survivor.liveness)")
            return false
        }
        check(
            survivorPID == hostPID,
            "还是原来那个 host 进程，没被重开",
            "pid 从 \(hostPID) 变成 \(survivorPID)"
        )

        _ = try? await third.request(.closeSession(session: created.id))
        _ = try? await third.request(.shutdown)
        while FileManager.default.fileExists(atPath: Paths.brokerSocket()) {
            try? await Task.sleep(for: .milliseconds(10))
        }

        let reconnected = await reconnectScenario(toolDir: toolDir, check: check)
        let legacy = await legacyScenario(toolDir: toolDir, check: check)
        return reconnected && legacy
    }

    ///
    ///
    @MainActor
    private static func reconnectScenario(
        toolDir: URL,
        check: (Bool, String, @autoclosure () -> String) -> Void
    ) async -> Bool {
        ProbeSupport.linkToolsNextToExecutable(from: toolDir)

        let model = WorkspaceModel()
        await model.start()
        guard model.brokerLink.isConnected else {
            check(false, "app 连得上 broker", "\(model.brokerLink)｜\(model.connectionError ?? "")")
            model.stop()
            return false
        }
        check(true, "app 连上了 broker", "")
        check(model.banner == nil, "连着的时候底下不摆提示", model.banner ?? "")

        guard let client = try? await BrokerClient.connect(toolDirectory: toolDir),
              let identity = await client.identify()
        else {
            check(false, "问得出 broker 的 pid", "")
            model.stop()
            return false
        }
        let created: Session
        let hostPID: UInt32
        if case let .session(session)? = try? await client.request(
            .createSession(command: ["sleep", "300"], cwd: "/tmp", title: "reconnect", login: false)
        ), case let .hosted(_, pid) = session.liveness {
            created = session
            hostPID = pid
        } else {
            check(false, "建得出会话", "")
            model.stop()
            return false
        }
        let arrived = await waitFor { model.sessions.contains { $0.id == created.id } }
        check(arrived, "新会话通过广播进了 app 的列表", "列表里 \(model.sessions.count) 个")

        let placed = await waitFor { model.currentSessions.contains { $0.id == created.id } }
        check(placed, "而且落进了当前工作区，侧边栏上看得见",
              "当前工作区里 \(model.currentSessions.count) 个")


        model.setTemporary(true, session: created.id)
        await model.newSession(in: nil)
        if case let .session(fresh)? = model.selection.flatMap(DragPayload.init(text:)) {
            let ordered = model.rows.map(\.id)
            check(ordered.contains("s:" + created.id) && ordered.last == "s:" + fresh,
                  "从 app 新建的会话排在临时区末尾",
                  "排成了 \(ordered)，新的那个是 \(fresh)")
            check(model.scrollTarget == DragPayload.session(fresh).text,
                  "而且留下了「滚到这一行」的落点", model.scrollTarget ?? "什么都没留")
        } else {
            check(false, "从 app 新建的会话排在临时区末尾", "压根没建出来：\(model.connectionError ?? "")")
        }

        kill(pid_t(identity.pid), SIGTERM)

        let noticed = await waitFor { !model.brokerLink.isConnected }
        check(noticed, "broker 被打死之后 app 知道自己断了", "还写着 \(model.brokerLink)")
        check(model.banner != nil, "而且界面上说得出话", "底下什么都没摆")

        let recovered = await waitFor(timeout: 30) { model.brokerLink.isConnected }
        check(recovered, "app 自己连了回来，broker 也跟着起来了",
              "\(model.brokerLink)｜\(model.connectionError ?? "")")
        check(model.banner == nil, "接回来之后提示撤掉了", model.banner ?? "")

        let newName = "接回来之后还使得动"
        await model.rename(session: created.id, to: newName)
        let usable = await waitFor {
            model.sessions.first { $0.id == created.id }?.displayName == newName
        }
        check(usable, "接回来之后请求发得出去、广播回得来（改名走一个往返）",
              model.sessions.first { $0.id == created.id }?.displayName ?? "会话不见了")

        let survivor = model.sessions.first { $0.id == created.id }
        guard let survivor, case let .hosted(_, survivorPID) = survivor.liveness else {
            check(false, "重连之后会话还在、还活着",
                  survivor.map { "liveness 是 \($0.liveness)" } ?? "会话不见了")
            model.stop()
            return false
        }
        check(survivorPID == hostPID, "还是原来那个 host 进程，没被重开",
              "pid 从 \(hostPID) 变成 \(survivorPID)")

        await model.newSession(in: nil, on: "没有这台机器")
        let failure = model.feedback.items.last
        check(failure != nil, "操作失败保留可查看的状态", "没有错误记录")
        await model.newSession(in: nil, on: "没有这台机器")
        check(model.feedback.items.last?.id == failure?.id, "同源失败合并，不反复弹出", "生成重复错误")
        try? await Task.sleep(for: .seconds(11))
        check(model.feedback.items.last?.id == failure?.id, "未解决错误不因倒计时消失", "错误被计时清除")

        model.stop()
        if let fresh = try? await BrokerClient.connect(toolDirectory: toolDir) {
            _ = try? await fresh.request(.closeSession(session: created.id))
            _ = try? await fresh.request(.shutdown)
        }
        while FileManager.default.fileExists(atPath: Paths.brokerSocket()) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    @MainActor
    private static func waitFor(
        timeout: TimeInterval = 15, _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    ///
    ///
    /// ```sh
    /// ```
    ///
    @MainActor
    private static func legacyScenario(
        toolDir: URL,
        check: (Bool, String, @autoclosure () -> String) -> Void
    ) async -> Bool {
        guard let legacy = ProcessInfo.processInfo.environment["TEXO_PROBE_OLD_BROKER"] else {
            print("· 跳过「换掉一个连 hello 都不认识的旧 broker」——"
                + " 给 TEXO_PROBE_OLD_BROKER 指一份改动前的 texo-broker 才跑")
            return true
        }
        guard FileManager.default.isExecutableFile(atPath: legacy) else {
            check(false, "TEXO_PROBE_OLD_BROKER 指的东西跑不了", legacy)
            return false
        }

        let old = Process()
        old.executableURL = URL(fileURLWithPath: legacy)
        old.standardOutput = FileHandle.nullDevice
        old.standardError = FileHandle.nullDevice
        do { try old.run() } catch {
            check(false, "起不来那份旧 broker", "\(error)")
            return false
        }
        let oldPID = old.processIdentifier
        for _ in 0 ..< 200 where !FileManager.default.fileExists(atPath: Paths.brokerSocket()) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard FileManager.default.fileExists(atPath: Paths.brokerSocket()) else {
            check(false, "那份旧 broker 没绑上 socket", "pid \(oldPID)")
            return false
        }
        check(true, "旧 broker 占着 socket（pid \(oldPID)）", "")

        guard let client = try? await BrokerClient.connect(toolDirectory: toolDir),
              let identity = await client.identify()
        else {
            check(false, "该把旧 broker 换掉并连上新的", "连不上")
            return false
        }
        check(kill(oldPID, 0) != 0, "报不出版本的旧 broker 也换得掉", "pid \(oldPID) 还在")
        check(true, "换上来的新 broker 答得出版本（\(identity.build)）", "")

        _ = try? await client.request(.shutdown)
        return true
    }

    private static func locateToolDirectory() -> URL? {
        var candidates: [String] = []
        if let dir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(dir.path)
        }
        let cwd = FileManager.default.currentDirectoryPath
        candidates.append("\(cwd)/target/debug")
        candidates.append("\(cwd)/../target/debug")
        return candidates
            .first {
                FileManager.default.isExecutableFile(atPath: "\($0)/texo")
                    && FileManager.default.isExecutableFile(atPath: "\($0)/texo-broker")
            }
            .map { URL(fileURLWithPath: $0) }
    }
}
