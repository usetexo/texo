import AppKit
import TexoCore
import SwiftUI

/// Pure AppKit composer container wrapped via NSViewRepresentable for standalone probes.
struct AgentComposerView: NSViewRepresentable {
    let model: AgentStreamModel
    var style: AgentPaneStyle
    @State private var heightTick = 0
    @Environment(\.windowState) private var windowState
    @Environment(\.openURL) private var openURL

    init(model: AgentStreamModel, style: AgentPaneStyle) {
        self.model = model
        self.style = style
    }

    func makeNSView(context: NSViewRepresentableContext<Self>) -> AgentComposerContainerNSView {
        let view = AgentComposerContainerNSView(model: model, style: style)
        view.windowID = windowState?.id
        view.openURLHandler = { openURL($0) }
        view.onIntrinsicHeightChanged = {
            DispatchQueue.main.async { heightTick &+= 1 }
        }
        _ = view.syncAndLayout(width: 640)
        return view
    }

    func updateNSView(_ view: AgentComposerContainerNSView, context: NSViewRepresentableContext<Self>) {
        _ = heightTick
        view.windowID = windowState?.id
        view.openURLHandler = { openURL($0) }
        view.rebind(model: model, style: style)
        if view.bounds.width > 1 {
            _ = view.syncAndLayout(width: view.bounds.width)
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: AgentComposerContainerNSView,
        context: NSViewRepresentableContext<Self>
    ) -> CGSize? {
        _ = heightTick
        let w = max(120, proposal.width ?? (nsView.bounds.width > 1 ? nsView.bounds.width : 640))
        let h = nsView.syncAndLayout(width: w)
        return CGSize(width: w, height: h)
    }

    static func dismantleNSView(_ nsView: AgentComposerContainerNSView, coordinator: ()) {
        nsView.model.bindBackgroundTaskWindow(nil)
    }
}
