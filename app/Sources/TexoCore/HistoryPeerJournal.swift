import Foundation
import Darwin

/// Only opaque IDs and durable sequence receipts live here. Ciphertext payloads
/// remain immutable descriptor/chunk files. Owned exclusively by the replica actor.
final class HistoryPeerJournal {
    struct Record: Codable, Equatable {
        var sequence: Int64
        var head: String
        var id: String
        var name: String
    }
    private struct Event: Codable { var record: Record; var removed: Bool }
    private struct Batch: Codable { var version = 1; var events: [Event] }
    let epoch: String
    private(set) var sequence: Int64 = 0
    private var active: [String: Record] = [:]
    private var heads: [String: Set<String>] = [:]
    private let directory: URL
    private let log: URL
    private var failed = false
    static func valid(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    init(directory: URL) throws {
        self.directory = directory; log = directory.appendingPathComponent("peer-events.jsonl")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("peer-epoch")
        if FileManager.default.fileExists(atPath: file.path) {
            let value = try String(contentsOf: file, encoding: .utf8)
            guard value.count == 32, value.allSatisfy({ $0.isHexDigit }) else { throw HistoryPeerError.invalid }
            epoch = value
        } else {
            guard !FileManager.default.fileExists(atPath: log.path) else { throw HistoryPeerError.invalid }
            epoch = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            try Self.write(Data(epoch.utf8), to: file)
        }
        if FileManager.default.fileExists(atPath: log.path) { try replay() }
    }
    /// Compare the durable bytes, not a speculative in-memory receipt. Failed
    /// writes and an external replacement must be retried by the next call.
    @discardableResult
    static func writeIfChanged(_ data: Data, to url: URL) throws -> Bool {
        if (try? Data(contentsOf: url)) == data { return false }
        try write(data, to: url)
        return true
    }
    static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temp = url.deletingLastPathComponent().appendingPathComponent(".peer-write-\(UUID())")
        defer { try? FileManager.default.removeItem(at: temp) }
        guard FileManager.default.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw HistoryPeerError.unavailable }
        let handle = try FileHandle(forWritingTo: temp)
        do { try handle.write(contentsOf: data); try handle.synchronize(); try handle.close() }
        catch { try? handle.close(); throw error }
        guard rename(temp.path, url.path) == 0 else { throw HistoryPeerError.unavailable }
        try syncDirectory(url.deletingLastPathComponent())
    }
    static func syncDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw HistoryPeerError.unavailable }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw HistoryPeerError.unavailable }
    }
    private func apply(_ event: Event) throws {
        let r = event.record
        guard sequence < .max, r.sequence == sequence + 1, Self.valid(r.head), Self.valid(r.id), Self.valid(r.name) else { throw HistoryPeerError.invalid }
        if event.removed { active.removeValue(forKey: r.id); heads[r.head]?.remove(r.id) }
        else { active[r.id] = r; heads[r.head, default: []].insert(r.id) }
        sequence = r.sequence
    }
    private func replay() throws {
        let handle = try FileHandle(forReadingFrom: log); defer { try? handle.close() }
        var buffer = Data(); var validLength: UInt64 = 0
        while let bytes = try handle.read(upToCount: 64 * 1024), !bytes.isEmpty {
            buffer.append(bytes)
            while let newline = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<newline])
                guard line.count <= 1024 * 1024 else { throw HistoryPeerError.invalid }
                let batch = try JSONDecoder().decode(Batch.self, from: line)
                guard batch.version == 1, !batch.events.isEmpty else { throw HistoryPeerError.invalid }
                for event in batch.events { try apply(event) }
                validLength += UInt64(buffer.distance(from: buffer.startIndex, to: newline) + 1)
                buffer.removeSubrange(buffer.startIndex...newline)
            }
            guard buffer.count <= 1024 * 1024 else { throw HistoryPeerError.invalid }
        }
        if !buffer.isEmpty {
            // A torn, unacknowledged append cannot advance a peer cursor. Keep
            // its bytes for diagnosis; pending heads regenerate its descriptors.
            try Self.write(buffer, to: directory.appendingPathComponent("peer-partial-\(UUID())"))
            let writer = try FileHandle(forWritingTo: log)
            try writer.truncate(atOffset: validLength); try writer.synchronize(); try writer.close()
        }
    }
    func records(head: String) -> [Record] { (heads[head] ?? []).compactMap { active[$0] } }
    func records(after: Int64, through: Int64) -> [Record] {
        guard after < min(through, sequence) else { return [] }
        return active.values.filter { $0.sequence > after && $0.sequence <= through }.sorted { $0.sequence < $1.sequence }
    }
    @discardableResult func update(head: String, desired: [Record]) throws -> Bool {
        guard !failed, Self.valid(head), desired.allSatisfy({ $0.head == head && Self.valid($0.id) && Self.valid($0.name) }) else { throw HistoryPeerError.invalid }
        let ids = Set(desired.map(\.id)); var events: [Event] = []
        guard sequence <= Int64.max - Int64(records(head: head).count) - Int64(desired.count) else { throw HistoryPeerError.invalid }
        for old in records(head: head).filter({ !ids.contains($0.id) }).sorted(by: { $0.id < $1.id }) {
            var record = old; record.sequence = sequence + Int64(events.count) + 1; events.append(.init(record: record, removed: true))
        }
        for value in desired.filter({ active[$0.id] == nil }).sorted(by: { $0.id < $1.id }) {
            var record = value; record.sequence = sequence + Int64(events.count) + 1; events.append(.init(record: record, removed: false))
        }
        guard !events.isEmpty else { return false }
        if !FileManager.default.fileExists(atPath: log.path) {
            guard FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw HistoryPeerError.unavailable }
            try Self.syncDirectory(directory)
        }
        let handle = try FileHandle(forWritingTo: log)
        do {
            try handle.seekToEnd()
            for start in stride(from: 0, to: events.count, by: 256) {
                let part = Array(events[start..<min(events.count, start + 256)])
                var data = try JSONEncoder().encode(Batch(events: part)); data.append(10)
                try handle.write(contentsOf: data); try handle.synchronize()
                for event in part { try apply(event) }
            }
            try handle.close()
        } catch { failed = true; try? handle.close(); throw error }
        return true
    }
}
