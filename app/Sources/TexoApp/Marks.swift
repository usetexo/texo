import AppKit
import TexoCore
import SwiftUI

///
///
///
///
///
///
struct FolderMark: View {
    var size: CGFloat = 16
    var open = true
    var back: Color = AppTheme.accentSoft
    var front: Color = AppTheme.accent

    ///
    private static let box = CGSize(width: 24, height: 17.4)

    private static let openBack = SVGPath.parse("M0 0 H7.8 L10.2 3 H22.2 V7.8 H5.4 L0 17.4 Z")
    private static let openFront = SVGPath.parse("M2.4 17.4 H20.4 L24 7.8 H5.4 Z")
    private static let shutBack = SVGPath.parse("M0 0 H7.8 L10.2 3 H22.8 V7.2 H0 Z")
    private static let shutFront = SVGPath.parse("M0 4.2 H22.8 V16.8 H0 Z")

    var body: some View {
        Canvas { context, canvasSize in
            let scale = min(
                canvasSize.width / Self.box.width, canvasSize.height / Self.box.height
            )
            let transform = CGAffineTransform(
                translationX: (canvasSize.width - Self.box.width * scale) / 2,
                y: (canvasSize.height - Self.box.height * scale) / 2
            ).scaledBy(x: scale, y: scale)
            context.fill(
                (open ? Self.openBack : Self.shutBack).applying(transform), with: .color(back)
            )
            context.fill(
                (open ? Self.openFront : Self.shutFront).applying(transform), with: .color(front)
            )
        }
        .frame(width: size, height: size * Self.box.height / Self.box.width)
    }
}

///
///
///
///
///
struct GroupMark: View {
    var size: CGFloat = 16
    var open = true
    var back: Color = AppTheme.accentSoft
    var front: Color = AppTheme.accent

    private static let box = CGSize(width: 24, height: 17.4)

    var body: some View {
        Canvas { context, canvasSize in
            let scale = min(
                canvasSize.width / Self.box.width, canvasSize.height / Self.box.height
            )
            let transform = CGAffineTransform(
                translationX: (canvasSize.width - Self.box.width * scale) / 2,
                y: (canvasSize.height - Self.box.height * scale) / 2
            ).scaledBy(x: scale, y: scale)

            let step: CGFloat = open ? 3.4 : 1.4
            let cards: [(CGRect, Color)] = [
                (CGRect(x: step * 2, y: 0, width: 24 - step * 2, height: 5.6), back),
                (CGRect(x: step, y: step + 1.6, width: 24 - step * 2, height: 7.4), back),
                (
                    CGRect(x: 0, y: step * 2 + 3.0, width: 24 - step * 2,
                           height: 17.4 - (step * 2 + 3.0)),
                    front
                ),
            ]

            context.drawLayer { layer in
                for (rect, color) in cards {
                    layer.blendMode = .destinationOut
                    layer.fill(
                        Path(roundedRect: rect.insetBy(dx: -1.1, dy: -1.1), cornerRadius: MacRadius.small)
                            .applying(transform),
                        with: .color(.black)
                    )
                    layer.blendMode = .normal
                    layer.fill(
                        Path(roundedRect: rect, cornerRadius: 2).applying(transform), // ds-allow: miniature tag glyph icon geometry
                        with: .color(color)
                    )
                }
            }
        }
        .frame(width: size, height: size * Self.box.height / Self.box.width)
    }
}

enum SVGPath {
    ///
    ///
    static func outerSubpath(of path: Path) -> Path {
        var result = Path()
        var started = false
        var finished = false
        path.forEach { element in
            guard !finished else { return }
            switch element {
            case let .move(to: point):
                if started {
                    finished = true
                } else {
                    started = true
                    result.move(to: point)
                }
            case let .line(to: point):
                result.addLine(to: point)
            case let .quadCurve(to: point, control: control):
                result.addQuadCurve(to: point, control: control)
            case let .curve(to: point, control1: first, control2: second):
                result.addCurve(to: point, control1: first, control2: second)
            case .closeSubpath:
                result.closeSubpath()
            }
        }
        return result
    }

