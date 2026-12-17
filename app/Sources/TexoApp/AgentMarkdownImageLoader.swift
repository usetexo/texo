import AppKit
import TexoCore
import ImageIO
import SwiftUI

enum AgentMarkdownImageLoader {
    struct Loaded: @unchecked Sendable {
        let image: CGImage
        var source: Data? = nil

        var nsImage: NSImage { NSImage(cgImage: image, size: .zero) }
        var originalImage: NSImage? { source.flatMap { NSImage(data: $0) } }
    }

    ///
    static func load(
        _ source: AgentMarkdownImage, directory: String?, remote: String?,
        files: any RemoteFileReading,
        allowRemoteFetch: Bool = false,
        session: URLSession = RemoteURLSecurity.ephemeralSession,
        resolver: @escaping RemoteURLSecurity.HostResolver = RemoteURLSecurity.systemResolveHost
    ) async throws -> Loaded {
        let job = Task.detached(priority: .userInitiated) {
            let data = try await Self.data(
                source,
                directory: directory,
                remote: remote,
                files: files,
                allowRemoteFetch: allowRemoteFetch,
                session: session,
                resolver: resolver
            )
            guard let image = decode(data) else { throw AgentMarkdownImage.ImageError.invalidImage }
            return Loaded(image: image, source: remote == nil ? nil : data)
        }
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    private static func data(
        _ source: AgentMarkdownImage, directory: String?, remote: String?,
        files: any RemoteFileReading,
        allowRemoteFetch: Bool,
        session: URLSession,
        resolver: RemoteURLSecurity.HostResolver
    ) async throws -> Data {
        let url = try source.resolvedURL(directory: directory, remote: nil)
        guard url.isFileURL else {
            guard allowRemoteFetch else { throw AgentMarkdownImage.ImageError.remoteLoadRequired }
            return try await download(url, session: session, resolver: resolver)
        }
        if let remote {
            return try await files.data(
                remote: remote, path: try source.remotePath(directory: directory),
                limit: AgentMarkdownImage.byteLimit
            )
        }
        return try AgentMarkdownImage.readLocalData(url)
    }

    static func download(
        _ url: URL,
        session: URLSession = RemoteURLSecurity.ephemeralSession,
        resolver: RemoteURLSecurity.HostResolver = RemoteURLSecurity.systemResolveHost
    ) async throws -> Data {
        do {
            try RemoteURLSecurity.validateRemoteHTTPURL(url, resolver: resolver)
        } catch RemoteURLSecurity.ValidationError.unsupportedScheme {
            throw AgentMarkdownImage.ImageError.unsupported
        } catch {
            throw AgentMarkdownImage.ImageError.blockedHost
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode)
        else { throw AgentMarkdownImage.ImageError.invalidImage }
        guard response.expectedContentLength <= AgentMarkdownImage.byteLimit
        else { throw AgentMarkdownImage.ImageError.tooLarge }
        var buffer = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard buffer.count < AgentMarkdownImage.byteLimit else { throw AgentMarkdownImage.ImageError.tooLarge }
            buffer.append(byte)
        }
        return buffer
    }

    private static func decode(_ data: Data) -> CGImage? {
        guard let decoder = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(decoder, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }
}
