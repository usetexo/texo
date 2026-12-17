import AppKit
import QuartzCore
import TexoCore

///
/// ```sh
/// TEXO_HOME=$(mktemp -d) TEXO_PROBE=signalshot TEXO_SHOT_THEME=light TEXO_SHOT=/tmp/signal.png \
///     app/.build/debug/TexoApp
/// ```
///
enum StatusSignalProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }
        let light = ProcessInfo.processInfo.environment["TEXO_SHOT_THEME"] == "light"
        let appearance = NSAppearance(named: light ? .aqua : .darkAqua)!
        let cell: CGFloat = 44
        let samples: [CFTimeInterval] = [0, 0.12, 0.3, 0.6, 1.0, 1.5, 1.9, 2.4]
        let cases: [(String, StatusSignalView.Phase, StatusSignalView.Phase, NSColor)] = [
            ("等你", .running, .attention, NSColor(AppTheme.stateWaiting)),
            ("失败", .running, .failed, NSColor(AppTheme.stateFailed)),
            ("完成", .running, .idle, NSColor(AppTheme.stateIdle)),
        ]
        let size = NSSize(width: cell * CGFloat(samples.count), height: cell * CGFloat(cases.count))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = appearance
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        window.contentView = root
        window.orderFrontRegardless()

        var views: [[StatusSignalView]] = []
        for (row, item) in cases.enumerated() {
            var line: [StatusSignalView] = []
            for column in samples.indices {
                let view = StatusSignalView()
                view.frame = NSRect(x: CGFloat(column) * cell, y: size.height - CGFloat(row + 1) * cell,
                                    width: cell, height: cell)
                root.addSubview(view)
                let palette = StatusSignalView.Palette(ink: item.1 == .running ? NSColor(AppTheme.stateBusy) : item.3,
                                                       passed: NSColor(AppTheme.statePassed),
                                                       onPassed: NSColor(AppTheme.sidebar))
                view.configure(identity: "probe", phase: item.1, palette: palette)
                line.append(view)
            }
            views.append(line)
        }
        root.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let recycled = StatusSignalView()
        root.addSubview(recycled)
        recycled.configure(identity: "a", phase: .running, palette: .init(ink: .gray, passed: .green, onPassed: .white))
        recycled.configure(identity: "b", phase: .attention, palette: .init(ink: .gray, passed: .green, onPassed: .white))
        check(recycled.activeEffectCount == 0, "单元格复用给另一条会话时不播转换动效",
              "挂着 \(recycled.activeEffectCount) 层")
        recycled.removeFromSuperview()

        let start = CACurrentMediaTime()
        for (row, item) in cases.enumerated() {
            for view in views[row] {
                view.configure(identity: "probe", phase: item.2, palette: .init(
                    ink: item.3, passed: NSColor(AppTheme.statePassed), onPassed: NSColor(AppTheme.sidebar)))
            }
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !reduceMotion {
            check(views[0][0].activeEffectCount == 3, "进入「等你」播三圈声呐", "\(views[0][0].activeEffectCount) 层")
            check(views[1][0].activeEffectCount == 2, "进入「失败」播两圈警示涟漪", "\(views[1][0].activeEffectCount) 层")
            check(views[2][0].activeEffectCount == 1, "运行 → 完成播一枚确认圆章", "\(views[2][0].activeEffectCount) 层")
        } else {
            print("· 系统开着「减少动态效果」，只核对静态外观")
        }
        CATransaction.flush()

        for (column, t) in samples.enumerated() {
            for row in cases.indices {
                guard let layer = views[row][column].layer else { continue }
                layer.timeOffset = start + t
                layer.speed = 0
            }
        }
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let scale: CGFloat = 4
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        ctx.scaleBy(x: scale, y: scale)
        appearance.performAsCurrentDrawingAppearance {
            ctx.setFillColor(NSColor(AppTheme.sidebar).cgColor)
        }
        ctx.fill(CGRect(origin: .zero, size: size))
        for line in views {
            for view in line {
                if let layer = view.layer { drawPresentation(layer, in: ctx) }
            }
        }
        if let image = ctx.makeImage(), let dest = CGImageDestinationCreateWithURL(
            URL(fileURLWithPath: ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-signal.png") as CFURL,
            "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, image, nil)
            check(CGImageDestinationFinalize(dest), "胶片带写好了：每行一种转换，每列一个时刻 \(samples)")
        }

        for line in views { for view in line { view.layer?.speed = 1; view.layer?.timeOffset = 0 } }
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline, views.joined().contains(where: { $0.activeEffectCount > 0 }) {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        let leftovers = views.joined().map(\.activeEffectCount).reduce(0, +)
        check(leftovers == 0, "动效播完后图层全部移除", "还剩 \(leftovers) 层")
        window.orderOut(nil)
        return ok
    }

    static func drawPresentation(_ model: CALayer, in ctx: CGContext) {
        let layer = model.presentation() ?? model
        guard !layer.isHidden, layer.opacity > 0.001 else { return }
        ctx.saveGState()
        ctx.translateBy(x: layer.position.x, y: layer.position.y)
        ctx.concatenate(CATransform3DGetAffineTransform(layer.transform))
        ctx.translateBy(x: -layer.bounds.width * layer.anchorPoint.x, y: -layer.bounds.height * layer.anchorPoint.y)
        ctx.setAlpha(CGFloat(layer.opacity))
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        if let shape = layer as? CAShapeLayer, let path = shape.path ?? (model as? CAShapeLayer)?.path {
            if let fill = shape.fillColor {
                ctx.addPath(path)
                ctx.setFillColor(fill)
                ctx.fillPath()
            }
            if let stroke = shape.strokeColor, shape.lineWidth > 0, shape.strokeEnd > 0.001 {
                var length: CGFloat = 0
                var last = CGPoint.zero
                path.applyWithBlock { element in
                    let e = element.pointee
                    switch e.type {
                    case .moveToPoint: last = e.points[0]
                    case .addLineToPoint:
                        length += hypot(e.points[0].x - last.x, e.points[0].y - last.y); last = e.points[0]
                    default: length += 100
                    }
                }
                ctx.addPath(path)
                ctx.setStrokeColor(stroke)
                ctx.setLineWidth(shape.lineWidth)
                ctx.setLineCap(shape.lineCap == .round ? .round : .butt)
                ctx.setLineJoin(.round)
                if shape.strokeEnd < 0.999 { ctx.setLineDash(phase: 0, lengths: [length * shape.strokeEnd, length * 4]) }
                ctx.strokePath()
            }
        }
        for sub in model.sublayers ?? [] { drawPresentation(sub, in: ctx) }
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }
}
