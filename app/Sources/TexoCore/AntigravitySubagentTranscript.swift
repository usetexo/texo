import Foundation

/// Read-only parser for local Antigravity subagent transcripts stored at
/// `<brainRoot>/<conversationId>/.system_generated/logs/transcript.jsonl`.
public struct AntigravitySubagentTranscript: Equatable, Sendable {
    public struct ToolCall: Identifiable, Equatable, Sendable {
        public let id: String
        public let name: String
        public let summary: String?

        public init(id: String, name: String, summary: String? = nil) {
            self.id = id
            self.name = name
            self.summary = summary
        }
    }

    public struct MediaItem: Identifiable, Equatable, Sendable {
        public let id: String
        public let mimeType: String
        public let uri: String

        public init(id: String, mimeType: String, uri: String) {
            self.id = id
            self.mimeType = mimeType
            self.uri = uri
        }
    }

    public struct Entry: Identifiable, Equatable, Sendable {
        public enum Role: String, Equatable, Sendable {
            case prompt
            case assistant
            case toolOutput
            case error
            case system
        }

        public let id: Int
        public let role: Role
        public let type: String
        public let status: String
        public let createdAt: String?
        public let model: String?
        public let thinking: String?
        public let content: String?
        public let toolCalls: [ToolCall]
        public let media: [MediaItem]
        public let inputTokens: Int?
        public let outputTokens: Int?

        public init(
            id: Int,
            role: Role,
            type: String,
            status: String,
            createdAt: String? = nil,
            model: String? = nil,
            thinking: String? = nil,
            content: String? = nil,
            toolCalls: [ToolCall] = [],
            media: [MediaItem] = [],
            inputTokens: Int? = nil,
            outputTokens: Int? = nil
        ) {
            self.id = id
            self.role = role
            self.type = type
            self.status = status
            self.createdAt = createdAt
            self.model = model
            self.thinking = thinking
            self.content = content
            self.toolCalls = toolCalls
            self.media = media
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
        }
    }

    public let entries: [Entry]
    public let truncated: Bool

    public init(entries: [Entry], truncated: Bool = false) {
        self.entries = entries
        self.truncated = truncated
    }