    static func parse(_ d: String) -> Path {
        var scanner = Scanner(d)
        var path = Path()
        var current = CGPoint.zero
        var start = CGPoint.zero
        var lastControl: CGPoint?
        var command: Character?

        while true {
            scanner.skipSeparators()
            if let next = scanner.peekCommand() {
                command = next
                scanner.advance()
            } else if scanner.atEnd {
                break
            }
            guard let active = command else { break }
            let relative = active.isLowercase
            func point(_ x: Double, _ y: Double) -> CGPoint {
                relative
                    ? CGPoint(x: current.x + x, y: current.y + y)
                    : CGPoint(x: x, y: y)
            }

            switch Character(active.lowercased()) {
            case "m":
                guard let x = scanner.number(), let y = scanner.number() else { return path }
                current = point(x, y)
                start = current
                path.move(to: current)
                command = relative ? "l" : "L"
                lastControl = nil
            case "l":
                guard let x = scanner.number(), let y = scanner.number() else { return path }
                current = point(x, y)
                path.addLine(to: current)
                lastControl = nil
            case "h":
                guard let x = scanner.number() else { return path }
                current = relative ? CGPoint(x: current.x + x, y: current.y) : CGPoint(x: x, y: current.y)
                path.addLine(to: current)
                lastControl = nil
            case "v":
                guard let y = scanner.number() else { return path }
                current = relative ? CGPoint(x: current.x, y: current.y + y) : CGPoint(x: current.x, y: y)
                path.addLine(to: current)
                lastControl = nil
            case "c":
                guard let x1 = scanner.number(), let y1 = scanner.number(),
                      let x2 = scanner.number(), let y2 = scanner.number(),
                      let x = scanner.number(), let y = scanner.number()
                else { return path }
                let control1 = point(x1, y1)
                let control2 = point(x2, y2)
                current = point(x, y)
                path.addCurve(to: current, control1: control1, control2: control2)
                lastControl = control2
            case "s":
                guard let x2 = scanner.number(), let y2 = scanner.number(),
                      let x = scanner.number(), let y = scanner.number()
                else { return path }
                let control1 = lastControl.map {
                    CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y)
                } ?? current
                let control2 = point(x2, y2)
                current = point(x, y)
                path.addCurve(to: current, control1: control1, control2: control2)
                lastControl = control2
            case "a":
                guard let rx = scanner.number(), let ry = scanner.number(),
                      let rotation = scanner.number(),
                      let largeArc = scanner.flag(), let sweep = scanner.flag(),
                      let x = scanner.number(), let y = scanner.number()
                else { return path }
                let end = point(x, y)
                appendArc(
                    to: &path, from: current, to: end,
                    rx: rx, ry: ry, rotation: rotation,
                    largeArc: largeArc, sweep: sweep
                )
                current = end
                lastControl = nil
            case "z":
                path.closeSubpath()
                current = start
                lastControl = nil
            default:
                return path
            }
        }
        return path
    }

    private static func appendArc(
        to path: inout Path,
        from p0: CGPoint, to p1: CGPoint,
        rx: Double, ry: Double, rotation: Double,
        largeArc: Bool, sweep: Bool
    ) {
        var rx = abs(rx), ry = abs(ry)
        guard rx > 0, ry > 0, p0 != p1 else {
            path.addLine(to: p1)
            return
        }

        let phi = rotation * .pi / 180
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
        let x1 = cosPhi * dx + sinPhi * dy
        let y1 = -sinPhi * dx + cosPhi * dy

        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 {
            rx *= sqrt(lambda)
            ry *= sqrt(lambda)
        }

        let numerator = max(0, rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1)
        let denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var coefficient = denominator == 0 ? 0 : sqrt(numerator / denominator)
        if largeArc == sweep { coefficient = -coefficient }

        let cx1 = coefficient * rx * y1 / ry
        let cy1 = -coefficient * ry * x1 / rx
        let center = CGPoint(
            x: cosPhi * cx1 - sinPhi * cy1 + (p0.x + p1.x) / 2,
            y: sinPhi * cx1 + cosPhi * cy1 + (p0.y + p1.y) / 2
        )

        func angle(_ ux: Double, _ uy: Double, _ vx: Double, _ vy: Double) -> Double {
            let dot = ux * vx + uy * vy
            let length = sqrt(ux * ux + uy * uy) * sqrt(vx * vx + vy * vy)
            guard length > 0 else { return 0 }
            let value = min(1, max(-1, dot / length))
            return (ux * vy - uy * vx < 0 ? -1 : 1) * acos(value)
        }

        let startAngle = angle(1, 0, (x1 - cx1) / rx, (y1 - cy1) / ry)
        var delta = angle(
            (x1 - cx1) / rx, (y1 - cy1) / ry,
            (-x1 - cx1) / rx, (-y1 - cy1) / ry
        )
        if !sweep, delta > 0 { delta -= 2 * .pi }
        if sweep, delta < 0 { delta += 2 * .pi }

        let segments = max(1, Int(ceil(abs(delta) / (.pi / 2))))
        let step = delta / Double(segments)
        let alpha = 4.0 / 3.0 * tan(step / 4)

        var theta = startAngle
        for _ in 0..<segments {
            let cosTheta = cos(theta), sinTheta = sin(theta)
            let thetaEnd = theta + step
            let cosEnd = cos(thetaEnd), sinEnd = sin(thetaEnd)

            func map(_ x: Double, _ y: Double) -> CGPoint {
                CGPoint(
                    x: cosPhi * rx * x - sinPhi * ry * y + center.x,
                    y: sinPhi * rx * x + cosPhi * ry * y + center.y
                )
            }

            let end = map(cosEnd, sinEnd)
            let control1 = map(cosTheta - alpha * sinTheta, sinTheta + alpha * cosTheta)
            let control2 = map(cosEnd + alpha * sinEnd, sinEnd - alpha * cosEnd)
            path.addCurve(to: end, control1: control1, control2: control2)
            theta = thetaEnd
        }
    }

    private struct Scanner {
        private let characters: [Character]
        private var index: Int

        init(_ text: String) {
            characters = Array(text)
            index = 0
        }

        var atEnd: Bool { index >= characters.count }

        mutating func advance() { index += 1 }

        mutating func skipSeparators() {
            while index < characters.count,
                  characters[index] == "," || characters[index].isWhitespace {
                index += 1
            }
        }

        func peekCommand() -> Character? {
            guard index < characters.count else { return nil }
            let character = characters[index]
            return character.isLetter ? character : nil
        }

        mutating func flag() -> Bool? {
            skipSeparators()
            guard index < characters.count, characters[index] == "0" || characters[index] == "1"
            else { return nil }
            defer { index += 1 }
            return characters[index] == "1"
        }

        mutating func number() -> Double? {
            skipSeparators()
            var text = ""
            var sawDot = false
            var sawDigit = false
            while index < characters.count {
                let character = characters[index]
                if character == "-" || character == "+" {
                    if !text.isEmpty { break }
                } else if character == "." {
                    if sawDot { break }
                    sawDot = true
                } else if character.isNumber {
                    sawDigit = true
                } else if character == "e" || character == "E" {
                    guard sawDigit else { break }
                    text.append(character)
                    index += 1
                    if index < characters.count,
                       characters[index] == "-" || characters[index] == "+" {
                        text.append(characters[index])
                        index += 1
                    }
                    continue
                } else {
                    break
                }
                text.append(character)
                index += 1
            }
            return sawDigit ? Double(text) : nil
        }
    }
}

