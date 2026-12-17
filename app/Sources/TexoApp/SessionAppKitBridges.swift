import AppKit
import TexoCore
import SwiftUI

// MARK: - Thin Boundary Adapters for Outer SwiftUI Callers & Probes

struct AgentStreamView: NSViewRepresentable, Equatable {
    nonisolated static func == (lhs: AgentStreamView, rhs: AgentStreamView) -> Bool {
        lhs.model === rhs.model
            && lhs.customLayout === rhs.customLayout
            && lhs.style.bodySize == rhs.style.bodySize
            && lhs.style.columnWidth == rhs.style.columnWidth
            && lhs.style.typeface == rhs.style.typeface
    }

    let model: AgentStreamModel
    var style: AgentPaneStyle = .current
    var customLayout: AgentTranscriptLayout? = nil
    @Environment(\.openURL) private var openURL
    @Environment(\.remoteFiles) private var remoteFiles
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.windowState) private var windowState

    static var sharesComposerGate: Bool { AgentStreamPaneNSView.sharesComposerGate }

    init(model: AgentStreamModel, style: AgentPaneStyle = .current, layout: AgentTranscriptLayout? = nil) {
        self.model = model
        self.style = style
        self.customLayout = layout
    }

    func makeNSView(context: NSViewRepresentableContext<Self>) -> AgentStreamPaneNSView {
        let view = AgentStreamPaneNSView(model: model, style: style, layout: customLayout ?? AgentTranscriptLayout())
        let open = openURL
        view.openURLHandler = { open($0) }
        view.remoteFiles = remoteFiles
        view.isPaneEnabled = isEnabled
        view.windowID = windowState?.id
        view.syncAll()
        return view
    }

    func updateNSView(_ view: AgentStreamPaneNSView, context: NSViewRepresentableContext<Self>) {
        let open = openURL
        view.openURLHandler = { open($0) }
        view.remoteFiles = remoteFiles
        let envChanged = view.isPaneEnabled != isEnabled || view.windowID != windowState?.id
        view.isPaneEnabled = isEnabled
        view.windowID = windowState?.id
        let targetLayout = customLayout ?? view.transcriptLayout
        if view.model !== model
            || view.transcriptLayout !== targetLayout
            || view.style.bodySize != style.bodySize
            || view.style.columnWidth != style.columnWidth
            || view.style.typeface != style.typeface
        {
            view.rebindIfNeeded(model: model, style: style, layout: targetLayout)
        } else if envChanged {
            view.syncTranscriptAndOverlay()
        }
    }

    static func dismantleNSView(_ view: AgentStreamPaneNSView, coordinator: ()) {
        view.stop()
    }
}

struct TranscriptTableView: NSViewRepresentable {
    let model: AgentStreamModel
    let layout: AgentTranscriptLayout
    let entries: [TranscriptListEntry]
    let revision: UInt64
    let presentationSerial: UInt64
    let tailUpdate: AgentStreamModel.PresentationTailUpdate?
    let proseStyle: TranscriptProseStyle
    var onOpenImage: ((AgentImagePreviewItem) -> Void)? = nil

    init(
        model: AgentStreamModel,
        layout: AgentTranscriptLayout,
        entries: [TranscriptListEntry],
        revision: UInt64,
        presentationSerial: UInt64,
        tailUpdate: AgentStreamModel.PresentationTailUpdate?,
        proseStyle: TranscriptProseStyle,
        onOpenImage: ((AgentImagePreviewItem) -> Void)? = nil,
        content: ((TranscriptListEntry) -> AnyView)? = nil
    ) {
        self.model = model
        self.layout = layout
        self.entries = entries
        self.revision = revision
        self.presentationSerial = presentationSerial
        self.tailUpdate = tailUpdate
        self.proseStyle = proseStyle
        self.onOpenImage = onOpenImage
        _ = content
    }

    func makeCoordinator() -> TranscriptTableCoordinator {
        TranscriptTableCoordinator(model: model, layout: layout, proseStyle: proseStyle)
    }

    func makeNSView(context: NSViewRepresentableContext<Self>) -> TranscriptTableScrollView {
        let scroll = context.coordinator.makeScrollView()
        scroll.isHidden = !model.paneGate.isVisible
        return scroll
    }

    func updateNSView(_ scroll: TranscriptTableScrollView, context: NSViewRepresentableContext<Self>) {
        let visible = model.paneGate.isVisible
        scroll.isHidden = !visible
        let env = context.environment
        let openURL = env.openURL
        context.coordinator.updateNative(
            entries: entries,
            revision: revision,
            presentationSerial: presentationSerial,
            tailUpdate: tailUpdate,
            isDark: env.colorScheme != .light,
            isEnabled: env.isEnabled,
            remoteFiles: env.remoteFiles,
            openURL: { openURL($0) },
            openImage: onOpenImage,
            proseStyle: proseStyle
        )
        context.coordinator.syncPaneVisibility(visible)
    }

    static func dismantleNSView(_ scroll: TranscriptTableScrollView, coordinator: TranscriptTableCoordinator) {
        coordinator.stop()
    }
}

struct WebSessionMenu {
    let sessionID: String
    let fallback: Session?
    let model: WorkspaceModel

    init(session: Session, model: WorkspaceModel) {
        self.sessionID = session.id
        self.fallback = session
        self.model = model
    }

    init(sessionID: String, model: WorkspaceModel) {
        self.sessionID = sessionID
        self.fallback = nil
        self.model = model
    }
}

struct SessionTopBar: NSViewRepresentable {
    let session: Session
    let model: WorkspaceModel
    var column: WorkspaceModel.PaneColumn = .left
    var openedChange: WorkspaceModel.OpenedChange?
    var remoteLabels: [String: String] = [:]
    @Environment(\.windowState) private var windowState

