import AppKit
import QuartzCore
import TexoCore

///
///
///
/// |---|---|---|
///
///
///
///
///
final class StatusSignalView: NSView {
    enum Phase: Equatable {
        case hidden, idle, running, attention, waitingQuiet, scheduled, failed
        case interrupted
    }

    struct Palette {
        var ink: NSColor
        var passed: NSColor
        var onPassed: NSColor
    }

    enum Timing {
        static let ripple = DesignTokens.Motion.ripple
        static let pingGap = DesignTokens.Motion.pingGap
        static let pings = 3
        static let settleHold = DesignTokens.Motion.settleHold
        static let pop = DesignTokens.Motion.pop
    }

    private let dot = CAShapeLayer()
    private let halo = CAShapeLayer()
    private let ring = BusyRingLayerView()
    private let effects = CALayer()
    private let pauseMark = NSImageView()
    private var identity: String?
    private var phase: Phase = .hidden
    private var glow = false
    private var palette = Palette(ink: .gray, passed: .systemGreen, onPassed: .white)
    let effectsOnly: Bool

    static let dotDiameter: CGFloat = 6

    init(effectsOnly: Bool = false) {
        self.effectsOnly = effectsOnly
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        halo.fillColor = nil
        halo.lineWidth = 4
        dot.lineWidth = 1.2
        for sub in [halo, dot, effects] as [CALayer] { layer?.addSublayer(sub) }
        ring.isHidden = true
        addSubview(ring)
        pauseMark.image = NSImage(systemSymbolName: DesignTokens.State.paused.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: MacType.caption, weight: .medium))
        pauseMark.isHidden = true
        addSubview(pauseMark)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("StatusSignalView 不走 nib") }

    override func hitTest(_: NSPoint) -> NSView? { nil }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    func configure(identity: String, phase next: Phase, glow: Bool = false, palette: Palette) {
        self.palette = palette
        self.glow = glow && next != .running && next != .hidden && next != .interrupted
        let previous = identity == self.identity ? phase : nil
        self.identity = identity
        phase = next
        applyStatic()
        guard let previous, previous != next, window != nil, !reduceMotion else { return }
        switch (previous, next) {
        case (_, .attention): ping(times: Timing.pings)
        case (_, .failed): alarm()
        case (.running, .idle): settle()
        default: break
        }
    }

    static func phase(_ state: SessionState, wantsAttention: Bool, interrupted: Bool, showsDot: Bool) -> Phase {
        if interrupted { return .interrupted }
        guard showsDot else { return .hidden }
        return switch state {
        case .waiting: wantsAttention ? .attention : .waitingQuiet
        case .busy: .running
        case .scheduled: .scheduled
        case .idle: .idle
        case let .exited(code): code == 0 ? .idle : .failed
        }
    }


    private func resolved(_ color: NSColor, alpha: CGFloat = 1) -> CGColor {
        var result = color.withAlphaComponent(alpha).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            result = color.withAlphaComponent(alpha).cgColor
        }
        return result
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStatic()
    }

    private func applyStatic() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let ink = resolved(palette.ink)
        let visible = phase != .hidden && phase != .interrupted && !effectsOnly
        dot.isHidden = !visible
        pauseMark.isHidden = phase != .interrupted || effectsOnly
        pauseMark.contentTintColor = palette.ink
        dot.fillColor = phase == .scheduled ? nil : ink
        dot.strokeColor = phase == .scheduled ? ink : nil
        halo.isHidden = effectsOnly || !(glow || phase == .attention)
        halo.strokeColor = resolved(palette.ink, alpha: 0.35)
        CATransaction.commit()
        ring.isHidden = phase != .running || effectsOnly
        if phase == .running && !effectsOnly {
            ring.configure(color: palette.ink.withAlphaComponent(0.75), spinning: !reduceMotion)
        }
        setAccessibilityElement(!effectsOnly)
        setAccessibilityLabel(Self.label(phase))
    }

    static func label(_ phase: Phase) -> String {
        switch phase {
        case .hidden: ""
        case .idle: L10n.tr("Idle")
        case .running: L10n.tr("Running")
        case .attention: L10n.tr("Waiting for you")
        case .waitingQuiet: "Waiting"
        case .scheduled: L10n.tr("Waiting for scheduled wake-up")
        case .failed: L10n.tr("Failed")
        case .interrupted: L10n.tr("Interrupted (origin machine offline)")
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let r = Self.dotDiameter / 2
        let dotRect = CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)
        for sub in [dot, halo, effects] as [CALayer] { sub.frame = bounds }
        dot.path = CGPath(ellipseIn: phase == .scheduled ? dotRect.insetBy(dx: 0.6, dy: 0.6) : dotRect, transform: nil)
        halo.path = CGPath(ellipseIn: dotRect, transform: nil)
        CATransaction.commit()
        let ringSide: CGFloat = 14
        ring.frame = CGRect(x: center.x - ringSide / 2, y: center.y - ringSide / 2, width: ringSide, height: ringSide)
        pauseMark.frame = ring.frame
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        for sub in [dot, halo] { sub.contentsScale = scale }
    }


    private var center: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }

    private func ripple(color: CGColor, delay: CFTimeInterval, duration: CFTimeInterval, reach: CGFloat,
                        width: CGFloat) {
        let wave = CAShapeLayer()
        let r = Self.dotDiameter / 2
        wave.frame = bounds
        let small = CGPath(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r), transform: nil)
        let large = CGPath(ellipseIn: CGRect(x: center.x - reach, y: center.y - reach, width: 2 * reach, height: 2 * reach),
                           transform: nil)
        wave.path = small
        wave.fillColor = nil
        wave.strokeColor = color
        wave.lineWidth = width
        wave.opacity = 0
        wave.contentsScale = window?.backingScaleFactor ?? 2
        effects.addSublayer(wave)

        let grow = CABasicAnimation(keyPath: "path")
        grow.fromValue = small
        grow.toValue = large
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.85, 0.5, 0]
        fade.keyTimes = [0, 0.5, 1]
        let thin = CABasicAnimation(keyPath: "lineWidth")
        thin.fromValue = width
        thin.toValue = width * 0.4
        let group = CAAnimationGroup()
        group.animations = [grow, fade, thin]
        group.duration = duration
        group.beginTime = CACurrentMediaTime() + delay
        group.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.7, 0.3, 1)
        group.fillMode = .backwards
        group.isRemovedOnCompletion = true
        CATransaction.begin()
        CATransaction.setCompletionBlock { wave.removeFromSuperlayer() }
        wave.add(group, forKey: "texo.signal.ripple")
        CATransaction.commit()
    }

    private func ping(times: Int) {
        let color = resolved(palette.ink)
        for n in 0..<times {
            ripple(color: color, delay: Double(n) * Timing.pingGap, duration: Timing.ripple, reach: 11, width: 2)
        }
        pop(dot, scale: 1.45)
    }

    private func alarm() {
        let color = resolved(palette.ink)
        ripple(color: color, delay: 0, duration: Timing.ripple * 0.6, reach: 10, width: 2.5)
        ripple(color: color, delay: Timing.ripple * 0.22, duration: Timing.ripple * 0.6, reach: 10, width: 2)
        pop(dot, scale: 1.7)
    }

    private func pop(_ target: CALayer, scale: CGFloat) {
        let bounce = CASpringAnimation(keyPath: "transform.scale")
        bounce.fromValue = scale
        bounce.toValue = 1
        bounce.mass = 0.6
        bounce.stiffness = 260
        bounce.damping = 11
        bounce.initialVelocity = 0
        bounce.duration = bounce.settlingDuration
        target.add(bounce, forKey: "texo.signal.pop")
    }

    private func settle() {
        let side: CGFloat = 13
        let badge = CALayer()
        badge.frame = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
        badge.contentsScale = window?.backingScaleFactor ?? 2

        let disc = CAShapeLayer()
        disc.frame = badge.bounds
        disc.path = CGPath(ellipseIn: badge.bounds, transform: nil)
        disc.fillColor = resolved(palette.passed)
        badge.addSublayer(disc)

        let check = CAShapeLayer()
        check.frame = badge.bounds
        let tick = CGMutablePath()
        tick.move(to: CGPoint(x: side * 0.28, y: side * 0.52))
        tick.addLine(to: CGPoint(x: side * 0.44, y: side * 0.34))
        tick.addLine(to: CGPoint(x: side * 0.74, y: side * 0.68))
        check.path = tick
        check.fillColor = nil
        check.strokeColor = resolved(palette.onPassed)
        check.lineWidth = 1.7
        check.lineCap = .round
        check.lineJoin = .round
        check.strokeEnd = 0
        badge.addSublayer(check)
        effects.addSublayer(badge)

        let now = CACurrentMediaTime()
        let appear = CASpringAnimation(keyPath: "transform.scale")
        appear.fromValue = 0.3
        appear.toValue = 1
        appear.mass = 0.5
        appear.stiffness = 300
        appear.damping = 13
        appear.duration = appear.settlingDuration
        badge.add(appear, forKey: "texo.signal.settle.in")

        let draw = CABasicAnimation(keyPath: "strokeEnd")
        draw.fromValue = 0
        draw.toValue = 1
        draw.beginTime = now + Timing.pop * 0.5
        draw.duration = Timing.pop
        draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
        draw.fillMode = .forwards
        draw.isRemovedOnCompletion = false
        check.add(draw, forKey: "texo.signal.settle.tick")

        let shrink = CABasicAnimation(keyPath: "transform.scale")
        shrink.toValue = Self.dotDiameter / side
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.toValue = 0
        let out = CAAnimationGroup()
        out.animations = [shrink, fade]
        out.beginTime = now + Timing.settleHold
        out.duration = Timing.pop
        out.timingFunction = CAMediaTimingFunction(name: .easeIn)
        out.fillMode = .forwards
        out.isRemovedOnCompletion = false
        CATransaction.begin()
        CATransaction.setCompletionBlock { badge.removeFromSuperlayer() }
        badge.add(out, forKey: "texo.signal.settle.out")
        CATransaction.commit()
    }

    var activeEffectCount: Int { effects.sublayers?.count ?? 0 }
}
