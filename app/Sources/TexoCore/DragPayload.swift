import Foundation

///
public enum DragPayload: Equatable, Sendable {
    case folder(String)
    case session(String)
    case external(String)

    public var text: String {
        switch self {
        case let .folder(id): "f:\(id)"
        case let .session(id): "s:\(id)"
        case let .external(id): "x:\(id)"
        }
    }

    public var id: String {
        switch self {
        case let .folder(id), let .session(id), let .external(id): id
        }
    }

    ///
    public var kind: NodeKind {
        switch self {
        case .folder: .folder
        case .session, .external: .session
        }
    }

    public init?(text: String) {
        let parts = text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[1].isEmpty else { return nil }
        switch parts[0] {
        case "f": self = .folder(String(parts[1]))
        case "s": self = .session(String(parts[1]))
        case "x": self = .external(String(parts[1]))
        default: return nil
        }
    }
}

#if DEBUG
    extension DragPayload: CustomStringConvertible {
        public var description: String { text }
    }
#endif
