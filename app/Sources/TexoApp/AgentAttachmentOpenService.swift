import CryptoKit
import Foundation

protocol AgentAttachmentOpening: Sendable {
    func openingURL(for source: URL, name: String) async throws -> URL
    func openingURL(for remote: TranscriptRowSnapshot.RemoteAttachment, name: String,
                    files: any RemoteFileReading) async throws -> URL
}

struct AgentAttachmentOpenService: AgentAttachmentOpening {
    var previewDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("texo-attachment-previews", isDirectory: true)

    static let limit = 20 * 1024 * 1024

    func openingURL(for remote: TranscriptRowSnapshot.RemoteAttachment, name: String,
                    files: any RemoteFileReading) async throws -> URL {
        let bytes = try await files.attachment(
            remote: remote.remote, session: remote.session, name: remote.stored, limit: Self.limit
        )
        try Task.checkCancellation()
        let leaf = (name as NSString).lastPathComponent
        let safeName = leaf.isEmpty || leaf == "." || leaf == ".." ? "attachment" : leaf
        return try RemoteFileCache().store(
            bytes, remote: remote.remote, path: "\(remote.session)/\(remote.stored)", name: safeName
        )
    }

    func openingURL(for source: URL, name: String) async throws -> URL {
        let job = Task.detached(priority: .userInitiated) {
            guard source.isFileURL else { throw AgentAttachmentService.AttachmentError.notFile(name) }
            let values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else { throw AgentAttachmentService.AttachmentError.notFile(name) }
            let limit = 20 * 1024 * 1024
            guard (values.fileSize ?? 0) <= limit else { throw AgentAttachmentService.AttachmentError.tooLarge(name) }
            let leaf = (name as NSString).lastPathComponent
            let safeName = leaf.isEmpty || leaf == "." || leaf == ".." ? "attachment" : leaf
            guard source.pathExtension.lowercased() != (safeName as NSString).pathExtension.lowercased() else { return source }
            let key = SHA256.hash(data: Data(source.path.utf8)).map { String(format: "%02x", $0) }.joined()
            let folder = previewDirectory.appendingPathComponent(key, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let file = try FileHandle(forReadingFrom: source)
            defer { try? file.close() }
            let bytes = try file.read(upToCount: limit + 1) ?? Data()
            guard bytes.count <= limit else { throw AgentAttachmentService.AttachmentError.tooLarge(name) }
            try Task.checkCancellation()
            let destination = folder.appendingPathComponent(safeName)
            try bytes.write(to: destination, options: .atomic)
            return destination
        }
        return try await withTaskCancellationHandler {
            let url = try await job.value
            try Task.checkCancellation()
            return url
        } onCancel: { job.cancel() }
    }
}
