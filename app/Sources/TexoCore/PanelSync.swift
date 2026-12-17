import Foundation

public struct AgentSyncRequest: Sendable {
    public let after: UInt64?
    public let epoch: String?
    public let before: UInt64?
    public let first: Bool
    public init(after: UInt64? = nil, epoch: String? = nil, before: UInt64? = nil, first: Bool = false) {
        self.after = after; self.epoch = epoch; self.before = before; self.first = first
    }
    func json(session: String) -> [String: Any] {
        var value: [String: Any] = ["seq": 1, "req": "attach_agent", "session": session]
        if let after { value["after"] = after }
        if let epoch { value["epoch"] = epoch }
        if let before { value["before"] = before }
        if first { value["first"] = true }
        return value
    }
}

/// Fragments are private staging data. Only a complete envelope can advance the
/// caller's state/cursor, so a disconnect mid-snapshot leaves its cache intact.
public struct PanelSyncDecoder {
    private var staged: Data?
    public var isStaging: Bool { staged != nil }
    public init() {}
    public mutating func accept(_ line: Data) throws -> Data? {
        try acceptParsed(line)?.data
    }
    public mutating func acceptParsed(_ line: Data) throws -> (data: Data, object: [String: Any])? {
        try autoreleasepool {
            guard let value = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
            switch value["type"] as? String {
            case "panel_sync_begin": staged = Data(); return nil
            case "panel_sync_part":
                guard staged != nil, let part = value["data"] as? String else { throw DecodeError.incomplete }
                staged!.append(contentsOf: part.utf8)
                return nil
            case "panel_sync_end":
                guard let data = staged else { throw DecodeError.incomplete }
                self.staged = nil
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                return (data, object)
            default: return (line, value)
            }
        }
    }
    public enum DecodeError: Error { case incomplete }
}
