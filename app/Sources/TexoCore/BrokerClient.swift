import Foundation

///
public final class BrokerClient: GitRunning, @unchecked Sendable {
    public enum ClientError: Error {
        case brokerUnavailable(String)
        case brokerVersionMismatch(String)
        case unexpectedResponse(String)
        case failed(String)
    }

    private let socket: UnixSocket
    private let lock = NSLock()
    private var buffer = LineBuffer()
    private var seq: UInt64 = 0
    private var pending: [UInt64: CheckedContinuation<BrokerResponse, Error>] = [:]
    private var runtimePending: [UInt64: CheckedContinuation<Data, Error>] = [:]
    private var runtimeFrames=RuntimeDraftFrames()
    private var runtimeReplyThrough:UInt64=0
    private var runtimeProofSupported:Bool?
    private var cachedIdentity: (build: String, pid: UInt32, exe: String?, features: [String])?
    private var cachedCreationScope: String?

    private init(socket: UnixSocket) {
        self.socket = socket
        socket.startReading(
            onData: { [weak self] data in self?.ingest(data) },
            onClose: { [weak self] in self?.failAllPending() }
        )
    }

    ///
    ///
    ///
    ///
    ///
    public static func connect(
        toolDirectory: URL?,
        currentBuild: String = Build.coreSHA,
        onDiskCoreBuild: String? = nil
    ) async throws -> BrokerClient {
        let resolvedOnDiskBuild = onDiskCoreBuild ?? (toolDirectory == nil ? Build.onDiskCoreSHA() : nil)
        if let diskBuild = resolvedOnDiskBuild,
           !Build.compatible(diskBuild, currentBuild)
        {
            throw ClientError.brokerVersionMismatch(
                """
                磁盘上的 texo 已更新到 \(diskBuild)，而当前运行中的界面进程仍是 \(currentBuild)。
                请退出并重新打开 texo，未停止正在运行的本机 core。
                """
            )
        }

        let path = Paths.brokerSocket()
        if let socket = try? UnixSocket(path: path, label: "ctx.broker") {
            let existing = BrokerClient(socket: socket)
            if let identity = await existing.identify(),
               Build.compatible(identity.build, currentBuild)
            {
                return existing
            }
            try await existing.retire(currentBuild: currentBuild)
        }

        try lazyStart(toolDirectory: toolDirectory)

        for _ in 0 ..< 200 {
            if let socket = try? UnixSocket(path: path, label: "ctx.broker") {
                let client = BrokerClient(socket: socket)
                if let identity = await client.identify(),
                   !Build.compatible(identity.build, currentBuild)
                {
                    client.close()
                    throw ClientError.brokerVersionMismatch(
                        """
                        刚拉起来的 broker 报的是 \(identity.build)，而这个 app 是 \(currentBuild)。
                        说明起来的不是这个 bundle 里的 texo-broker。
                        看看 \(identity.exe ?? "（它没报路径）")。
                        """
                    )
                }
                return client
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        throw ClientError.brokerUnavailable(
            "拉起 broker 之后等了 2 秒还连不上 \(path)。看看 \(Paths.logDir())/broker.log"
        )
    }

    /// A unified headless owner only attaches to the Main-owned Core. It never
    /// retires a mismatched broker or launches another writer on an unknown root.
    public static func connectExisting(currentBuild:String) async throws -> BrokerClient {
        let client=try BrokerClient(socket:UnixSocket(path:Paths.brokerSocket(),label:"ctx.business-core"))
        guard let identity=await client.identify(),currentBuild != "unknown",identity.build==currentBuild else {
            client.close()
            throw ClientError.brokerUnavailable("Core 来源/版本尚未确认，未启动替代 broker")
        }
        return client
    }

    ///
    ///
    ///
    ///
    ///
    public static func connect(toRemote socket: String) async throws -> BrokerClient {
        guard let unix = try? UnixSocket(path: socket, label: "ctx.remote") else {
            throw ClientError.brokerUnavailable(
                "连不上 \(socket)。隧道还没通 —— 本机 broker 会自己重连，也可以手动：texo remote on <名字>"
            )
        }
        return BrokerClient(socket: unix)
    }

    ///
    public func identify() async -> (build: String, pid: UInt32, exe: String?, features: [String])? {
        guard let response = try? await request(.hello),
              case let .hello(build, pid, exe, features) = response
        else { return nil }
        let identity = (build, pid, exe, features)
        lock.withLock { cachedIdentity = identity }
        return identity
    }

    public func cachedIdentify() async -> (build: String, pid: UInt32, exe: String?, features: [String])? {
        if let identity = lock.withLock({ cachedIdentity }) { return identity }
        return await identify()
    }

    public func creationScope() async throws -> String {
        if let scope = lock.withLock({ cachedCreationScope }), !scope.isEmpty { return scope }
        guard case let .creationScope(scope) = try await request(.creationScope), !scope.isEmpty else {
            throw ClientError.failed("来源 Core 未确认创建身份；尚未发起创建")
        }
        lock.withLock { cachedCreationScope = scope }
        return scope
    }

    ///
    ///
    ///
    ///
    ///
    private func retire(currentBuild: String) async throws {
        let identity = await identify()
        let pid = socket.peerPID() ?? identity.map { pid_t($0.pid) }
        _ = try? await request(.shutdown)
        socket.close()

        let path = Paths.brokerSocket()
        for tick in 0 ..< 500 {
            let socketGone = !FileManager.default.fileExists(atPath: path)
            let processGone = pid.map { kill($0, 0) != 0 } ?? true
            if socketGone, processGone { return }
            if tick == 100, let pid {
                kill(pid, SIGTERM)
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        throw ClientError.brokerUnavailable(
            """
            旧 broker（\(identity.map { "\($0.build) " } ?? "版本报不出来 ")\
            \(pid.map { "pid \($0)" } ?? "pid 也查不到")）请了 5 秒、SIGTERM 也发了，\
            还占着 \(path)。
            它和这个 app（\(currentBuild)）不是同一版，接着用就是「UI 新、core 旧」。
            手动停掉它再开：kill -9 \(pid.map { String($0) } ?? "<它的 pid>")。
            """
        )
    }

    private static func lazyStart(toolDirectory: URL?) throws {
        let ctx = (toolDirectory ?? Bundle.main.executableURL?.deletingLastPathComponent())?
            .appendingPathComponent("texo")
        guard let ctx, FileManager.default.isExecutableFile(atPath: ctx.path) else {
            throw ClientError.brokerUnavailable("Can't find the texo executable (it should be next to the app)")
        }
        let process = Process()
        process.executableURL = ctx
        process.arguments = ["ls"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
    }


    public func request(_ req: BrokerRequest, timeout: TimeInterval? = nil) async throws -> BrokerResponse {
        let mySeq: UInt64 = lock.synchronized {
            seq += 1
            return seq
        }
        let payload = try JSONSerialization.data(withJSONObject: req.json(seq: mySeq))

        return try await withCheckedThrowingContinuation { continuation in
            lock.synchronized { pending[mySeq] = continuation }
            if let timeout {
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self else { return }
                    let waiting = self.lock.synchronized { self.pending.removeValue(forKey: mySeq) }
                    waiting?.resume(throwing: ClientError.failed("Texo Core 回复超时"))
                }
            }
            do {
                try socket.write(payload + Data("\n".utf8))
            } catch {
                let waiting = lock.synchronized { pending.removeValue(forKey: mySeq) }
                waiting?.resume(throwing: error)
            }
        }
    }

    ///
    public func sessions(includeArchived: Bool = true) async throws -> [Session] {
        guard case let .sessions(list) = try await request(
            .listSessions(includeArchived: includeArchived)
        ) else {
            throw ClientError.unexpectedResponse("期望 sessions")
        }
        return list
    }

    ///
    public func listDir(_ path: String = "") async throws -> DirListing {
        guard case let .dir(listing) = try await request(.listDir(path: path)) else {
            throw ClientError.unexpectedResponse("期望 dir")
        }
        return listing
    }

    ///
    public func runGit(
        _ args: [String], in cwd: String
    ) async throws -> (stdout: String, code: Int32, truncated: Bool) {
        guard case let .git(stdout, _, code, truncated) = try await request(
            .runGit(cwd: cwd, args: args)
        ) else {
            throw ClientError.unexpectedResponse("期望 git")
        }
        return (stdout, code, truncated)
    }

    ///
    public func pathsExist(_ paths: [String]) async throws -> [Bool] {
        guard case let .exists(flags) = try await request(.pathsExist(paths: paths)) else {
            throw ClientError.unexpectedResponse("期望 exists")
        }
        guard flags.count == paths.count else {
            return paths.map { _ in true }
        }
        return flags
    }

    /// Existing connection only. The typed enum contains finite reads and a
    /// feature query; no connect/lazyStart/attach/input path is reachable.
    private func runtimeDraftRequest(_ request:RuntimeDraftRead.Request) async throws -> Data {
        let number:UInt64?=lock.synchronized {guard seq<UInt64.max else {return nil};seq+=1;return seq}
        guard let number else {throw ClientError.unexpectedResponse("Core只读请求序号已耗尽")}
        let payload=try request.encoded(sequence:number)
        return try await withCheckedThrowingContinuation {continuation in
            let admitted=lock.synchronized {
                guard runtimePending.count<128 else {return false}
                runtimePending[number]=continuation;runtimeReplyThrough=max(runtimeReplyThrough,number)
                return true
            }
            guard admitted else {continuation.resume(throwing:ClientError.unexpectedResponse("Core只读请求正在核对，请保留原请求"));return}
            DispatchQueue.global().asyncAfter(deadline:.now()+10) {[weak self] in
                guard let self else {return}
                let waiting=self.lock.synchronized {self.runtimePending.removeValue(forKey:number)}
                waiting?.resume(throwing:ClientError.failed("原Core只读查询超时；草稿与原请求尚未确认"))
            }
            do {try socket.write(payload)}catch {
                let waiting=lock.synchronized {runtimePending.removeValue(forKey:number)}
                waiting?.resume(throwing:error)
            }
        }
    }
    public func runtimeDraftSnapshot() async throws -> RuntimeDraftRead.Snapshot {
        try RuntimeDraftRead.decodeSnapshot(await runtimeDraftRequest(.sessions))
    }
    public func runtimeDraftHistory(origin:RuntimeDraftRead.Origin,epoch:String?) async throws -> RuntimeDraftRead.History? {
        try RuntimeDraftRead.decodeHistory(await runtimeDraftRequest(.history(origin:origin,epoch:epoch)),expected:origin)
    }
    /// Finite existing-connection read of the same original Core journal. The
    /// scalar result observes an approval outcome, never an input UUID receipt.
    public func nativeApprovalHistory(origin:RuntimeDraftRead.Origin,epoch:String,before:UInt64?=nil) async throws -> NativeAgentApproval.Page? {
        try NativeAgentApproval.Page.decode(await runtimeDraftRequest(.history(origin:origin,epoch:epoch,before:before)),expected:origin)
    }
    public func nativeStopHistory(origin:RuntimeDraftRead.Origin,epoch:String) async throws -> NativeAgentStop.Page? {
        try NativeAgentStop.Page.decode(await runtimeDraftRequest(.history(origin:origin,epoch:epoch)),expected:origin)
    }
    public func nativeQuestionHistory(origin:RuntimeDraftRead.Origin,epoch:String,before:UInt64?=nil) async throws -> NativeAgentQuestion.Page? {
        try NativeAgentQuestion.Page.decode(await runtimeDraftRequest(.history(origin:origin,epoch:epoch,before:before)),expected:origin)
    }
    /// Same live Core object/socket only; old/missing capability is not a
    /// zero baseline and never falls back to a full history or an input path.
    public func runtimeDraftProof(origin:RuntimeDraftRead.Origin,query:RuntimeDraftRead.ProofQuery) async throws -> RuntimeDraftRead.ProofRead {
        let supported:Bool
        if let known=lock.synchronized({runtimeProofSupported}) {supported=known}
        else {
            supported=try RuntimeDraftRead.decodeProofFeature(await runtimeDraftRequest(.proofFeatures))
            lock.synchronized {runtimeProofSupported=supported}
        }
        guard supported else {throw ClientError.unexpectedResponse("原Core未提供有界草稿核对；草稿与原请求尚未确认")}
        return try RuntimeDraftRead.decodeProof(await runtimeDraftRequest(.proof(origin:origin,query:query)),expected:origin,query:query)
    }

    public func close() { socket.close() }


    private func ingest(_ data: Data) {
        let (lines,replies):([String],[RuntimeDraftFrames.Reply]) = lock.synchronized {
            let result=runtimeFrames.ingest(data,boundedThrough:runtimeReplyThrough,legacyPending:Set(pending.keys))
            buffer.append(result.legacy)
            return (buffer.takeLines(),result.replies)
        }
        for reply in replies {
            let waiting=lock.synchronized {runtimePending.removeValue(forKey:reply.sequence)}
            switch reply.result {
            case .success(let bytes):waiting?.resume(returning:bytes)
            case .failure:waiting?.resume(throwing:ClientError.unexpectedResponse("原Core只读回复超过8MiB，尚未确认"))
            }
        }
        for line in lines {
            guard let message = try? BrokerDecoder.decode(line: line) else { continue }
            guard case let .response(seq, response) = message else { continue }
            if seq==nil,case let .error(message)=response {
                let raw:CheckedContinuation<Data,Error>?=lock.synchronized {
                    guard let number=runtimePending.keys.min(),pending.keys.min().map({number<$0}) ?? true else {return nil}
                    return runtimePending.removeValue(forKey:number)
                }
                if let raw {raw.resume(throwing:ClientError.failed(message));continue}
            }
            let continuation: CheckedContinuation<BrokerResponse, Error>? = lock.synchronized {
                //
                //
                guard let seq else {
                    return pending.keys.min().flatMap { pending.removeValue(forKey: $0) }
                }
                return pending.removeValue(forKey: seq)
            }
            if case let .error(message) = response {
                continuation?.resume(throwing: ClientError.failed(message))
            } else {
                continuation?.resume(returning: response)
            }
        }
    }

    private func takeLines() -> [String] {
        buffer.takeLines()
    }

    private func failAllPending() {
        let (waiting,raw):([CheckedContinuation<BrokerResponse, Error>],[CheckedContinuation<Data,Error>]) = lock.synchronized {
            let all=Array(pending.values),reads=Array(runtimePending.values)
            pending.removeAll();runtimePending.removeAll()
            return (all,reads)
        }
        for continuation in raw {continuation.resume(throwing:ClientError.brokerUnavailable("broker 断开了"))}
        for continuation in waiting {
            continuation.resume(throwing: ClientError.brokerUnavailable("broker 断开了"))
        }
    }
}

// MARK: - M3 Engine IPC (Layout / Settings / Sync)

public extension BrokerClient {
    func engineWorkspacesLoad() async throws -> (workspaces: Workspaces?, revision: UInt64) {
        guard case let .engineWorkspaces(data, rev) = try await request(.engineWorkspacesLoad) else {
            throw ClientError.unexpectedResponse("期望 engine_workspaces")
        }
        let decoded = try data.map { try JSONDecoder().decode(Workspaces.self, from: $0) }
        return (decoded, rev)
    }

    @discardableResult
    func engineWorkspacesSave(
        _ workspaces: Workspaces,
        intentionallyRemovedFolders: Set<String> = []
    ) async throws -> UInt64 {
        let data = try JSONEncoder().encode(workspaces)
        guard case let .engineWorkspaces(_, rev) = try await request(
            .engineWorkspacesSave(
                workspacesJSON: data,
                intentionallyRemovedFolders: Array(intentionallyRemovedFolders).sorted()
            )
        ) else {
            throw ClientError.unexpectedResponse("期望 engine_workspaces")
        }
        return rev
    }

    /// Synchronous bridge exclusively for `WorkspacePersistence`'s background serial queue.
    @discardableResult
    func engineWorkspacesSaveSync(
        _ workspaces: Workspaces,
        intentionallyRemovedFolders: Set<String> = []
    ) throws -> UInt64 {
        let box = ResultBox<UInt64>()
        let sem = DispatchSemaphore(value: 0)
        Task.detached(priority: .utility) {
            do {
                let rev = try await self.engineWorkspacesSave(
                    workspaces,
                    intentionallyRemovedFolders: intentionallyRemovedFolders
                )
                box.set(.success(rev))
            } catch {
                box.set(.failure(error))
            }
            sem.signal()
        }
        if sem.wait(timeout: .now() + 15) == .timedOut {
            throw ClientError.brokerUnavailable("等待本机 Engine 保存布局超时")
        }
        return try box.get()
    }

    func engineLayoutCommand(_ command: [String: Any]) async throws -> (value: Data, revision: UInt64) {
        let data = try JSONSerialization.data(withJSONObject: command)
        guard case let .engineLayout(value, rev) = try await request(.engineLayoutCommand(requestJSON: data)) else {
            throw ClientError.unexpectedResponse("期望 engine_layout")
        }
        return (value, rev)
    }

    func engineSettingsGet() async throws -> (value: Data, revision: UInt64) {
        guard case let .engineSettings(value, rev) = try await request(.engineSettingsGet) else {
            throw ClientError.unexpectedResponse("期望 engine_settings")
        }
        return (value, rev)
    }

    func engineSettingsPatch(_ patch: [String: Any]) async throws -> (value: Data, revision: UInt64) {
        let data = try JSONSerialization.data(withJSONObject: patch)
        guard case let .engineSettings(value, rev) = try await request(.engineSettingsPatch(patchJSON: data)) else {
            throw ClientError.unexpectedResponse("期望 engine_settings")
        }
        return (value, rev)
    }

    func engineSyncStatus() async throws -> EngineSyncState {
        guard case let .engineSync(status) = try await request(.engineSyncStatus) else {
            throw ClientError.unexpectedResponse("期望 engine_sync")
        }
        return status
    }

    func engineSyncNow(reason: String? = nil) async throws -> EngineSyncState {
        guard case let .engineSync(status) = try await request(.engineSyncNow(reason: reason)) else {
            throw ClientError.unexpectedResponse("期望 engine_sync")
        }
        return status
    }

    func engineSyncReload() async throws -> EngineSyncState {
        guard case let .engineSync(status) = try await request(.engineSyncReload) else {
            throw ClientError.unexpectedResponse("期望 engine_sync")
        }
        return status
    }
}

private final class ResultBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    func set(_ value: Result<T, Error>) {
        lock.lock(); defer { lock.unlock() }
        result = value
    }
    func get() throws -> T {
        lock.lock(); defer { lock.unlock() }
        guard let result else {
            throw BrokerClient.ClientError.brokerUnavailable("本机 Engine 未返回结果")
        }
        return try result.get()
    }
}

public final class BrokerEventStream: @unchecked Sendable {
    private let socket: UnixSocket
    private let lock = NSLock()
    private var buffer = LineBuffer()

    public let events: AsyncStream<BrokerEvent>
    private let continuation: AsyncStream<BrokerEvent>.Continuation

    public init(path: String? = nil) throws {
        let socket = try UnixSocket(
            path: path ?? Paths.brokerSocket(), label: "ctx.broker.events"
        )
        self.socket = socket
        (events, continuation) = AsyncStream.makeStream(of: BrokerEvent.self)

        let box = Box(self)
        socket.startReading(
            onData: { data in box.value?.ingest(data) },
            onClose: { box.value?.continuation.finish() }
        )
        try socket.write(Data("{\"seq\":0,\"req\":\"subscribe\",\"git_changes\":true}\n".utf8))
    }

    private func ingest(_ data: Data) {
        let lines: [String] = lock.synchronized {
            buffer.append(data)
            return buffer.takeLines()
        }
        for line in lines {
            if case let .event(event) = try? BrokerDecoder.decode(line: line) {
                continuation.yield(event)
            }
        }
    }

    public func close() {
        socket.close()
        continuation.finish()
    }

    deinit { close() }
}

private final class Box<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
    init(_ value: T) { self.value = value }
}
