import CoreGraphics
import Foundation

///
public enum DropSlot: Equatable, Sendable {
    case before
    case into
    case after

    ///
    ///
    public static func at(y: CGFloat, height: CGFloat, canContain: Bool) -> DropSlot {
        guard height > 0 else { return canContain ? .into : .before }
        guard canContain else { return y < height / 2 ? .before : .after }
        let edge = max(height * 0.28, 6)
        if y < edge { return .before }
        if y > height - edge { return .after }
        return .into
    }
}

///
public struct DropPlan: Equatable, Sendable {
    public let container: String?
    public let index: Int

    public init(container: String?, index: Int) {
        self.container = container
        self.index = index
    }
}

///
public struct MoveTarget: Identifiable, Equatable, Sendable {
    public let id: String
    public let path: [String]

    public init(id: String, path: [String]) {
        self.id = id
        self.path = path
    }

    public var label: String { path.joined(separator: " / ") }
}

public extension SidebarLayout {
    ///
    ///
    ///
    ///
    func plan(
        drop payload: DragPayload, onto target: TreeNode?, slot: DropSlot, sessions: [String]
    ) -> DropPlan {
        let id = payload.id

        func end(of container: String?) -> DropPlan {
            DropPlan(container: container, index: siblings(of: container, id, sessions).count)
        }
        func beside(_ target: String, in container: String?) -> DropPlan {
            let list = siblings(of: container, id, sessions)
            guard let position = list.firstIndex(of: target) else { return end(of: container) }
            return DropPlan(container: container, index: slot == .after ? position + 1 : position)
        }

        switch target {
        case nil, .change?, .subagent?:
            return end(of: nil)
        case let .folder(folder, _)?:
            if slot == .into { return end(of: folder.id) }
            return beside(folder.id, in: folder.parent)
        case let .session(hit)?:
            let container = placement[hit.id]
            return beside(hit.id, in: container)
        case let .external(row)?:
            return beside(row.id, in: placement[row.id])
        }
    }

    ///
    func plan(move payload: DragPayload, into folder: String?, sessions: [String]) -> DropPlan {
        DropPlan(container: folder, index: siblings(of: folder, payload.id, sessions).count)
    }

    func siblings(of container: String?, _ dragged: String, _ sessions: [String]) -> [String] {
        orderedChildren(in: container, sessions: sessions).map(\.id).filter { $0 != dragged }
    }

    ///
    func container(of payload: DragPayload) -> String? {
        switch payload {
        case let .folder(id): folder(id)?.parent
        case let .session(id), let .external(id): placement[id]
        }
    }

    ///
    ///
    func moveTargets(for payload: DragPayload) -> [MoveTarget] {
        var skipped: String?
        if case let .folder(id) = payload { skipped = id }

        var out: [MoveTarget] = []
        func walk(_ parent: String?, _ prefix: [String]) {
            for folder in children(of: parent) where folder.id != skipped {
                let path = prefix + [folder.name]
                out.append(MoveTarget(id: folder.id, path: path))
                walk(folder.id, path)
            }
        }
        walk(nil, [])
        return out
    }

    ///
    func orderedSessions(in container: String?, among all: [String]) -> [String] {
        orderedChildren(in: container, sessions: all)
            .filter { $0.kind == .session }.map(\.id)
    }
}
