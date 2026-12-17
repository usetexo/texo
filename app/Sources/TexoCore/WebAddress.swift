import Foundation

public enum WebAddress {
    public static let blank = "about:blank"

    public struct Address: Equatable, Sendable {
        public var url: String
        public var credential: WebCredential?
    }

    private struct SplitPayload: Decodable {
        let url: String
        let user: String?
        let password: String?
    }

    public static func normalize(_ raw: String) -> String {
        split(raw).url
    }

    public static func normalizePaneLink(_ raw: String, directory: String?) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRelativePanePath(text) else { return normalize(text) }
        guard let directory, directory.hasPrefix("/") else { return nil }

        let base = URL(fileURLWithPath: directory, isDirectory: true)
        return URL(fileURLWithPath: text.removingPercentEncoding ?? text, isDirectory: false, relativeTo: base)
            .absoluteURL.standardized.absoluteString
    }

    private static func isRelativePanePath(_ text: String) -> Bool {
        if text.hasPrefix("./") || text.hasPrefix("../") { return true }
        let first = text.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard !first.isEmpty, first != "~", !first.contains("@"),
              first.lowercased() != "localhost" else { return false }
        if text[first.endIndex...].first == "/" {
            return !first.contains(":") && (first.hasPrefix(".") || !first.contains("."))
        }
        let name = first.contains(":") ? Files.splitLocation(String(first)).path : String(first)
        return !name.contains(":") && (name.hasPrefix(".") || Files.hasKnownFileExtension(name))
    }

    public static func split(_ raw: String) -> Address {
        let payload: SplitPayload = LayoutKernel.reduce("web_split_url", [
            "raw": raw,
            "homeDir": NSHomeDirectory(),
            "stripUserInfo": true,
            "expandLocalPath": true,
        ])
        let credential = payload.user.map { WebCredential(user: $0, password: payload.password ?? "") }
        return Address(url: payload.url, credential: credential)
    }

    public static func forDisplay(_ url: String) -> String {
        LayoutKernel.reduce("web_for_display", ["url": url])
    }
}