struct StatusGlyph: View {
    let status: SidebarLayout.Status?
    var advance: (() -> Void)?

    private static let size: CGFloat = 12

    static func title(_ status: SidebarLayout.Status) -> String {
        status == .waiting ? "Waiting" : status.label
    }

    ///
    static func color(_ status: SidebarLayout.Status) -> Color {
        switch status {
        case .todo: AppTheme.stateIdle
        case .doing: AppTheme.stateBusy
        case .waiting: AppTheme.stateIdle
        case .done: AppTheme.statePassed
        }
    }

    var body: some View {
        if let status {
            let glyph = StatusSymbol(status: status, size: Self.size)
                .frame(width: Self.size, height: 14)
                .accessibilityLabel(Self.title(status))
            if let advance {
                Button(action: advance) {
                    glyph.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .layoutPriority(1)
                .help(L10n.tr("%@ — click to mark as “%@”", Self.title(status), Self.title(status.next)))
            } else {
                glyph
                    .layoutPriority(1)
                    .help(Self.title(status))
            }
        }
    }
}

struct StatusSymbol: View {
    let status: SidebarLayout.Status
    var size: CGFloat = 12
    var body: some View {
        Canvas { context, canvas in
            let scale = min(canvas.width, canvas.height) / 16
            let transform = CGAffineTransform(scaleX: scale, y: scale)
            var outline = Path()
            outline.move(to: CGPoint(x: 8, y: 1.4))
            for point in [
                CGPoint(x: 13.7, y: 4.7), CGPoint(x: 13.7, y: 11.3),
                CGPoint(x: 8, y: 14.6), CGPoint(x: 2.3, y: 11.3), CGPoint(x: 2.3, y: 4.7),
            ] {
                outline.addLine(to: point)
            }
            outline.closeSubpath()
            context.stroke(
                outline.applying(transform), with: .color(StatusGlyph.color(status)),
                style: StrokeStyle(lineWidth: 1.65 * scale, lineCap: .round, lineJoin: .round)
            )
            switch status {
            case .todo: break
            case .doing:
                var wedge = Path()
                wedge.move(to: CGPoint(x: 8, y: 1.4))
                wedge.addLine(to: CGPoint(x: 8, y: 8))
                wedge.addLine(to: CGPoint(x: 13.7, y: 11.3))
                wedge.addLine(to: CGPoint(x: 13.7, y: 4.7))
                wedge.closeSubpath()
                context.fill(wedge.applying(transform), with: .color(StatusGlyph.color(status)))
            case .waiting:
                var bars = Path()
                bars.move(to: CGPoint(x: 6.2, y: 5.5))
                bars.addLine(to: CGPoint(x: 6.2, y: 10.5))
                bars.move(to: CGPoint(x: 9.8, y: 5.5))
                bars.addLine(to: CGPoint(x: 9.8, y: 10.5))
                context.stroke(
                    bars.applying(transform), with: .color(StatusGlyph.color(status)),
                    style: StrokeStyle(lineWidth: 1.45 * scale, lineCap: .round)
                )
            case .done:
                var check = Path()
                check.move(to: CGPoint(x: 5, y: 8))
                check.addLine(to: CGPoint(x: 7.1, y: 10))
                check.addLine(to: CGPoint(x: 11.1, y: 6))
                context.stroke(
                    check.applying(transform), with: .color(StatusGlyph.color(status)),
                    style: StrokeStyle(lineWidth: 1.65 * scale, lineCap: .round, lineJoin: .round)
                )
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - AppKit drawing of the same marks

/// The identical SVG geometry as Core Graphics paths, for AppKit views that draw
/// the marks themselves (the native sidebar). Parsed once, like the SwiftUI side.
@MainActor
enum NativeVectorMarks {
    struct Mark {
        let path: CGPath
        let viewBox: CGSize
        let knockoutOutline: CGPath?
    }

    /// Draws `mark` scaled to fit and centered in `rect` (any orientation; the
    /// caller's context must be flipped to match SVG's y-down coordinates).
    static func draw(_ mark: Mark, in rect: CGRect, color: NSColor, knockout: NSColor = .white,
                     context ctx: CGContext) {
        let scale = min(rect.width / mark.viewBox.width, rect.height / mark.viewBox.height)
        var transform = CGAffineTransform(
            translationX: rect.minX + (rect.width - mark.viewBox.width * scale) / 2,
            y: rect.minY + (rect.height - mark.viewBox.height * scale) / 2
        ).scaledBy(x: scale, y: scale)
        ctx.saveGState()
        if let outline = mark.knockoutOutline, let placed = outline.copy(using: &transform) {
            ctx.setFillColor(knockout.cgColor)
            ctx.addPath(placed)
            ctx.fillPath()
        }
        if let placed = mark.path.copy(using: &transform) {
            ctx.setFillColor(color.cgColor)
            ctx.addPath(placed)
            ctx.fillPath(using: .evenOdd)
        }
        ctx.restoreGState()
    }

    /// `GroupMark` in Core Graphics: three cards with knocked-out gaps, drawn
    /// in one transparency layer so the gaps never cut through the row behind.
    static func drawGroup(open: Bool, in rect: CGRect, back: NSColor, front: NSColor, context ctx: CGContext) {
        let box = CGSize(width: 24, height: 17.4)
        let scale = min(rect.width / box.width, rect.height / box.height)
        let transform = CGAffineTransform(
            translationX: rect.minX + (rect.width - box.width * scale) / 2,
            y: rect.minY + (rect.height - box.height * scale) / 2
        ).scaledBy(x: scale, y: scale)
        let step: CGFloat = open ? 3.4 : 1.4
        let cards: [(CGRect, NSColor)] = [
            (CGRect(x: step * 2, y: 0, width: 24 - step * 2, height: 5.6), back),
            (CGRect(x: step, y: step + 1.6, width: 24 - step * 2, height: 7.4), back),
            (CGRect(x: 0, y: step * 2 + 3.0, width: 24 - step * 2, height: 17.4 - (step * 2 + 3.0)), front),
        ]
        ctx.saveGState()
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        for (card, color) in cards {
            var t = transform
            ctx.setBlendMode(.destinationOut)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.addPath(CGPath(roundedRect: card.insetBy(dx: -1.1, dy: -1.1), cornerWidth: 3, cornerHeight: 3, transform: &t))
            ctx.fillPath()
            ctx.setBlendMode(.normal)
            ctx.setFillColor(color.cgColor)
            ctx.addPath(CGPath(roundedRect: card, cornerWidth: 2, cornerHeight: 2, transform: &t))
            ctx.fillPath()
        }
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    /// `FolderMark` (closed) in Core Graphics — the directory tab icon.
    static func drawFolder(open: Bool, in rect: CGRect, back: NSColor, front: NSColor, context ctx: CGContext) {
        let box = CGSize(width: 24, height: 17.4)
        let scale = min(rect.width / box.width, rect.height / box.height)
        var transform = CGAffineTransform(
            translationX: rect.minX + (rect.width - box.width * scale) / 2,
            y: rect.minY + (rect.height - box.height * scale) / 2
        ).scaledBy(x: scale, y: scale)
        let paths = FolderMark.nativePaths(open: open)
        ctx.saveGState()
        if let b = paths.back.copy(using: &transform) {
            ctx.setFillColor(back.cgColor); ctx.addPath(b); ctx.fillPath()
        }
        if let f = paths.front.copy(using: &transform) {
            ctx.setFillColor(front.cgColor); ctx.addPath(f); ctx.fillPath()
        }
        ctx.restoreGState()
    }
}

extension FolderMark {
    static func nativePaths(open: Bool) -> (back: CGPath, front: CGPath) {
        open ? (openBack.cgPath, openFront.cgPath) : (shutBack.cgPath, shutFront.cgPath)
    }
}
