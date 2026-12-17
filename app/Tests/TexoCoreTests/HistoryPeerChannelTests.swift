import CryptoKit
import Foundation
import Testing
@testable import TexoCore

private actor ProviderWire: HistoryPeerWire {
    private let provider: HistoryPeerProviderSession
    private var pending: Data?
    private var closed = false
    init(provider: HistoryPeerProviderSession) { self.provider = provider }
    func read() async throws -> Data {
        guard !closed else { throw HistoryPeerError.closed }
        if let pending { self.pending = nil; return pending }
        return try await provider.hello()
    }
    func write(_ data: Data) async throws {
        guard !closed else { throw HistoryPeerError.closed }
        // Make actor reentrancy observable: an unleased read/write pair would
        // interleave its sequence/challenge or consume another request's result.
        try await Task.sleep(for: .milliseconds(2))
        pending = try await provider.receive(data)
    }
    func close() { closed = true }
}

struct HistoryPeerChannelTests {
    @Test func accountWideRetainedConnectionsLeaveProviderCapacityForOtherClients() {
        for devices in [2, 5, 6, 16, 33] {
            let names = (0..<devices).map { String(format: "peer-%02d", $0) }
            var incoming: [String: Int] = [:]
            for consumer in names {
                let candidates = Array(names.filter { $0 != consumer }.prefix(32))
                let retained = HistoryPeerRetention.peers(from: candidates)
                for provider in retained { incoming[provider, default: 0] += 1 }
                if devices <= 5 { #expect(retained == Set(candidates)) }
            }
            // The provider permits eight channels. Retention must leave at
            // least half free across the whole account, not just per consumer.
            #expect((incoming.values.max() ?? 0) <= 4)
        }
    }

    @Test func repeatedAndConcurrentRequestsReuseOneAuthenticatedSequence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("channel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let key = SymmetricKey(data: Data(repeating: 8, count: 32))
        let replica = AgentHistoryReplica(key: key, directory: root, account: "fixture")
        let crypto = HistoryPeerCrypto(vaultKey: key, account: "fixture")
        let name = crypto.name(device: "a")
        let connect: @Sendable () async throws -> HistoryPeerConsumer = {
            let provider = HistoryPeerProviderSession(replica: replica, crypto: crypto, name: name)
            let client = HistoryPeerConsumer(wire: ProviderWire(provider: provider), crypto: crypto, name: name)
            try await client.handshake(); return client
        }
        let channel = HistoryPeerChannel()
        let sequences = try await withThrowingTaskGroup(of: Int64.self) { group in
            for _ in 0..<30 {
                group.addTask {
                    try await channel.use(revision: "hint-a", retaining: true, connect: connect) {
                        try await $0.request(op: "changes").sequence
                    }
                }
            }
            var values: [Int64] = []
            for try await value in group { values.append(value) }
            return values.sorted()
        }
        #expect(sequences == Array(1...30))
        #expect(await channel.connectionsOpened == 1)
        let reset = try await channel.use(revision: "hint-b", retaining: true, connect: connect) {
            try await $0.request(op: "changes").sequence
        }
        #expect(await channel.connectionsOpened == 2 && reset == 1)
        await #expect(throws: (any Error).self) {
            try await channel.use(revision: "hint-b", retaining: true, connect: connect) { client in
                _ = try await client.request(op: "changes")
                throw HistoryPeerError.unavailable
            }
        }
        let recovered = try await channel.use(revision: "hint-b", retaining: true, connect: connect) {
            try await $0.request(op: "changes").sequence
        }
        #expect(await channel.connectionsOpened == 3 && recovered == 1)
        await channel.stop()
        await #expect(throws: (any Error).self) {
            try await channel.use(revision: "hint-b", retaining: true, connect: connect) {
                try await $0.request(op: "changes")
            }
        }
        await replica.stop()
    }

    @Test func idleLeaseAndNonretainedPeersReconnect() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("channel-idle-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let key = SymmetricKey(data: Data(repeating: 9, count: 32))
        let replica = AgentHistoryReplica(key: key, directory: root, account: "fixture")
        let crypto = HistoryPeerCrypto(vaultKey: key, account: "fixture")
        let name = crypto.name(device: "a")
        let connect: @Sendable () async throws -> HistoryPeerConsumer = {
            let client = HistoryPeerConsumer(wire: ProviderWire(provider:
                HistoryPeerProviderSession(replica: replica, crypto: crypto, name: name)), crypto: crypto, name: name)
            try await client.handshake(); return client
        }
        let channel = HistoryPeerChannel(lifetime: 0)
        for _ in 0..<3 {
            let sequence = try await channel.use(revision: "same", retaining: true, connect: connect) {
                try await $0.request(op: "changes").sequence
            }
            #expect(sequence == 1)
        }
        #expect(await channel.connectionsOpened == 3)
        let ephemeral = HistoryPeerChannel()
        for _ in 0..<3 {
            let sequence = try await ephemeral.use(revision: "same", retaining: false, connect: connect) {
                try await $0.request(op: "changes").sequence
            }
            #expect(sequence == 1)
        }
        #expect(await ephemeral.connectionsOpened == 3)
        await channel.stop(); await ephemeral.stop(); await replica.stop()
    }
}
