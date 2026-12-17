import Combine
import TexoCore
import SwiftUI

/// View-owned geometry and native scrolling. A new view restores from the ViewModel's value anchor.
@MainActor
final class AgentTranscriptLayout {
    let history = TranscriptHistoryScroll()
    let bottomEdge = TranscriptBottomEdge()

    func receive(_ request: AgentTranscriptLayoutRequest) {
        switch request {
        case .preserveReadingPosition: history.controller?.preserveReadingPosition()
        }
    }

    func preserveReadingPosition() { receive(.preserveReadingPosition) }
}

private struct TranscriptLayoutKey: EnvironmentKey {
    static let defaultValue: AgentTranscriptLayout? = nil
}

extension EnvironmentValues {
    var transcriptLayout: AgentTranscriptLayout? {
        get { self[TranscriptLayoutKey.self] }
        set { self[TranscriptLayoutKey.self] = newValue }
    }
}
