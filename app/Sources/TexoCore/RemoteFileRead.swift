import Foundation

///
///
///
public enum RemoteFileChunk {
    public static let size = 256 * 1024
}

public enum RemoteFileError: LocalizedError, Equatable {
    ///
    case unsupported(String)
    case tooLarge(Int)
    case incomplete
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case let .unsupported(remote):
            "\(remote) 上的 texo 太旧，还不支持读取文件。在那台机器上运行 `texo remote install` 更新后重试。"
        case let .tooLarge(limit):
            "文件超过 \(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)) 上限，没有预览。"
        case .incomplete:
            "读到一半文件变了，请重试。"
        case let .failed(message):
            message
        }
    }
}

public extension BrokerClient {
    func readFile(path: String, remote: String, limit: Int) async throws -> Data {
        try await readChunkedFile(remote: remote, limit: limit) { offset, len in
            try await self.request(.readFile(path: path, offset: offset, len: len))
        }
    }

    func readAttachment(session: String, remote: String, name: String, limit: Int) async throws -> Data {
        try await readChunkedFile(remote: remote, limit: limit) { offset, len in
            try await self.request(.readAttachment(session: session, name: name, offset: offset, len: len))
        }
    }
}

///
public func readChunkedFile(
    remote: String, limit: Int,
    next: @Sendable (UInt64, Int) async throws -> BrokerResponse
) async throws -> Data {
    var data = Data()
    var size: UInt64 = 0
    while true {
        try Task.checkCancellation()
        let response: BrokerResponse
        do {
            response = try await next(UInt64(data.count), RemoteFileChunk.size)
        } catch let BrokerClient.ClientError.failed(message) {
            if message.contains("unknown variant"), message.contains("read_") {
                throw RemoteFileError.unsupported(remote)
            }
            throw RemoteFileError.failed(message)
        }
        guard case let .file(chunk, total) = response else {
            throw RemoteFileError.failed("远端没有回文件内容")
        }
        guard total <= UInt64(limit) else { throw RemoteFileError.tooLarge(limit) }
        size = total
        if chunk.isEmpty { break }
        data.append(chunk)
        if UInt64(data.count) >= total { break }
    }
    guard data.count == Int(size) else { throw RemoteFileError.incomplete }
    return data
}
