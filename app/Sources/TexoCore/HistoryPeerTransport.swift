import Foundation
import Network
import Darwin

private final class HistoryPeerReady: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }
    func finish(_ error: (any Error)? = nil) {
        let pending = lock.withLock { let value = continuation; continuation = nil; return value }
        if let error { pending?.resume(throwing: error) } else { pending?.resume() }
    }
}

final class HistoryPeerWebSocket: HistoryPeerWire, @unchecked Sendable {
    let socket: URLSessionWebSocketTask
    init(_ socket: URLSessionWebSocketTask) { self.socket = socket; socket.maximumMessageSize = HistoryPeerCrypto.maximumMessage + 5 }
    func read() async throws -> Data {
        guard case .data(let data) = try await socket.receive(), data.count <= HistoryPeerCrypto.maximumMessage else { throw HistoryPeerError.invalid }
        return data
    }
    func write(_ data: Data) async throws {
        guard data.count <= HistoryPeerCrypto.maximumMessage else { throw HistoryPeerError.invalid }
        try await socket.send(.data(data))
    }
    func close() async { socket.cancel(with: .goingAway, reason: nil) }
}

final class HistoryPeerTCP: HistoryPeerWire, @unchecked Sendable {
    let connection: NWConnection
    private let queue = DispatchQueue(label: "ctx.history-peer.tcp", autoreleaseFrequency: .workItem)
    init(_ connection: NWConnection) { self.connection = connection }
    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // State updates are serialized on this connection's queue.
            let ready = HistoryPeerReady(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: ready.finish()
                case .failed(let error): ready.finish(error)
                case .cancelled: ready.finish(HistoryPeerError.closed)
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }
    private func readExactly(_ size: Int) async throws -> Data {
        var result = Data()
        while result.count < size {
            let remaining = size - result.count
            let bytes: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { data, _, complete, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: complete ? HistoryPeerError.closed : HistoryPeerError.unavailable) }
                }
            }
            result.append(bytes)
        }
        return result
    }
    func read() async throws -> Data {
        let prefix = try await readExactly(4)
        let size = prefix.reduce(0) { ($0 << 8) | Int($1) }
        guard (28...HistoryPeerCrypto.maximumMessage).contains(size) else { throw HistoryPeerError.invalid }
        return try await readExactly(size)
    }
    func write(_ data: Data) async throws {
        guard (28...HistoryPeerCrypto.maximumMessage).contains(data.count) else { throw HistoryPeerError.invalid }
        var size = UInt32(data.count).bigEndian
        var framed = withUnsafeBytes(of: &size) { Data($0) }; framed.append(data)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: framed, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
    func close() async { connection.cancel() }
    static func validEndpoint(_ endpoint: HistoryPeerEndpoint) -> Bool {
        guard endpoint.port > 0, endpoint.host.utf8.count <= 45 else { return false }
        var v4 = in_addr(); var v6 = in6_addr()
        if inet_pton(AF_INET, endpoint.host, &v4) == 1 {
            let bytes = withUnsafeBytes(of: v4) { Array($0) }
            return bytes[0] != 0 && bytes[0] != 127 && bytes[0] < 224
        }
        if inet_pton(AF_INET6, endpoint.host, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            return bytes[0] != 255 && !(bytes[0] == 254 && bytes[1] & 0xc0 == 0x80) && bytes.prefix(15).contains(where: { $0 != 0 })
        }
        return false
    }
    static func endpoints(port: UInt16) -> [HistoryPeerEndpoint] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var result = Set<String>(); var current = first
        while let node = current {
            defer { current = node.pointee.ifa_next }
            guard let address = node.pointee.ifa_addr, node.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  node.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                let host = String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                if validEndpoint(.init(host: host, port: port)), !virtualAddress(host) { result.insert(host) }
            }
        }
        return result.sorted().prefix(8).map { .init(host: $0, port: port) }
    }
    private static func virtualAddress(_ host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1]) || host.lowercased().hasPrefix("fd7a:115c:a1e0:")
    }
}

