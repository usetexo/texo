import AppKit
import TexoCore
import Foundation
import SwiftUI

/// Approval content and decisions share their own surface above the composer.
/// Pure AppKit implementation wrapped via NSViewRepresentable for standalone SwiftUI callers.
struct AgentApprovalCard: NSViewRepresentable {
    let approval: AgentStreamApproval
    let agentLabel: String
    let style: AgentPaneStyle
    let supportsSessionApproval: Bool
    let connected: Bool
    let remote: String?
    let cwd: String?
    var confirmingWorkspaceTrust: Bool = false
    let decide: (String) -> Void
    @State private var heightTick = 0
    @Environment(\.openURL) private var openURL

    func makeNSView(context: NSViewRepresentableContext<Self>) -> NativeApprovalCardView {
        let view = NativeApprovalCardView(frame: .zero)
        view.onIntrinsicHeightChanged = {
            DispatchQueue.main.async { heightTick &+= 1 }
        }
        view.configure(
            approval: approval,
            agentLabel: agentLabel,
            style: style,
            supportsSessionApproval: supportsSessionApproval,
            connected: connected,
            remote: remote,
            cwd: cwd,
            confirmingWorkspaceTrust: confirmingWorkspaceTrust,
            openURL: { openURL($0) },
            width: 640,
            decide: decide
        )
        return view
    }

    func updateNSView(_ view: NativeApprovalCardView, context: NSViewRepresentableContext<Self>) {
        _ = heightTick
        let w = view.bounds.width > 1 ? view.bounds.width : 640
        view.configure(
            approval: approval,
            agentLabel: agentLabel,
            style: style,
            supportsSessionApproval: supportsSessionApproval,
            connected: connected,
            remote: remote,
            cwd: cwd,
            confirmingWorkspaceTrust: confirmingWorkspaceTrust,
            openURL: { openURL($0) },
            width: w,
            decide: decide
        )
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: NativeApprovalCardView,
        context: NSViewRepresentableContext<Self>
    ) -> CGSize? {
        _ = heightTick
        let w = max(120, proposal.width ?? (nsView.bounds.width > 1 ? nsView.bounds.width : 640))
        let h = nsView.configure(
            approval: approval,
            agentLabel: agentLabel,
            style: style,
            supportsSessionApproval: supportsSessionApproval,
            connected: connected,
            remote: remote,
            cwd: cwd,
            confirmingWorkspaceTrust: confirmingWorkspaceTrust,
            openURL: { openURL($0) },
            width: w,
            decide: decide
        )
        return CGSize(width: w, height: h)
    }
}