    func makeNSView(context: NSViewRepresentableContext<Self>) -> SessionTopBarNSView {
        let view = SessionTopBarNSView(
            session: session,
            model: model,
            column: column,
            openedChange: openedChange,
            remoteLabels: remoteLabels
        )
        view.windowState = windowState
        return view
    }

    func updateNSView(_ view: SessionTopBarNSView, context: NSViewRepresentableContext<Self>) {
        view.update(
            session: session,
            model: model,
            column: column,
            openedChange: openedChange,
            remoteLabels: remoteLabels,
            windowState: windowState
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SessionTopBarNSView, context: NSViewRepresentableContext<Self>) -> CGSize? {
        let w = proposal.width ?? 720
        return CGSize(width: w, height: AppTheme.topBarHeight)
    }
}

struct WebToolbar: NSViewRepresentable {
    let source: WebPaneView
    @ObservedObject var pane: WebPane
    @ObservedObject var downloads: WebDownloads
    let anchor: WebDownloadAnchor
    let toggleDownloads: () -> Void
    @Environment(\.windowState) private var windowState

    func makeNSView(context: NSViewRepresentableContext<Self>) -> NativeWebToolbar {
        let view = NativeWebToolbar(frame: .zero)
        anchor.toolbar = view
        return view
    }

    func updateNSView(_ view: NativeWebToolbar, context: NSViewRepresentableContext<Self>) {
        let buildMenu: (() -> NSMenu)?
        if source.onSelectProfile != nil { buildMenu = { source.profileMenu() } }
        else { buildMenu = nil }
        let name = source.profileName ?? (buildMenu == nil ? nil : AppSettings.defaultWebProfileName)
        view.update(pane: pane, active: source.isVisible && source.isFocused,
                    focus: source.focusRequest, addressFocus: source.addressFocusRequest,
                    profile: name,
                    engine: source.engineLabel, profileMenu: buildMenu,
                    toggleDownloads: toggleDownloads,
                    session: source.sessionMenu,
                    windowState: windowState, close: source.onCloseColumn)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeWebToolbar, context: NSViewRepresentableContext<Self>) -> CGSize? {
        CGSize(width: proposal.width ?? 720, height: AppTheme.topBarHeight)
    }
}

struct AgentHistoryPreview: NSViewRepresentable {
    let session: Session
    let access: AgentHistoryAccess?
    var reason: String = "Origin machine offline"
    @Environment(\.openURL) private var openURL
    @Environment(\.windowState) private var windowState
    @Environment(\.remoteFiles) private var remoteFiles

    func makeNSView(context: NSViewRepresentableContext<Self>) -> AgentHistoryPreviewNSView {
        let view = AgentHistoryPreviewNSView(session: session, access: access, reason: reason)
        let open = openURL
        view.update(
            session: session,
            access: access,
            reason: reason,
            openURL: { open($0) },
            windowID: windowState?.id,
            remoteFiles: remoteFiles
        )
        return view
    }

    func updateNSView(_ view: AgentHistoryPreviewNSView, context: NSViewRepresentableContext<Self>) {
        let open = openURL
        view.update(
            session: session,
            access: access,
            reason: reason,
            openURL: { open($0) },
            windowID: windowState?.id,
            remoteFiles: remoteFiles
        )
    }

    static func dismantleNSView(_ view: AgentHistoryPreviewNSView, coordinator: ()) {
        view.tearDown()
    }
}

struct PendingSessionPane: NSViewRepresentable {
    let tab: PendingSessionTab

    func makeNSView(context: NSViewRepresentableContext<Self>) -> PendingSessionPaneNSView {
        PendingSessionPaneNSView(tab: tab)
    }

    func updateNSView(_ view: PendingSessionPaneNSView, context: NSViewRepresentableContext<Self>) {
        view.rebind(tab: tab)
    }
}

// MARK: - Legacy Standalone Styles & View Modifiers

private struct HoverHighlightModifier: ViewModifier {
    let style: AgentPaneStyle
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(hovering ? style.hover : Color.clear)
            .onHover { hovering = $0 }
    }
}

extension View {
    func hoverHighlight(_ style: AgentPaneStyle) -> some View {
        modifier(HoverHighlightModifier(style: style))
    }
}

struct RoundButtonStyle: ButtonStyle {
    let fill: Color
    let tint: Color
    var diameter: CGFloat = 32

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(tint)
            .frame(width: diameter, height: diameter)
            .background(Circle().fill(fill.opacity(configuration.isPressed ? 0.8 : 1)))
            .contentShape(Circle())
    }
}

struct PillButtonStyle: ButtonStyle {
    enum Role: Codable, Sendable { case primary, secondary, ghost }
    let role: Role
    let style: AgentPaneStyle
    init(_ role: Role, style: AgentPaneStyle) {
        self.role = role
        self.style = style
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(style.font(MacType.secondary, .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, role == .ghost ? 10 : 14)
            .frame(height: 30)
            .background(background.opacity(configuration.isPressed ? 0.8 : 1), in: Capsule())
            .contentShape(Capsule())
    }

    private var foreground: Color {
        switch role {
        case .primary: AppTheme.onControlPrimary
        case .secondary: style.foreground
        case .ghost: style.muted
        }
    }

    private var background: Color {
        switch role {
        case .primary: style.primary
        case .secondary: AppTheme.text.opacity(0.07)
        case .ghost: .clear
        }
    }
}

/// Shared mounting boundary for native controls inside the remaining window chrome.
struct NativeControlMount<Control: NSView>: NSViewRepresentable {
    let make: () -> Control
    let configure: (Control) -> Void

    func makeNSView(context: Context) -> Control { make() }

    func updateNSView(_ view: Control, context: Context) { configure(view) }
}