/// Listener and live channels exist only for this account service's lifetime.
actor HistoryPeerGateway {
    private let replica: AgentHistoryReplica
    private let crypto: HistoryPeerCrypto
    private let name: String
    private let request: @Sendable (String, [URLQueryItem]) throws -> URLRequest
    private let session: URLSession
    private var listener: NWListener?
    private var socket: URLSessionWebSocketTask?
    private var runner: Task<Void, Never>?
    private let account: (any AccountPeerAccess)?
    private var channels: [UInt32: HistoryPeerProviderSession] = [:]
    private var direct: [UUID: HistoryPeerTCP] = [:]
    private var stopped = false
    init(replica: AgentHistoryReplica, crypto: HistoryPeerCrypto, name: String, session: URLSession,
         request: @escaping @Sendable (String, [URLQueryItem]) throws -> URLRequest, account: (any AccountPeerAccess)? = nil) {
        self.replica = replica; self.crypto = crypto; self.name = name; self.session = session; self.request = request; self.account = account
    }
    func start() async {
        guard runner == nil, !stopped else { return }
        do {
            let listener = try NWListener(using: .tcp, on: .any)
            self.listener = listener
            listener.newConnectionHandler = { [weak self] connection in Task { await self?.accept(connection) } }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let ready = HistoryPeerReady(continuation)
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready: ready.finish()
                    case .failed(let error): ready.finish(error)
                    case .cancelled: ready.finish(HistoryPeerError.closed)
                    default: break
                    }
                }
                listener.start(queue: DispatchQueue(label: "ctx.history-peer.listener", autoreleaseFrequency: .workItem))
            }
        } catch { listener?.cancel(); listener = nil }
        guard !stopped, let epoch = try? await replica.peerEpoch() else { return }
        runner = Task { [weak self] in await self?.relayLoop(epoch: epoch) }
    }
    private func accept(_ connection: NWConnection) async {
        guard !stopped, direct.count < 8 else { connection.cancel(); return }
        let id = UUID(); let wire = HistoryPeerTCP(connection); direct[id] = wire
        Task { [weak self, replica, crypto, name, account] in
            do {
                try await historyPeerDeadline(5, wire: wire) { try await wire.start() }
                let provider = HistoryPeerProviderSession(replica: replica, crypto: crypto, name: name, account: account)
                try await wire.write(provider.hello())
                while !Task.isCancelled {
                    let bytes = try await historyPeerDeadline(45, wire: wire) { try await wire.read() }
                    try await wire.write(provider.receive(bytes))
                }
            } catch { }
            await wire.close(); await self?.finished(id)
        }
    }
    private func finished(_ id: UUID) { direct.removeValue(forKey: id) }
    private func relayLoop(epoch: String) async {
        while !stopped && !Task.isCancelled {
            do {
                let endpoints = listener?.port.map {HistoryPeerTCP.endpoints(port: $0.rawValue)} ?? []
                let hint = try crypto.hint(.init(epoch: epoch,endpoints: endpoints),name: name)
                let req = try request("/v1/relay/host", [.init(name: "name", value: name), .init(name: "hint", value: hint)])
                let ws = session.webSocketTask(with: req); ws.maximumMessageSize = HistoryPeerCrypto.maximumMessage + 5
                socket = ws; ws.resume()
                while !stopped && !Task.isCancelled {
                    guard case .data(let data) = try await ws.receive(), data.count >= 5 else { throw HistoryPeerError.invalid }
                    let channel = data.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                    let tag = data[data.startIndex + 4]
                    switch tag {
                    case 1:
                        guard channels.count < 8, channels[channel] == nil else { try await send(ws, channel, 3); continue }
                        let provider = HistoryPeerProviderSession(replica: replica, crypto: crypto, name: name, account: account)
                        channels[channel] = provider
                        try await send(ws, channel, 2, provider.hello())
                    case 2:
                        guard let provider = channels[channel] else { continue }
                        do { try await send(ws, channel, 2, provider.receive(Data(data.dropFirst(5)))) }
                        catch { channels.removeValue(forKey: channel); try await send(ws, channel, 3) }
                    case 3: channels.removeValue(forKey: channel)
                    default: throw HistoryPeerError.invalid
                    }
                }
            } catch { }
            socket?.cancel(with: .goingAway, reason: nil); socket = nil; channels.removeAll()
            try? await Task.sleep(for: .seconds(5))
        }
    }
    private func send(_ socket: URLSessionWebSocketTask, _ channel: UInt32, _ tag: UInt8, _ payload: Data = Data()) async throws {
        var value = channel.bigEndian; var data = withUnsafeBytes(of: &value) { Data($0) }
        data.append(tag); data.append(payload); try await socket.send(.data(data))
    }
    func stop() async {
        stopped = true; runner?.cancel(); runner = nil; listener?.cancel(); listener = nil
        socket?.cancel(with: .goingAway, reason: nil); socket = nil; channels.removeAll()
        for wire in direct.values { await wire.close() }; direct.removeAll()
    }
}
