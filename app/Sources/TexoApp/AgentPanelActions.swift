import Foundation

/// Presentation intent, independent of runtime dictionaries and vendor-specific answer keys.
enum AgentUserInputResponse {
    case answers([String: String])
    case terminal(AgentTerminalAction)
    case cancel
}
enum AgentTerminalAction {
    enum Key { case escape, up, down, enter, space, tab, left, right }
    case choose(String), text(String), key(Key)
    case chooseMany(Set<Int>), answerText(Int, String, selected: Set<Int>? = nil)
    case adjust(Int, Key)

    var answer: String {
        switch self {
        case .choose(let value), .text(let value): value
        case .chooseMany, .answerText, .adjust: "" // Handled as acknowledged menu navigation.
        case .key(.escape): "返回（Esc）"
        case .key(.up): "上一项（↑）"
        case .key(.down): "下一项（↓）"
        case .key(.enter): "继续（Enter）"
        case .key(.space): "切换选择（Space）"
        case .key(.tab): "下一页（Tab）"
        case .key(.left): "向左（←）"
        case .key(.right): "向右（→）"
        }
    }
}

/// Semantic requests from the ViewModel. No native view or controller crosses this boundary.
enum AgentTranscriptLayoutRequest {
    case preserveReadingPosition
}
