import Foundation

public struct AgentFileCitation: Equatable, Sendable {
    public let path: String

    public static func parse(_ line: String) -> Self? {
        let parsed: String? = LayoutKernel.reduceOptional("agent_file_citation_parse", ["line": line])
        return parsed.map(Self.init(path:))
    }

    public var name: String { (path as NSString).lastPathComponent }
    public var url: URL { URL(fileURLWithPath: path) }

    public var markdown: String {
        let escaped = name.reduce(into: "") { result, character in
            if character == "&" { result.append("&amp;"); return }
            if "\\`*_{}[]()<>!".contains(character) { result.append("\\") }
            result.append(character)
        }
        let destination = url.absoluteString.replacingOccurrences(of: "&", with: "%26")
        return "[\(escaped)](<\(destination)>)"
    }
}
