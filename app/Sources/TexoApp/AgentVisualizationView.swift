import CEFBridge
import TexoCore
import SwiftUI

struct AgentVisualizationView: View {
    let visualization: AgentVisualization
    var remote: String? = nil
    @StateObject private var model = AgentVisualizationViewModel()
    @State private var expanded = false
    @Environment(\.remoteFiles) private var remoteFiles

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: DesignTokens.Space.small) {
                Label(visualization.name, systemImage: "rectangle.and.hand.point.up.left")
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Reload Preview File")
                    .accessibilityLabel("Refresh Preview")
                Button { expanded = true } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                    .help("Zoom Preview")
                    .accessibilityLabel("Zoom Preview")
                    .disabled(model.html == nil)
            }
            .font(.system(size: MacType.secondary))
            .buttonStyle(.plain)
            .padding(DesignTokens.Space.treeIndent)
            Divider()
            if let failure = model.failure {
                VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
                    Text(L10n.tr("Could not load preview")).fontWeight(.medium)
                    Text(failure).foregroundStyle(AppTheme.mutedText)
                    Text(visualization.path).foregroundStyle(AppTheme.mutedText).textSelection(.enabled)
                }
                .font(.system(size: MacType.secondary))
                .padding(DesignTokens.Space.regular)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if let html = model.html {
                AgentVisualizationWebView(html: html, revision: model.loadedRevision)
                    .frame(height: visualization.wide ? 560 : 420)
            } else {
                ProgressView("Loading preview…").padding(20)
            }
        }
        .background(AppTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: MacRadius.medium))
        .overlay(RoundedRectangle(cornerRadius: MacRadius.medium).strokeBorder(AppTheme.hairline))
        .task(id: model.revision) { await model.load(visualization, remote: remote, files: remoteFiles) }
        .sheet(isPresented: $expanded) {
            VStack(spacing: 0) {
                HStack {
                    Text(visualization.name).lineLimit(1)
                    Spacer()
                    Button("Close") { expanded = false }.keyboardShortcut(.cancelAction)
                }.padding(12)
                Divider()
                if let html = model.html { AgentVisualizationWebView(html: html, revision: model.loadedRevision) }
            }
            .frame(width: expandedSize.width, height: expandedSize.height)
        }
    }

    private var expandedSize: NSSize {
        let screen = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1200, height: 900)
        return NSSize(width: min(visualization.wide ? 1100 : 820, screen.width * 0.9),
                      height: min(800, screen.height * 0.85))
    }

}

@MainActor
func makeVisualizationChromiumView(frame: NSRect) -> CTXChromiumView {
    if !WebEngine.isReady { WebEngine.bootstrap() }
    return CTXChromiumView(frame: frame, cachePath: nil, initialURL: "about:blank")
}

struct AgentVisualizationWebView: NSViewRepresentable {
    let html: String
    var revision = 0

    func makeCoordinator() -> Keeper { Keeper() }

    func makeNSView(context: NSViewRepresentableContext<Self>) -> CTXChromiumView {
        let view = makeVisualizationChromiumView(frame: .zero)
        view.delegate = context.coordinator
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: CTXChromiumView, context: NSViewRepresentableContext<Self>) {
        guard context.coordinator.html != html || context.coordinator.revision != revision else { return }
        context.coordinator.html = html
        context.coordinator.revision = revision
        view.loadHTML(AgentVisualization.document(html: html))
    }

    static func dismantleNSView(_ view: CTXChromiumView, coordinator _: Keeper) {
        view.stopLoading()
        view.delegate = nil
        view.closeBrowser()
    }

    final class Keeper: NSObject, CTXChromiumViewDelegate {
        var html: String?
        var revision = -1

        func chromiumView(_ view: CTXChromiumView, shouldStartNavigationTo url: String, isRedirect _: Bool) -> Bool {
            url.hasPrefix("about:") || url.hasPrefix("data:")
        }
    }
}
