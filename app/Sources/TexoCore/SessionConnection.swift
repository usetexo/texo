import Foundation

///
public enum HostOutputKind: Sendable {
    case output
    case restore
    case history
}

///
public enum ShellCommandPasteResult: Equatable, Sendable {
    case accepted
    case refused
    /// The socket closed or acknowledgement was lost. Never replay automatically.
    case unconfirmed
}

public final class SessionConnection: @unchecked Sendable {
    public enum RequestError: Error { case pasteAlreadyPending }
    private var pasteGeneration: UInt64 = 0
    private var pendingPaste: (generation: UInt64, completion: @Sendable (ShellCommandPasteResult) -> Void)?
    public typealias OnOutput = @Sendable (Data, HostOutputKind) -> Void
    public typealias OnExit = @Sendable (Int32) -> Void

    private let socket: UnixSocket
    private let lock = NSLock()
    /// Raw input and guarded requests enter the same FIFO before touching the socket.
    private let inputWrites = DispatchQueue(label: "texo.session.input", autoreleaseFrequency: .workItem)
    private var decoder = HostFrameDecoder()
    private var detached = false
    private var lastSize: (cols: UInt16, rows: UInt16)?
    ///
    private var handshake: Data?

    ///
    public convenience init(
        target: AttachTarget,
        agentSync: AgentSyncRequest? = nil,
        onOutput: @escaping OnOutput,
        onExit: @escaping OnExit,
        onClose: @escaping @Sendable () -> Void = {},
        onError: @escaping @Sendable (String) -> Void = { _ in }
    ) throws {
        switch target {
        case let .direct(socket):
            try self.init(
                socketPath: socket, onOutput: onOutput, onExit: onExit, onClose: onClose
            )
        case let .viaBroker(socket, session):
            try self.init(
                socketPath: socket, attaching: session,
                onOutput: onOutput, onExit: onExit, onClose: onClose, onError: onError, agentSync: agentSync
            )
        }
    }

    public init(
        socketPath: String,
        attaching session: String? = nil,
        onOutput: @escaping OnOutput,
        onExit: @escaping OnExit,
        onClose: @escaping @Sendable () -> Void = {},
        onError: @escaping @Sendable (String) -> Void = { _ in },
        agentSync: AgentSyncRequest? = nil
    ) throws {
        socket = try UnixSocket(path: socketPath, label: session == nil ? "ctx.session" : "ctx.session.remote")
        if session != nil { handshake = Data() }
        let box = Box(self)
        socket.startReading(
            onData: { data in
                guard let self = box.value else { return }
                guard let rest = self.consumeHandshake(data, onError: onError) else { return }
                let frames: [HostFrame]
                do { frames = try self.decode(rest) }
                catch {
                    self.resolvePaste(.unconfirmed, close: true)
                    self.socket.close()
                    onError("终端协议无法解析，请重新连接：\(error)")
                    return
                }
                for frame in frames {
                    switch frame {
                    case let .output(bytes):
                        onOutput(bytes, .output)
                    case let .restore(bytes):
                        onOutput(bytes, .restore)
                    case let .history(bytes):
                        onOutput(bytes, .history)
                    case let .exited(code):
                        onExit(code)
                    case let .shellCommandPasted(accepted):
                        self.resolvePaste(accepted ? .accepted : .refused)
                    case .size:
                        break
                    }
                }
            },
            onClose: {
                box.value?.resolvePaste(.unconfirmed)
                onClose()
            }
        )
        if let session {
            let request = BrokerRequest.attachSession(session: session)
            let payload = try JSONSerialization.data(withJSONObject: agentSync?.json(session: session) ?? request.json(seq: 1))
            try socket.write(payload + Data("\n".utf8))
        }
    }

    ///
    private enum Handshake {
        case wait
        case ready(Data)
        case failed(String)
    }

