import CryptoKit
import Foundation

/// A v1 JSON page, kept as immutable full chunks plus at most one unfinished
/// chunk. The hash stops before the closing array/metadata, so appending a frame
/// never rehashes or reencodes the old frames. Readers still decode AgentHistoryPage.
struct HistoryPageAppender {
    static let chunkBytes = 256 * 1024
    var epoch: String
    var lower: UInt64
    var sequence: UInt64
    var upper: UInt64
    private(set) var frameCount = 0
    private var fullChunks: [String] = []
    private var tail = Data()
    private var hash = SHA256()

    init(page: AgentHistoryPage, store: (Data) throws -> String) throws {
        epoch = page.epoch; lower = page.lower; sequence = page.sequence; upper = page.upper
        var header = Data("{\"epoch\":".utf8)
        header.append(try JSONEncoder().encode(page.epoch))
        header.append(Data(",\"frames\":[".utf8))
        try append(header, store: store)
        for frame in page.frames { try appendFrame(frame, store: store) }
    }

    mutating func appendFrame(_ frame: String, store: (Data) throws -> String) throws {
        if frameCount > 0 { try append(Data([44]), store: store) }
        try append(JSONEncoder().encode(frame), store: store)
        frameCount += 1
    }

    private mutating func append(_ data: Data, store: (Data) throws -> String) throws {
        hash.update(data: data)
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = min(data.endIndex, offset + Self.chunkBytes - tail.count)
            tail.append(contentsOf: data[offset..<end]); offset = end
            if tail.count == Self.chunkBytes {
                fullChunks.append(try store(tail)); tail.removeAll(keepingCapacity: true)
            }
        }
    }

    func finish(store: (Data) throws -> String) throws -> (chunks: [String], digest: Data) {
        let footer = Data("],\"lower\":\(lower),\"sequence\":\(sequence),\"upper\":\(upper)}".utf8)
        var digest = hash; digest.update(data: footer)
        var ending = tail; ending.append(footer)
        var chunks = fullChunks
        for offset in stride(from: 0, to: ending.count, by: Self.chunkBytes) {
            chunks.append(try store(ending.subdata(in: offset..<min(ending.count, offset + Self.chunkBytes))))
        }
        return (chunks, Data(digest.finalize()))
    }

    /// Computes the exact plaintext SHA-256 digest of a single-frame page without
    /// chunking or encrypting it, so unchanged snapshots can skip all AES-GCM work.
    static func singleFrameDigest(epoch: String, lower: UInt64, sequence: UInt64, upper: UInt64, frame: String) throws -> Data {
        var digest = SHA256()
        let encoder = JSONEncoder()
        digest.update(data: Data("{\"epoch\":".utf8))
        digest.update(data: try encoder.encode(epoch))
        digest.update(data: Data(",\"frames\":[".utf8))
        digest.update(data: try encoder.encode(frame))
        digest.update(data: Data("],\"lower\":\(lower),\"sequence\":\(sequence),\"upper\":\(upper)}".utf8))
        return Data(digest.finalize())
    }
}
