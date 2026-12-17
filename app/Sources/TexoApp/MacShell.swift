import AppKit
import SwiftUI
import TexoCore

enum MacShell {
    static let inset: CGFloat = 8
    static let sidebarRadius: CGFloat = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 ? 16 : 10
    static let toolGroupHeight: CGFloat = 34
    static let sidebarExtraWidth: CGFloat = inset * 2
    static let detailTopInset: CGFloat = inset
    static let scrollEdgeFade: CGFloat = 14
    static let glass: Bool = MacGlass.isAvailable
}

struct MacShellPinnedCardBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    let rect: CGRect

    var body: some View {
        RoundedRectangle(cornerRadius: MacShell.sidebarRadius, style: .continuous)
            .fill(AppTheme.canvas)
            .shadow(color: scheme == .dark || MacShell.glass ? .clear : AppTheme.shellShadow, radius: 8, x: 0, y: 2)
            .frame(width: rect.width, height: rect.height)
            .offset(x: rect.minX, y: rect.minY)
            .allowsHitTesting(false)
    }
}

struct MacShellPinnedCardRim: View {
    let rect: CGRect

    var body: some View {
        RoundedRectangle(cornerRadius: MacShell.sidebarRadius, style: .continuous)
            .strokeBorder(AppTheme.shellEdge, lineWidth: 1)
            .frame(width: rect.width, height: rect.height)
            .offset(x: rect.minX, y: rect.minY)
            .allowsHitTesting(false)
    }
}

struct SplitClipShape: Shape {
    let split: SplitGeometry

    func path(in rect: CGRect) -> Path {
        guard let right = split.right else { return Path(rect) }
        var path = Path(split.left)
        path.addRoundedRect(in: right, cornerSize: CGSize(width: MacShell.sidebarRadius, height: MacShell.sidebarRadius),
                            style: .continuous)
        return path
    }
}

struct MacShellSidebarCard: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: MacShell.sidebarRadius, style: .continuous)
        if MacShell.glass {
            content
                .background(MacGlassBackground(radius: MacShell.sidebarRadius))
                .clipShape(shape)
                .padding(MacShell.inset)
                .background(AppTheme.canvas)
        } else {
            content
                .background(AppTheme.sidebar)
                .clipShape(shape)
                .overlay(shape.strokeBorder(AppTheme.shellEdge, lineWidth: 1))
                .shadow(color: scheme == .dark ? .clear : AppTheme.shellShadow, radius: 8, x: 0, y: 2)
                .padding(MacShell.inset)
                .background(AppTheme.canvas)
        }
    }
}

@MainActor
final class ScrollEdgeFadeView: NSView {
    enum Edge { case top, bottom }
    private let gradient = CAGradientLayer()
    let edge: Edge
    var color: NSColor = .clear { didSet { applyColors() } }

    init(edge: Edge) {
        self.edge = edge
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(gradient)
        gradient.startPoint = CGPoint(x: 0.5, y: edge == .top ? 1 : 0)
        gradient.endPoint = CGPoint(x: 0.5, y: edge == .top ? 0 : 1)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            gradient.colors = [color.cgColor, color.withAlphaComponent(0).cgColor]
        }
    }
}

///
struct MacShellInspectorGlass: View {
    @ObservedObject private var preference = AgentInspectorPreference.shared
    let left: Session?
    let right: Session?
    let rightFraction: Double?

