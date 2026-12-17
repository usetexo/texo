import Foundation

///
///
///
///
///
///     while let newline = buffer.firstIndex(of: 0x0A) { ... }
///
///
struct LineBuffer {
    private var buffer = Data()
    private var scanned = 0

    ///
    private(set) var scannedBytes = 0

    var pendingByteCount: Int { buffer.count }

    mutating func append(_ data: Data) {
        buffer.append(data)
    }

    ///
    mutating func takeLines() -> [String] {
        var lines: [String] = []
        var consumed = 0  // End of the lines already extracted
        var search = scanned

        while search < buffer.count {
            scannedBytes += buffer.count - search
            guard let newline = findNewline(from: search) else {
                search = buffer.count
                break
            }
            let raw = buffer.subdata(in: consumed ..< newline)
            if let line = String(data: raw, encoding: .utf8), !line.isEmpty {
                lines.append(line)
            }
            consumed = newline + 1
            search = consumed
        }

        if consumed > 0 {
            scanned = buffer.count - consumed
            buffer = Data(buffer.dropFirst(consumed))
        } else {
            scanned = search
        }
        return lines
    }

    private func findNewline(from offset: Int) -> Int? {
        buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, offset < raw.count else { return nil }
            guard let hit = memchr(base + offset, 0x0A, raw.count - offset) else { return nil }
            return UnsafeRawPointer(hit) - base
        }
    }
}
