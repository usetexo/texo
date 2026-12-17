import Foundation

///
///
public struct PruneWindow: Sendable, Equatable {
    public private(set) var after: String?
    public private(set) var wrapped = false

    public init(after: String? = nil) {
        self.after = after
    }

    public mutating func take(from names: [String], maxCount: Int) -> ArraySlice<String> {
        let start = after.map { cursor in names.firstIndex { $0 > cursor } ?? names.count } ?? 0
        let end = min(names.count, start + max(0, maxCount))
        wrapped = end >= names.count
        after = wrapped ? nil : (end > start ? names[end - 1] : after)
        return names[start..<end]
    }

    public mutating func rewind(to lastDone: String) {
        after = lastDone
        wrapped = false
    }
}