    var body: some View {
        GeometryReader { geometry in
            let inset = MacShell.detailTopInset
            let split = SplitGeometry(size: CGSize(width: geometry.size.width, height: max(0, geometry.size.height - inset)),
                                      rightFraction: rightFraction)
            ZStack(alignment: .topLeading) {
                if split.right == nil {
                    column(for: left, pane: split.left, rightmost: true, inset: inset, height: geometry.size.height)
                }
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func column(for session: Session?, pane: CGRect, rightmost: Bool, inset: CGFloat, height: CGFloat) -> some View {
        if let session, session.supportsInspector, preference.shows(inPaneWidth: pane.width) {
            let width = preference.width(forPaneWidth: pane.width)
            let top = rightmost ? 0 : inset
            MacGlassBackground(radius: 0)
                .frame(width: width, height: max(0, height - top))
                .clipped()
                .offset(x: pane.maxX - width, y: top)
        }
    }
}

struct MacShellInspectorTopStrip: View {
    @ObservedObject private var preference = AgentInspectorPreference.shared
    let rightmost: Session?
    let rightFraction: Double?

    var body: some View {
        GeometryReader { geometry in
            let split = SplitGeometry(size: geometry.size, rightFraction: rightFraction)
            let paneWidth = (split.right ?? split.left).width
            if !MacShell.glass, rightFraction == nil, let rightmost, rightmost.supportsInspector,
               preference.shows(inPaneWidth: paneWidth) {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    ZStack(alignment: .leading) {
                        AppTheme.sidebar
                        AppTheme.shellEdge.frame(width: 1)
                    }
                    .frame(width: preference.width(forPaneWidth: paneWidth), height: MacShell.inset)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

struct MacShellInspectorHairline: View {
    @ObservedObject private var preference = AgentInspectorPreference.shared
    let session: Session
    let splitOpen: Bool

    var body: some View {
        GeometryReader { geometry in
            let w = geometry.size.width
            let shown = session.supportsInspector && preference.shows(inPaneWidth: w)
            if shown && !MacShell.glass && !splitOpen {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    ZStack(alignment: .leading) {
                        AppTheme.sidebar
                        AppTheme.shellEdge.frame(width: 1)
                    }
                    .frame(width: preference.width(forPaneWidth: w), height: 1)
                }
            } else if shown && splitOpen {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    ZStack(alignment: .leading) {
                        Color.clear
                        AppTheme.shellEdge.frame(width: 1)
                    }
                    .frame(width: preference.width(forPaneWidth: w), height: 1)
                }
            } else {
                Color.clear
            }
        }
        .frame(height: 1)
        .allowsHitTesting(false)
    }
}

///
///
enum MacGlass {
    nonisolated static var isAvailable: Bool { system || fake }

    // Let the gallery exercise the older-system opaque fallback on a glass-capable Mac.
    nonisolated private static let galleryUsesOpaqueSurface: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["TEXO_PROBE"] == "uigallery" && env["TEXO_FAKE_GLASS"] == "0"
    }()

    nonisolated static var system: Bool {
        !galleryUsesOpaqueSurface && ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 && glassClass != nil
    }

    nonisolated static var fake: Bool { ProcessInfo.processInfo.environment["TEXO_FAKE_GLASS"] == "1" }

    nonisolated static func lightOnly(_ color: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            guard appearance.bestMatch(from: [.darkAqua, .aqua]) != .darkAqua else { return .clear }
            var resolved = color
            appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) ?? color }
            return resolved
        }
    }

    nonisolated private static var glassClass: NSView.Type? { NSClassFromString("NSGlassEffectView") as? NSView.Type }

    @MainActor static func make(cornerRadius: CGFloat) -> NSView? {
        if system, let type = glassClass {
            let view = type.init(frame: .zero)
            setCornerRadius(view, cornerRadius)
            return view
        }
        guard fake else { return nil }
        let view = FakeGlassView(frame: .zero)
        view.cornerRadius = cornerRadius
        return view
    }

    @MainActor static func setCornerRadius(_ view: NSView, _ radius: CGFloat) {
        if let fake = view as? FakeGlassView { fake.cornerRadius = radius; return }
        if view.responds(to: NSSelectorFromString("setCornerRadius:")) {
            view.setValue(radius, forKey: "cornerRadius")
        }
    }
}

@MainActor
final class FakeGlassView: NSView {
    var cornerRadius: CGFloat = 0 { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.backgroundColor = SidebarInk.accent.withAlphaComponent(0.22).cgColor
            layer.borderColor = SidebarInk.accent.withAlphaComponent(0.6).cgColor
        }
        layer.borderWidth = 1
        layer.cornerRadius = cornerRadius
        layer.cornerCurve = .continuous
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct MacGlassBackground: NSViewRepresentable {
    let radius: CGFloat

    func makeNSView(context: Context) -> NSView { MacGlass.make(cornerRadius: radius) ?? NSView() }

    func updateNSView(_ view: NSView, context: Context) { MacGlass.setCornerRadius(view, radius) }
}

@MainActor
final class MacGlassPlate: NSView {
    private let glass: NSView?
    var cornerRadius: CGFloat { didSet { if let glass { MacGlass.setCornerRadius(glass, cornerRadius) } } }

    init(cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        glass = MacGlass.make(cornerRadius: cornerRadius)
        super.init(frame: .zero)
        if let glass { addSubview(glass) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var isGlass: Bool { glass != nil }

    override func layout() {
        super.layout()
        glass?.frame = bounds
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class MacToolbarPlate: NativeSurfaceView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        cornerRadius = MacRadius.capsule(height: MacShell.toolGroupHeight)
        if MacShell.glass {
            let glass = MacGlassPlate(cornerRadius: cornerRadius)
            glass.frame = bounds
            glass.autoresizingMask = [.width, .height]
            addSubview(glass)
        } else {
            fillColor = NSColor(AppTheme.sidebar)
            borderColor = NSColor(AppTheme.shellEdge)
            borderWidth = MacLine.hairline
            updateShadow()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateShadow()
    }

    private func updateShadow() {
        guard !MacShell.glass, effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua
        else { shadow = nil; return }
        let effect = NSShadow()
        effect.shadowColor = NSColor(AppTheme.shellShadow)
        effect.shadowBlurRadius = MacElevation.raised.blur
        effect.shadowOffset = NSSize(width: 0, height: -MacElevation.raised.y)
        shadow = effect
    }
}
