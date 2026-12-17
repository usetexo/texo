import TexoCore
import Foundation
import SwiftUI
import os

///
protocol RemoteFileReading: Sendable {
    func data(remote: String, path: String, limit: Int) async throws -> Data
    func attachment(remote: String, session: String, name: String, limit: Int) async throws -> Data
}

struct UnavailableRemoteFiles: RemoteFileReading {
    func data(remote: String, path: String, limit: Int) async throws -> Data {
        throw RemoteFileError.failed(L10n.tr("%@ is disconnected. Remote files are unavailable.", remote))
    }
    func attachment(remote: String, session: String, name: String, limit: Int) async throws -> Data {
        throw RemoteFileError.failed(L10n.tr("%@ is disconnected. Remote attachments are unavailable.", remote))
    }
}

final class DynamicRemoteFiles: RemoteFileReading, @unchecked Sendable {
    private let storage: OSAllocatedUnfairLock<any RemoteFileReading>

    init(_ initial: any RemoteFileReading = UnavailableRemoteFiles()) {
        storage = OSAllocatedUnfairLock(initialState: initial)
    }

    var current: any RemoteFileReading {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }

    func data(remote: String, path: String, limit: Int) async throws -> Data {
        try await current.data(remote: remote, path: path, limit: limit)
    }

    func attachment(remote: String, session: String, name: String, limit: Int) async throws -> Data {
        try await current.attachment(remote: remote, session: session, name: name, limit: limit)
    }
}

struct BrokerRemoteFiles: RemoteFileReading {
    let client: @Sendable (String) async throws -> BrokerClient

    func data(remote: String, path: String, limit: Int) async throws -> Data {
        try await client(remote).readFile(path: path, remote: remote, limit: limit)
    }

    func attachment(remote: String, session: String, name: String, limit: Int) async throws -> Data {
        try await client(remote).readAttachment(session: session, remote: remote, name: name, limit: limit)
    }
}

///
struct RemoteFileCache: Sendable {
    var directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("texo-remote-files", isDirectory: true)

    func store(_ data: Data, remote: String, path: String, name: String? = nil) throws -> URL {
        let leaf = name ?? (path as NSString).lastPathComponent
        let safe = leaf.isEmpty || leaf == "." || leaf == ".." ? "file" : leaf
        let folder = directory.appendingPathComponent(Self.key(remote: remote, path: path), isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let file = folder.appendingPathComponent(safe)
        try data.write(to: file, options: .atomic)
        return file
    }

    static func key(remote: String, path: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in Data("\(remote)\u{0}\(path)".utf8) {
            hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}

private struct RemoteFilesKey: EnvironmentKey {
    static let defaultValue: any RemoteFileReading = UnavailableRemoteFiles()
}

extension EnvironmentValues {
    var remoteFiles: any RemoteFileReading {
        get { self[RemoteFilesKey.self] }
        set { self[RemoteFilesKey.self] = newValue }
    }
}
