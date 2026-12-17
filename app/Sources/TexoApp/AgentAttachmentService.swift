import AppKit
import TexoCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct PendingAttachment: Identifiable, Equatable {
    let id = UUID()
    let name: String
    let mime: String
    let data: Data
    let preview: NSImage?

    static func == (lhs: PendingAttachment, rhs: PendingAttachment) -> Bool { lhs.id == rhs.id }
}

struct AgentAttachmentFile: Sendable {
    let data: Data
    let name: String
    let mime: String
}
protocol AgentAttachmentReading: Sendable {
    func read(_ url: URL) async throws -> AgentAttachmentFile
}
struct AgentAttachmentService: AgentAttachmentReading {
    func read(_ url: URL) async throws -> AgentAttachmentFile {
        try await Task.detached(priority: .userInitiated) {
            guard url.isFileURL else { throw AttachmentError.notFile(url.lastPathComponent) }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else { throw AttachmentError.notFile(url.lastPathComponent) }
            guard (values.fileSize ?? 0) <= 20 * 1024 * 1024 else { throw AttachmentError.tooLarge(url.lastPathComponent) }
            let type = UTType(filenameExtension: url.pathExtension)
            return try AgentAttachmentFile(data: Data(contentsOf: url), name: url.lastPathComponent,
                mime: type?.preferredMIMEType ?? "application/octet-stream")
        }.value
    }
    static func directory(session: String) -> URL {
        URL(fileURLWithPath: Paths.root(), isDirectory: true)
            .appendingPathComponent("agents", isDirectory: true)
            .appendingPathComponent(session, isDirectory: true)
            .appendingPathComponent("attachments", isDirectory: true)
    }
    static func thumbnail(at url: URL, maxPixel: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
    enum AttachmentError: LocalizedError {
        case notFile(String), tooLarge(String)
        var errorDescription: String? {
            switch self {
            case .notFile(let name): L10n.tr("Choose a file. Folders cannot be attached: %@", name)
            case .tooLarge(let name): L10n.tr("%@ exceeds the 20 MB limit", name)
            }
        }
    }
}
