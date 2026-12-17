import Foundation

/// Every consumer sees the account's peer set. A per-consumer prefix limit
/// would still funnel a large account's connections into the same providers.
enum HistoryPeerRetention {
    static let maximumPeers = 4
    static func peers(from candidates: [String]) -> Set<String> {
        candidates.count <= maximumPeers ? Set(candidates) : []
    }
}

/// One authenticated connection, leased serially across complete operations.
/// Actor isolation alone does not serialize read/write pairs across suspension.
actor HistoryPeerChannel {
    private var client: HistoryPeerConsumer?
    private var revision: String?
    private var lastUsed = Date.distantPast
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var stopped = false
    private let now: @Sendable () -> Date
    private let lifetime: TimeInterval
    private(set) var connectionsOpened = 0

    init(lifetime: TimeInterval = 35, now: @escaping @Sendable () -> Date = { Date() }) {
        self.lifetime = lifetime; self.now = now
    }

    private func acquire() async {
        if busy { await withCheckedContinuation { waiters.append($0) } }
        else { busy = true }
    }

    private func release() {
        if waiters.isEmpty { busy = false }
        else { waiters.removeFirst().resume() }
    }

    func use<T: Sendable>(revision: String, retaining: Bool,
        connect: @escaping @Sendable () async throws -> HistoryPeerConsumer,
        operation: @escaping @Sendable (HistoryPeerConsumer) async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        guard !stopped else { throw HistoryPeerError.closed }
        try Task.checkCancellation()
        do {
            // The direct provider's idle deadline is 45 seconds. Never reuse a
            // connection whose authentication/advertisement or idle lease expired.
            if self.revision != revision || now().timeIntervalSince(lastUsed) >= lifetime {
                await client?.close(); client = nil
            }
            if client == nil {
                let opened = try await connect()
                guard !stopped, !Task.isCancelled else {
                    await opened.close(); throw HistoryPeerError.closed
                }
                client = opened; self.revision = revision; connectionsOpened += 1
            }
            guard let client else { throw HistoryPeerError.closed }
            let value = try await operation(client)
            guard !stopped, !Task.isCancelled else { throw HistoryPeerError.closed }
            // Importing a catalog can take longer than its network exchange.
            // Measure the lease from the response, not the end of local I/O.
            lastUsed = await client.lastResponseAt ?? now()
            if !retaining { await client.close(); self.client = nil }
            return value
        } catch {
            await client?.close(); client = nil
            throw error
        }
    }

    func stop() async {
        stopped = true
        let prior = client; client = nil
        await prior?.close()
    }
}
