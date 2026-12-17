///
import TexoCore

struct SessionCardInfo: Equatable {
    let title: String
    let state: String
    var status: DesignTokens.State = .paused
    let facts: [(String, String)]

    static func == (a: SessionCardInfo, b: SessionCardInfo) -> Bool {
        a.title == b.title && a.state == b.state && a.status == b.status
            && a.facts.map { $0.0 + "\u{1}" + $0.1 } == b.facts.map { $0.0 + "\u{1}" + $0.1 }
    }
}