    public static func validConversationID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 128 else { return false }
        guard !id.contains("/"), !id.contains("\\"), !id.contains(".."), !id.contains("\0") else {
            return false
        }
        return id.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_"
        }
    }

    public static func defaultBrainRoot(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let configured = environment["ANTIGRAVITY_BRAIN_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty
        {
            return URL(fileURLWithPath: configured, isDirectory: true)
        }
        return home
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("antigravity-cli", isDirectory: true)
            .appendingPathComponent("brain", isDirectory: true)
    }

    public static func transcriptURL(
        conversationID: String,
        brainRoot: URL = defaultBrainRoot()
    ) -> URL? {
        guard validConversationID(conversationID) else { return nil }
        return brainRoot
            .appendingPathComponent(conversationID, isDirectory: true)
            .appendingPathComponent(".system_generated", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("transcript.jsonl", isDirectory: false)
    }

    public static func load(
        conversationID: String,
        brainRoot: URL = defaultBrainRoot(),
        maxBytes: Int = 512 * 1024
    ) -> AntigravitySubagentTranscript? {
        guard let url = transcriptURL(conversationID: conversationID, brainRoot: brainRoot),
              let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }

        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize > 0 else { return AntigravitySubagentTranscript(entries: [], truncated: false) }

        let truncated: Bool
        let startOffset: UInt64
        if fileSize > UInt64(maxBytes) {
            truncated = true
            startOffset = fileSize - UInt64(maxBytes)
        } else {
            truncated = false
            startOffset = 0
        }
        do {
            try handle.seek(toOffset: startOffset)
        } catch {
            return nil
        }
        let rawData = handle.readDataToEndOfFile()
        var text = String(decoding: rawData, as: UTF8.self)
        if truncated, let newline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: newline)...])
        }
        return parse(jsonl: text, truncated: truncated)
    }

    public static func parse(jsonl: String, truncated: Bool = false) -> AntigravitySubagentTranscript {
        var entries: [Entry] = []
        var fallbackIndex = 0
        for rawLine in jsonl.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  let data = line.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }

            let stepIndex = (object["step_index"] as? NSNumber)?.intValue ?? fallbackIndex
            fallbackIndex = max(fallbackIndex + 1, stepIndex + 1)

            let source = (object["source"] as? String ?? "").uppercased()
            let type = (object["type"] as? String ?? "").uppercased()
            let status = (object["status"] as? String ?? "").uppercased()
            let createdAt = trimmedNonEmpty(object["created_at"] as? String)
            let model = trimmedNonEmpty(object["model"] as? String)
            let thinking = trimmedNonEmpty(object["thinking"] as? String)
            let rawContent = trimmedNonEmpty(object["content"] as? String)
            let inputTokens = (object["input_tokens"] as? NSNumber)?.intValue
            let outputTokens = (object["output_tokens"] as? NSNumber)?.intValue

            let toolCalls = parseToolCalls(object["tool_calls"] as? [[String: Any]] ?? [], stepIndex: stepIndex)
            let media = parseMedia(object["media"] as? [[String: Any]] ?? [], stepIndex: stepIndex)

            let (role, content) = classify(
                source: source, type: type, status: status, rawContent: rawContent,
                thinking: thinking, toolCalls: toolCalls
            )
            if content == nil, thinking == nil, toolCalls.isEmpty, media.isEmpty {
                continue
            }
            entries.append(Entry(
                id: stepIndex,
                role: role,
                type: type,
                status: status,
                createdAt: createdAt,
                model: model,
                thinking: thinking,
                content: content,
                toolCalls: toolCalls,
                media: media,
                inputTokens: inputTokens,
                outputTokens: outputTokens
            ))
        }
        return AntigravitySubagentTranscript(entries: entries, truncated: truncated)
    }

    private static func classify(
        source: String,
        type: String,
        status: String,
        rawContent: String?,
        thinking: String?,
        toolCalls: [ToolCall]
    ) -> (Entry.Role, String?) {
        if type == "ERROR" || status == "ERROR" || status == "FAILED" {
            return (.error, rawContent)
        }
        if type == "USER_INPUT" || source == "USER" {
            return (.prompt, rawContent)
        }
        if type == "SYSTEM_MESSAGE" || source == "SYSTEM" {
            if let extracted = extractSystemMessageContent(rawContent) {
                return (.prompt, extracted)
            }
            return (.system, rawContent)
        }
        if type == "PLANNER_RESPONSE" || thinking != nil || !toolCalls.isEmpty {
            return (.assistant, rawContent)
        }
        if type == "GENERIC" {
            return (.toolOutput, rawContent)
        }
        if source == "MODEL" {
            return (.assistant, rawContent)
        }
        return (.system, rawContent)
    }

    private static func extractSystemMessageContent(_ raw: String?) -> String? {
        guard let raw, let marker = raw.range(of: "content=") else { return nil }
        var body = String(raw[marker.upperBound...])
        if let close = body.range(of: "</SYSTEM_MESSAGE>", options: .backwards) {
            body = String(body[..<close.lowerBound])
        }
        return trimmedNonEmpty(body)
    }

    private static func parseToolCalls(_ raw: [[String: Any]], stepIndex: Int) -> [ToolCall] {
        raw.enumerated().compactMap { offset, item in
            guard let name = trimmedNonEmpty(item["name"] as? String) else { return nil }
            let summary = summarizeToolArgs(item["args"] as? [String: Any])
            return ToolCall(id: "\(stepIndex)-\(offset)-\(name)", name: name, summary: summary)
        }
    }

    private static func summarizeToolArgs(_ args: [String: Any]?) -> String? {
        guard let args, !args.isEmpty else { return nil }
        let preferredKeys = [
            "CommandLine", "command", "Path", "path", "TargetFile", "Query", "query",
            "ImageName", "Prompt", "Message", "Role", "Url", "url"
        ]
        for key in preferredKeys {
            if let value = args[key], let formatted = stringifyArg(value) {
                return truncate(formatted, limit: 180)
            }
        }
        for key in args.keys.sorted() {
            if let value = args[key], let formatted = stringifyArg(value) {
                return truncate("\(key): \(formatted)", limit: 180)
            }
        }
        return nil
    }

    private static func stringifyArg(_ value: Any) -> String? {
        if var text = value as? String {
            // Antigravity transcript often stores string args JSON-quoted inside a string.
            if text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\""),
               let data = text.data(using: .utf8),
               let decoded = try? JSONDecoder().decode(String.self, from: data)
            {
                text = decoded
            }
            let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return collapsed.isEmpty ? nil : collapsed
        }
        if let num = value as? NSNumber {
            return num.stringValue
        }
        return nil
    }

    private static func parseMedia(_ raw: [[String: Any]], stepIndex: Int) -> [MediaItem] {
        raw.enumerated().compactMap { offset, item in
            guard let uri = trimmedNonEmpty(item["uri"] as? String) else { return nil }
            let mime = trimmedNonEmpty(item["mime_type"] as? String) ?? "application/octet-stream"
            return MediaItem(id: "\(stepIndex)-m-\(offset)", mimeType: mime, uri: uri)
        }
    }

    private static func trimmedNonEmpty(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit - 1)) + "…"
    }
}
