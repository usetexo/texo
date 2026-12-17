import Foundation

/// One complete NDJSON command. Base64 may contain many slashes; escaping them
/// can double the attachment bytes and exceed the agent's 18 MiB input budget.
public enum AgentInput {
    public static func encoded(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) + Data("\n".utf8)
    }
}
