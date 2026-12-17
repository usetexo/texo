import Foundation

/// One challenge and one strictly increasing request sequence per connection.
/// Neither the forwarding server nor an old captured request can read history.
actor HistoryPeerProviderSession {
    private let replica: AgentHistoryReplica
    private let crypto: HistoryPeerCrypto
    private let name: String
    private let account: AccountPeerSession?
    private let challenge = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    private var sequence: Int64 = 0
    init(replica: AgentHistoryReplica, crypto: HistoryPeerCrypto, name: String, account: (any AccountPeerAccess)? = nil) {
        self.replica = replica; self.crypto = crypto; self.name = name
        self.account = account.map { AccountPeerSession($0) }
    }
    func hello() async throws -> Data {
        try await crypto.seal(HistoryPeerHello(features: account == nil ? [] : ["account-replica-v1"], challenge: challenge, epoch: replica.peerEpoch()), name: name, domain: "hello")
    }
    func receive(_ bytes: Data) async throws -> Data {
        let request = try crypto.open(HistoryPeerRequest.self, data: bytes, name: name, domain: "request")
        guard request.version == 1, request.challenge == challenge, sequence < .max,
              request.sequence == sequence + 1 else { throw HistoryPeerError.invalid }
        sequence = request.sequence
        var response = HistoryPeerResponse(challenge: challenge, sequence: sequence)
        switch request.op {
        case "changes":
            guard let after = request.after else { throw HistoryPeerError.invalid }
            response.page = try await replica.peerChanges(epoch: request.epoch, after: after, through: request.through)
        case "account":
            guard let account, let value = request.account else { throw HistoryPeerError.invalid }
            response.account = try await account.respond(value)
        case "object":
            guard let id = request.object else { throw HistoryPeerError.invalid }
            if let blob = try await replica.peerObject(id) { response.object = blob.base64EncodedString() }
            else { response.missing = true }
        default: throw HistoryPeerError.invalid
        }
        return try crypto.seal(response, name: name, domain: "response")
    }
}

protocol HistoryPeerWire: Sendable {
    func read() async throws -> Data
    func write(_ data: Data) async throws
    func close() async
}

actor HistoryPeerConsumer {
    private let wire: any HistoryPeerWire
    private let crypto: HistoryPeerCrypto
    private let name: String
    private var hello: HistoryPeerHello?
    private var sequence: Int64 = 0
    var supportsAccount: Bool { hello?.features?.contains("account-replica-v1") == true }
    private(set) var lastResponseAt: Date?
    init(wire: any HistoryPeerWire, crypto: HistoryPeerCrypto, name: String) {
        self.wire = wire; self.crypto = crypto; self.name = name
    }
    func handshake() async throws {
        let value = try await crypto.open(HistoryPeerHello.self, data: wire.read(), name: name, domain: "hello")
        guard value.version == 1, value.challenge.count == 32, value.challenge.allSatisfy(\.isHexDigit),
              value.epoch.count == 32, value.epoch.allSatisfy(\.isHexDigit) else { throw HistoryPeerError.invalid }
        hello = value
    }
    func request(op: String, cursor: HistoryPeerCursor? = nil, through: Int64? = nil, object: String? = nil, account: AccountPeerRequest? = nil) async throws -> HistoryPeerResponse {
        guard let hello, sequence < .max else { throw HistoryPeerError.closed }
        sequence += 1
        let expected = sequence
        let request = HistoryPeerRequest(challenge: hello.challenge, sequence: expected, op: op,
            after: cursor?.sequence ?? 0, through: through, epoch: cursor?.epoch, object: object, account: account)
        let bytes = try crypto.seal(request, name: name, domain: "request")
        let wire = self.wire
        let received = try await historyPeerDeadline(20, wire: wire) {
            try await wire.write(bytes); return try await wire.read()
        }
        let response = try crypto.open(HistoryPeerResponse.self, data: received, name: name, domain: "response")
        guard response.version == 1, response.challenge == hello.challenge, response.sequence == expected,
              response.error == nil else { throw HistoryPeerError.invalid }
        lastResponseAt = Date()
        return response
    }
    func accountRequest(_ value: AccountPeerRequest) async throws -> AccountPeerReply {
        guard let reply = try await request(op: "account", account: value).account else { throw HistoryPeerError.invalid }
        return reply
    }
    func close() async { await wire.close() }
}

/// Cancellation closes the transport, which also resumes an outstanding read.
func historyPeerDeadline<T: Sendable>(_ seconds: Double, wire: any HistoryPeerWire,
    operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withTaskCancellationHandler {
      try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            await wire.close()
            throw HistoryPeerError.unavailable
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw HistoryPeerError.closed }
        return result
      }
    } onCancel: { Task { await wire.close() } }
}