    private func consumeHandshake(_ data: Data, onError: @Sendable (String) -> Void) -> Data? {
        let step: Handshake = lock.synchronized {
            guard var pending = handshake else { return .ready(data) }
            pending.append(data)
            guard let newline = pending.firstIndex(of: 0x0A) else {
                handshake = pending
                return .wait
            }
            let raw = pending.subdata(in: pending.startIndex ..< newline)
            let rest = pending.subdata(in: newline + 1 ..< pending.endIndex)
            handshake = nil
            guard let line = String(data: raw, encoding: .utf8) else {
                return .failed("远端 broker 的回执不是 UTF-8")
            }
            if case let .response(_, response)? = try? BrokerDecoder.decode(line: line),
               case let .error(message) = response
            {
                return .failed(message)
            }
            return .ready(rest)
        }
        switch step {
        case .wait:
            return nil
        case let .ready(rest):
            return rest
        case let .failed(message):
            onError(message)
            socket.close()
            return nil
        }
    }

    private func decode(_ data: Data) throws -> [HostFrame] {
        try lock.synchronized { try decoder.feed(data) }
    }

    /// One request per connection. An old host closes on the unknown tag; it is
    /// never retried through raw Input. A timeout retires this connection so a
    /// late, uncorrelated Bool acknowledgement cannot satisfy a later request.
    public func pasteShellCommand(input: Data,
                                 completion: @escaping @Sendable (ShellCommandPasteResult) -> Void) throws {
        let generation = try lock.synchronized {
            guard !detached else { throw UnixSocket.SocketError.closed }
            guard pendingPaste == nil else { throw RequestError.pasteAlreadyPending }
            pasteGeneration &+= 1
            pendingPaste = (pasteGeneration, completion)
            return pasteGeneration
        }
        // Arm the deadline before enqueueing: an earlier write can be stalled
        // indefinitely behind a peer that stopped reading. Neither wait is on MainActor.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.resolvePaste(.unconfirmed, expected: generation, close: true)
        }
        let frame = ClientFrame.pasteShellCommand(input).encoded()
        inputWrites.async { [weak self] in
            guard let self else { return }
            guard self.lock.synchronized({ !self.detached && self.pendingPaste?.generation == generation }) else { return }
            do { try self.socket.write(frame) }
            catch { self.resolvePaste(.unconfirmed, expected: generation, close: true) }
        }
    }

    private func resolvePaste(_ result: ShellCommandPasteResult, expected: UInt64? = nil, close: Bool = false) {
        let completion = lock.synchronized { () -> (@Sendable (ShellCommandPasteResult) -> Void)? in
            guard let pendingPaste, expected == nil || pendingPaste.generation == expected else { return nil }
            self.pendingPaste = nil
            if close { detached = true }
            return pendingPaste.completion
        }
        guard let completion else { return }
        if close { socket.close() }
        // Completion may enqueue more input; never invoke it on the ordered writer.
        DispatchQueue.global(qos: .userInitiated).async { completion(result) }
    }

    public func send(input: Data) {
        try? sendChecked(input: input)
    }

    /// Agent commands need a synchronous acceptance result before clearing their draft.
    /// This confirms the socket write, not execution or acknowledgement by the runtime.
    public func sendChecked(input: Data) throws {
        guard !input.isEmpty else { return }
        guard lock.synchronized({ !detached }) else { throw UnixSocket.SocketError.closed }
        let frame = ClientFrame.input(input).encoded()
        try inputWrites.sync { try socket.write(frame) }
    }

    ///
    public func resize(cols: UInt16, rows: UInt16) {
        guard cols > 0, rows > 0 else { return }
        let changed: Bool = lock.synchronized {
            if let last = lastSize, last.cols == cols, last.rows == rows { return false }
            lastSize = (cols, rows)
            return true
        }
        guard changed else { return }
        let frame = ClientFrame.resize(cols: cols, rows: rows).encoded()
        inputWrites.async { [socket] in try? socket.write(frame) }
    }

    public func detach() {
        let shouldDetach = lock.synchronized {
            guard !detached else { return false }
            detached = true
            return true
        }
        guard shouldDetach else { return }
        resolvePaste(.unconfirmed)
        // Closing the attach socket is itself a detach. Do not wait behind a
        // stalled writer on the calling actor just to send the optional frame.
        inputWrites.async { [socket] in try? socket.write(ClientFrame.detach.encoded()) }
        socket.close()
    }

    deinit { socket.close() }
}

private final class Box<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
    init(_ value: T) { self.value = value }
}
