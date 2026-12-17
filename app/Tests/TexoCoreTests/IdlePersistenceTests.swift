import CryptoKit
import Foundation
import Testing
@testable import TexoCore

struct IdlePersistenceTests {
    @Test func unchangedWritesPreserveInodeAndFailuresRemainRetryable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("idle-write-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("peers.json"), data = Data("{\"peer\":\"hint\"}".utf8)
        #expect(try HistoryPeerJournal.writeIfChanged(data, to: path))
        let inode = try FileManager.default.attributesOfItem(atPath: path.path)[.systemFileNumber] as! NSNumber
        for _ in 0..<30 { #expect(try !HistoryPeerJournal.writeIfChanged(data, to: path)) }
        #expect(try FileManager.default.attributesOfItem(atPath: path.path)[.systemFileNumber] as? NSNumber == inode)
        try Data("corrupt".utf8).write(to: path)
        #expect(try HistoryPeerJournal.writeIfChanged(data, to: path))
        let blocked = root.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        #expect(throws: (any Error).self) { try HistoryPeerJournal.writeIfChanged(data, to: blocked.appendingPathComponent("value")) }
        try FileManager.default.removeItem(at: blocked)
        #expect(try HistoryPeerJournal.writeIfChanged(data, to: blocked.appendingPathComponent("value")))
    }

    @Test func duplicatePeerCursorDoesNotWriteButAdvancementAndEpochStillSurviveRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("idle-cursor-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let key = SymmetricKey(size: .bits256), name = "history-" + String(repeating: "a", count: 24)
        let replica = AgentHistoryReplica(key: key, directory: root, account: "idle-test")
        let first = HistoryPeerCursor(epoch: String(repeating: "b", count: 32), sequence: 7)
        try await replica.savePeerCursor(name: name, cursor: first)
        let scope = replica.scope
        let file = root.appendingPathComponent(scope).appendingPathComponent("peer-cursors/\(name).json")
        let inode = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as! NSNumber
        for _ in 0..<30 { try await replica.savePeerCursor(name: name, cursor: first) }
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber == inode)
        let next = HistoryPeerCursor(epoch: String(repeating: "c", count: 32), sequence: 1)
        try await replica.savePeerCursor(name: name, cursor: next)
        let restarted = AgentHistoryReplica(key: key, directory: root, account: "idle-test")
        #expect(try await restarted.peerCursor(name: name) == next)
        try FileManager.default.removeItem(at: file)
        try await replica.savePeerCursor(name: name, cursor: next)
        #expect(try await restarted.peerCursor(name: name) == next)
    }
}
