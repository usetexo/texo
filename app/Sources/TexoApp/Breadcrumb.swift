import Foundation
import OSLog

///
///
///
/// ```sh
/// /usr/bin/log show --start '2026-09-23 12:50:10' --end '2026-09-23 12:50:21' \
///   --predicate 'subsystem == "com.usetexo.app" AND category == "breadcrumb"'
/// ```
///
enum Breadcrumb {
    private static let logger = Logger(subsystem: "com.usetexo.app", category: "breadcrumb")

    static func note(_ text: String) {
        logger.notice("\(text, privacy: .public)")
    }

    @MainActor private static var decks: [String: [String]] = [:]

    @MainActor
    static func deck(_ name: String, in window: WindowState, ids: [String]) {
        let key = "\(name)@\(window.id.uuidString.prefix(4))"
        let old = decks[key] ?? []
        guard old != ids else { return }
        decks[key] = ids
        let added = ids.filter { !old.contains($0) }
        let removed = old.filter { !ids.contains($0) }
        note("deck \(key) n=\(ids.count) +\(added) -\(removed)")
    }
}
