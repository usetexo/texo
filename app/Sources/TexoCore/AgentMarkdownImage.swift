import Foundation

public struct AgentMarkdownImage: Hashable, Sendable {
    public let destination: URL
    public let name: String

    public init(destination: URL, name: String) {
        self.destination = destination
        self.name = name
    }

    public var isRemoteHTTP: Bool {
        guard let scheme = destination.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    public var remoteHostDisplay: String {
        if let host = destination.host, !host.isEmpty { return host }
        return destination.absoluteString
    }

    public static func parse(_ line: String) -> Self? {
        guard line.hasPrefix("!["), line.hasSuffix(")"), !line.dropFirst(2).contains("!["),
              let parsed = try? AttributedString(markdown: line, options: .init(
                interpretedSyntax: .inlineOnlyPreservingWhitespace)),
              let first = parsed.runs.first, let url = first.imageURL,
              parsed.runs.allSatisfy({ $0.imageURL == url }) else { return nil }
        let alt = String(parsed.characters)
        return Self(destination: url, name: alt == "\u{fffc}" ? url.lastPathComponent : alt)
    }

    public func resolvedURL(directory: String?, remote: String?) throws -> URL {
        if let scheme = destination.scheme?.lowercased(), scheme != "file" {
            guard scheme == "https" || scheme == "http" else { throw ImageError.unsupported }
            return destination
        }
        guard remote == nil else { throw ImageError.remote }
        if destination.isFileURL {
            guard destination.host == nil || destination.host == "" || destination.host == "localhost"
            else { throw ImageError.unsupported }
            return destination
        }
        let path = destination.path
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        guard let directory, directory.hasPrefix("/") else { throw ImageError.noDirectory }
        return URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: directory, isDirectory: true))
            .standardizedFileURL
    }

    ///
    public func remotePath(directory: String?) throws -> String {
        if destination.isFileURL {
            guard destination.host == nil || destination.host == "" || destination.host == "localhost"
            else { throw ImageError.unsupported }
            return destination.path
        }
        let path = destination.path
        if path.hasPrefix("/") { return path }
        guard let directory, directory.hasPrefix("/") else { throw ImageError.noDirectory }
        return URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: directory, isDirectory: true))
            .standardizedFileURL.path
    }

    public static let byteLimit = 16 * 1024 * 1024

    public static func readLocalData(_ url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw ImageError.notAFile }
        guard (values.fileSize ?? 0) <= byteLimit else { throw ImageError.tooLarge }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: byteLimit + 1) ?? Data()
        guard data.count <= byteLimit else { throw ImageError.tooLarge }
        return data
    }

    public enum ImageError: LocalizedError, Equatable {
        case unsupported, remote, noDirectory, notAFile, tooLarge, invalidImage, remoteLoadRequired, blockedHost

        public var errorDescription: String? {
            switch self {
            case .unsupported: "不支持这个图片地址，请打开链接查看"
            case .remote: "图片位于远端，暂不支持在本机内嵌显示"
            case .noDirectory: "找不到图片的相对目录"
            case .notAFile: "图片路径不是普通文件"
            case .tooLarge: "图片超过 16 MB，请打开文件查看"
            case .invalidImage: "无法解码图片文件"
            case .remoteLoadRequired: L10n.tr("Remote images are not loaded automatically. Click to load.")
            case .blockedHost: L10n.tr("Blocked remote image address (loopback, private, or unresolvable host).")
            }
        }
    }
}
