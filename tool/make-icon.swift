//
//
//
//

//
//
//

import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO

struct IconError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ value: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((value >> 16) & 255) / 255, green: CGFloat((value >> 8) & 255) / 255,
            blue: CGFloat(value & 255) / 255, alpha: alpha)
}

func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
    CGGradient(colorsSpace: colorSpace, colors: stops.map(\.1) as CFArray, locations: stops.map(\.0))!
}


enum Ink {
    static let backgroundTop = rgb(0x6E7BFF)
    static let backgroundBottom = rgb(0xA24BF0)
    static let mark = rgb(0xFFFFFF)
    static let feather = rgb(0xFFC83D)
    static let featherDeep = rgb(0xF59E1B)
    static let beak = rgb(0xFF6A2B)
    static let eye = rgb(0x22183A)
    static let devAmber = rgb(0xFCB742)
    static let devInk = rgb(0x1A140C)
}


func continuousRect(_ rect: CGRect, radius r: CGFloat) -> CGPath {
    let a: CGFloat = 1.52866483, b: CGFloat = 1.08849323, c: CGFloat = 0.86840689
    let e: CGFloat = 0.63149399, f: CGFloat = 0.07491100, g: CGFloat = 0.37282392, h: CGFloat = 0.16905431
    let (x0, y0, x1, y1) = (rect.minX, rect.minY, rect.maxX, rect.maxY)
    let p = CGMutablePath()
    func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
    p.move(to: pt(x0 + a * r, y0))
    p.addLine(to: pt(x1 - a * r, y0))
    p.addCurve(to: pt(x1 - e * r, y0 + f * r), control1: pt(x1 - b * r, y0), control2: pt(x1 - c * r, y0))
    p.addCurve(to: pt(x1 - f * r, y0 + e * r), control1: pt(x1 - g * r, y0 + h * r), control2: pt(x1 - h * r, y0 + g * r))
    p.addCurve(to: pt(x1, y0 + a * r), control1: pt(x1, y0 + c * r), control2: pt(x1, y0 + b * r))
    p.addLine(to: pt(x1, y1 - a * r))
    p.addCurve(to: pt(x1 - f * r, y1 - e * r), control1: pt(x1, y1 - b * r), control2: pt(x1, y1 - c * r))
    p.addCurve(to: pt(x1 - e * r, y1 - f * r), control1: pt(x1 - h * r, y1 - g * r), control2: pt(x1 - g * r, y1 - h * r))
    p.addCurve(to: pt(x1 - a * r, y1), control1: pt(x1 - c * r, y1), control2: pt(x1 - b * r, y1))
    p.addLine(to: pt(x0 + a * r, y1))
    p.addCurve(to: pt(x0 + e * r, y1 - f * r), control1: pt(x0 + b * r, y1), control2: pt(x0 + c * r, y1))
    p.addCurve(to: pt(x0 + f * r, y1 - e * r), control1: pt(x0 + g * r, y1 - h * r), control2: pt(x0 + h * r, y1 - g * r))
    p.addCurve(to: pt(x0, y1 - a * r), control1: pt(x0, y1 - c * r), control2: pt(x0, y1 - b * r))
    p.addLine(to: pt(x0, y0 + a * r))
    p.addCurve(to: pt(x0 + f * r, y0 + e * r), control1: pt(x0, y0 + b * r), control2: pt(x0, y0 + c * r))
    p.addCurve(to: pt(x0 + e * r, y0 + f * r), control1: pt(x0 + h * r, y0 + g * r), control2: pt(x0 + g * r, y0 + h * r))
    p.addCurve(to: pt(x0 + a * r, y0), control1: pt(x0 + c * r, y0), control2: pt(x0 + b * r, y0))
    p.closeSubpath()
    return p
}

let tileRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let tileRadius: CGFloat = 186

let knotSamples: [CGPoint] = (0...1200).map { i in
    let t = CGFloat(i) / 1200 * 2 * .pi
    return CGPoint(x: sin(t) + 2 * sin(2 * t), y: -(cos(t) - 2 * cos(2 * t)))
}

let knotBounds: CGRect = knotSamples.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }

let knotOverSegments: [ClosedRange<Int>] = {
    func intersects(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> Bool {
        func cross(_ o: CGPoint, _ p: CGPoint, _ q: CGPoint) -> CGFloat { (p.x - o.x) * (q.y - o.y) - (p.y - o.y) * (q.x - o.x) }
        return cross(a, b, c) * cross(a, b, d) < 0 && cross(c, d, a) * cross(c, d, b) < 0
    }
    let n = knotSamples.count - 1
    var visits: [Int] = []
    for i in 0..<n where i + 2 < n {
        for j in (i + 2)..<n where !(i == 0 && j == n - 1) {
            if intersects(knotSamples[i], knotSamples[i + 1], knotSamples[j], knotSamples[j + 1]) {
                visits += [i, j]
            }
        }
    }
    visits.sort()
    let span = n / 9
    return visits.enumerated().filter { $0.offset % 2 == 0 }
        .map { max(0, $0.element - span)...min(n, $0.element + span) }
}()

struct KnotStyle {
    var scale: CGFloat      // Scale from source units to the design grid
    var width: CGFloat      // Stroke width
    var gap: CGFloat        // Gap on either side of the crossing
    var center: CGPoint     // Center of the bounding box

    init(extent: CGFloat, stroke: CGFloat, gap: CGFloat, center: CGPoint = CGPoint(x: 512, y: 512)) {
        let size = max(knotBounds.width, knotBounds.height)
        scale = (extent - stroke) / size
        width = stroke
        self.gap = gap
        self.center = center
    }

    func place(_ p: CGPoint) -> CGPoint {
        CGPoint(x: center.x + (p.x - knotBounds.midX) * scale, y: center.y + (p.y - knotBounds.midY) * scale)
    }
}

func macKnot(size: Int) -> KnotStyle {
    size <= 32
        ? KnotStyle(extent: 620, stroke: 112, gap: 28)
        : KnotStyle(extent: 596, stroke: 92, gap: 20)
}

func drawKnot(_ style: KnotStyle, color: CGColor, in ctx: CGContext) {
    let points = knotSamples.map(style.place)
    ctx.saveGState()
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.addLines(between: points)
    ctx.setStrokeColor(color)
    ctx.setLineWidth(style.width)
    ctx.strokePath()
    for range in knotOverSegments {
        let segment = Array(points[range])
        let middle = points[(range.lowerBound + range.upperBound) / 2]
        let reach = style.width * 1.2
        ctx.saveGState()
        ctx.addEllipse(in: CGRect(x: middle.x - reach, y: middle.y - reach, width: 2 * reach, height: 2 * reach))
        ctx.clip()
        ctx.setBlendMode(.clear)
        ctx.addLines(between: segment)
        ctx.setLineWidth(style.width + 2 * style.gap)
        ctx.strokePath()
        ctx.restoreGState()
        ctx.addLines(between: segment)
        ctx.setStrokeColor(color)
        ctx.setLineWidth(style.width)
        ctx.strokePath()
    }
    ctx.endTransparencyLayer()
    ctx.restoreGState()
}

struct Highlight { var center: CGPoint; var radius: CGFloat; var color: UInt32; var alpha: CGFloat }

func drawBackdrop(_ colors: (UInt32, UInt32), highlight: Highlight?, in ctx: CGContext, area: CGRect) {
    ctx.drawLinearGradient(gradient([(0, rgb(colors.0)), (1, rgb(colors.1))]),
                           start: CGPoint(x: area.midX, y: area.minY), end: CGPoint(x: area.midX, y: area.maxY),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    if let h = highlight {
        ctx.drawRadialGradient(gradient([(0, rgb(h.color, h.alpha)), (1, rgb(h.color, 0))]), startCenter: h.center,
                               startRadius: 0, endCenter: h.center, endRadius: h.radius, options: [])
    }
}

func drawBackground(_ design: Design, in ctx: CGContext, area: CGRect) {
    if let paint = design.paintBackground {
        paint(ctx, area)
    } else {
        drawBackdrop(design.background, highlight: design.highlight, in: ctx, area: area)
    }
}

let fullCanvas = CGRect(x: 0, y: 0, width: 1024, height: 1024)


func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

func ellipse(_ center: CGPoint, _ rx: CGFloat, _ ry: CGFloat, rotation: CGFloat = 0) -> CGPath {
    var t = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: rotation)
    return CGPath(ellipseIn: CGRect(x: -rx, y: -ry, width: 2 * rx, height: 2 * ry), transform: &t)
}

func softTriangle(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, rounding: CGFloat) -> CGPath {
    let corners = [a, b, c]
    let p = CGMutablePath()
    let start = CGPoint(x: (a.x + c.x) / 2, y: (a.y + c.y) / 2)
    p.move(to: start)
    for i in 0..<3 {
        p.addArc(tangent1End: corners[i], tangent2End: corners[(i + 1) % 3], radius: rounding)
    }
    p.closeSubpath()
    return p
}

func cubic(_ p0: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ p1: CGPoint, steps: Int = 80) -> [CGPoint] {
    (0...steps).map { i in
        let t = CGFloat(i) / CGFloat(steps), u = 1 - t
        let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
        return CGPoint(x: a * p0.x + b * c1.x + c * c2.x + d * p1.x, y: a * p0.y + b * c1.y + c * c2.y + d * p1.y)
    }
}

func strokePath(_ points: [CGPoint], width: CGFloat) -> CGPath {
    let p = CGMutablePath()
    p.addLines(between: points)
    return p.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 1)
}

struct Painter {
    let ctx: CGContext
    let mono: Bool
    var shadows = true

    func fill(_ path: CGPath, _ color: CGColor, monoAlpha: CGFloat = 1, evenOdd: Bool = false) {
        ctx.addPath(path)
        if mono {
            if monoAlpha < 1 {
                ctx.saveGState()
                ctx.setBlendMode(.clear)
                ctx.addPath(path)
                ctx.fillPath(using: evenOdd ? .evenOdd : .winding)
                ctx.restoreGState()
                guard monoAlpha > 0 else { ctx.beginPath(); return }
                ctx.addPath(path)
            }
            ctx.setFillColor(rgb(0xFFFFFF, monoAlpha))
        } else {
            ctx.setFillColor(color)
        }
        ctx.fillPath(using: evenOdd ? .evenOdd : .winding)
    }
}

struct VectorLayer {
    let name: String
    let path: CGPath
    let color: UInt32
}

struct Design {
    let id: String
    let title: String
    var background: (UInt32, UInt32) = (0x6E7BFF, 0xA24BF0)
    var highlight: Highlight? = nil
    var paintBackground: ((CGContext, CGRect) -> Void)? = nil
    var tileShadow = false
    var finishTile: ((CGContext) -> Void)? = nil
    var composerLayers: [VectorLayer] = []
    var appearances: (() throws -> [(String, CGImage)])? = nil
    let draw: (Painter, Int) -> Void

    init(id: String, title: String, background: (UInt32, UInt32) = (0x6E7BFF, 0xA24BF0), highlight: Highlight? = nil,
         draw: @escaping (Painter, Int) -> Void) {
        self.id = id
        self.title = title
        self.background = background
        self.highlight = highlight
        self.draw = draw
    }
}

func teeStem(small: Bool) -> CGPath {
    var stem = cubic(pt(470, 236), pt(468, 450), pt(464, 640), pt(502, 724))
    stem += cubic(pt(502, 724), pt(544, 812), pt(648, 806), pt(692, 724)).dropFirst()
    return strokePath(stem, width: small ? 132 : 112)
}

func teeBar(small: Bool) -> CGPath {
    strokePath([pt(330, 410), pt(688, 410)], width: small ? 132 : 112)
}


func weaveStrand(_ sign: CGFloat) -> [CGPoint] {
    (0...240).map { i in
        let x = 245 + 540 * CGFloat(i) / 240
        return pt(x, 512 + sign * 130 * sin(2 * .pi * (x - 380) / 540))
    }
}

let weaveCrossings: [(x: CGFloat, blueOver: Bool)] = [(380, true), (650, false)]

func drawWeave(_ p: Painter, size: Int) {
    let ctx = p.ctx
    let small = size <= 32
    let width: CGFloat = small ? 102 : 80
    let blue = weaveStrand(-1), amber = weaveStrand(1)
    func outline(_ points: [CGPoint]) -> CGPath { strokePath(points, width: width) }
    let blueShape = outline(blue), amberShape = outline(amber)
    func paint(_ shape: CGPath, _ points: [CGPoint], base: UInt32, light: UInt32, deep: UInt32) {
        if p.mono {
            ctx.addPath(shape)
            ctx.setFillColor(rgb(0xFFFFFF))
            ctx.fillPath()
            return
        }
        if small {
            ctx.addPath(shape)
            ctx.setFillColor(rgb(base))
            ctx.fillPath()
            return
        }
        ctx.saveGState()
        ctx.addPath(shape)
        ctx.clip()
        ctx.drawLinearGradient(gradient([(0, rgb(light)), (0.45, rgb(base)), (1, rgb(deep))]),
                               start: pt(512, 330), end: pt(512, 700),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        let edge = points.map { pt($0.x, $0.y - width * 0.2) }
        for k in 0..<10 {
            ctx.addPath(strokePath(edge, width: width * (0.34 - 0.03 * CGFloat(k))))
            ctx.setFillColor(rgb(0xFFFFFF, 0.034))
            ctx.fillPath()
        }
        ctx.restoreGState()
    }
    let paintBlue = { paint(blueShape, blue, base: 0x3E86F0, light: 0x9CCBFF, deep: 0x2A62C9) }
    let paintAmber = { paint(amberShape, amber, base: 0xF2A31E, light: 0xFFD873, deep: 0xD07E08) }
    paintAmber()
    paintBlue()
    for crossing in weaveCrossings {
        let region = CGPath(ellipseIn: CGRect(x: crossing.x - 115, y: 512 - 115, width: 230, height: 230), transform: nil)
        let (overShape, underShape) = crossing.blueOver ? (blueShape, amberShape) : (amberShape, blueShape)
        ctx.saveGState()
        ctx.addPath(region)
        ctx.clip()
        if p.mono {
            ctx.setBlendMode(.clear)
            ctx.addPath(overShape.copy(strokingWithWidth: 28, lineCap: .round, lineJoin: .round, miterLimit: 1))
            ctx.fillPath()
            ctx.setBlendMode(.normal)
        } else if !small {
            ctx.saveGState()
            ctx.addPath(underShape)
            ctx.clip()
            setShadow(ctx, dy: 8, blur: 16, color: rgb(0, 0.45))
            ctx.addPath(overShape)
            ctx.setFillColor(rgb(0))
            ctx.fillPath()
            ctx.restoreGState()
        }
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addEllipse(in: CGRect(x: crossing.x - 130, y: 512 - 130, width: 260, height: 260))
        ctx.clip()
        crossing.blueOver ? paintBlue() : paintAmber()
        ctx.restoreGState()
    }
}

func setShadow(_ ctx: CGContext, dy: CGFloat, blur: CGFloat, color: CGColor) {
    let k = abs(ctx.ctm.a)
    ctx.setShadow(offset: CGSize(width: 0, height: -dy * k), blur: blur * k, color: color)
}


let glassBackground: (UInt32, UInt32) = (0x4AA8FF, 0x1E5AE6)
let glassHighlight = Highlight(center: CGPoint(x: 250, y: 220), radius: 430, color: 0xBDEBFF, alpha: 0.4)

func glassTeePath(small: Bool) -> CGPath {
    let stroke: CGFloat = small ? 152 : 132, barWidth: CGFloat = small ? 500 : 470, height: CGFloat = small ? 470 : 450
    let top = 520 - height / 2, bottom = 520 + height / 2
    let left = 512 - barWidth / 2, right = 512 + barWidth / 2
    let stemLeft = 512 - stroke / 2, stemRight = 512 + stroke / 2, barBottom = top + stroke
    let corner = stroke * 0.4, fillet: CGFloat = 28
    let corners: [(CGPoint, CGPoint, CGFloat)] = [
        (pt(right, top), pt(right, barBottom), corner), (pt(right, barBottom), pt(stemRight, barBottom), corner),
        (pt(stemRight, barBottom), pt(stemRight, bottom), fillet), (pt(stemRight, bottom), pt(stemLeft, bottom), corner),
        (pt(stemLeft, bottom), pt(stemLeft, barBottom), corner), (pt(stemLeft, barBottom), pt(left, barBottom), fillet),
        (pt(left, barBottom), pt(left, top), corner), (pt(left, top), pt(right, top), corner),
    ]
    let path = CGMutablePath()
    path.move(to: pt(512, top))
    for (a, b, radius) in corners { path.addArc(tangent1End: a, tangent2End: b, radius: radius) }
    path.closeSubpath()
    return path
}

func drawGlass(_ p: Painter, path: CGPath, size: Int) {
    let ctx = p.ctx
    if p.mono {
        ctx.addPath(path)
        ctx.setFillColor(rgb(0xFFFFFF))
        ctx.fillPath()
        return
    }
    let bounds = path.boundingBoxOfPath
    let outside = CGMutablePath()
    outside.addRect(CGRect(x: -1024, y: -1024, width: 3072, height: 3072))
    outside.addPath(path)
    if p.shadows && size > 32 {
        ctx.saveGState()
        setShadow(ctx, dy: 12, blur: 24, color: rgb(0x0A1440, 0.2))
        ctx.addPath(path)
        ctx.setFillColor(rgb(0xFFFFFF))
        ctx.fillPath()
        ctx.restoreGState()
    }
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    ctx.saveGState()
    ctx.translateBy(x: bounds.midX, y: bounds.midY)
    ctx.scaleBy(x: 1.08, y: 1.08)
    ctx.translateBy(x: -bounds.midX, y: -bounds.midY)
    drawBackdrop(glassBackground, highlight: glassHighlight, in: ctx, area: tileRect)
    ctx.restoreGState()

    ctx.setAlpha(0.9)
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF)), (1, rgb(0xEAF1FF))]), start: pt(0, bounds.minY),
                           end: pt(0, bounds.maxY), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.setBlendMode(.destinationOut)
    setShadow(ctx, dy: -3, blur: 10, color: rgb(0, 0.6))
    ctx.addPath(outside)
    ctx.setFillColor(rgb(0))
    ctx.fillPath(using: .evenOdd)
    ctx.endTransparencyLayer()
    ctx.setAlpha(1)
    ctx.setBlendMode(.normal)

    ctx.saveGState()
    setShadow(ctx, dy: 0, blur: 22, color: rgb(0xFFFFFF, 0.5))
    ctx.addPath(outside)
    ctx.setFillColor(rgb(0xFFFFFF, 0.12))
    ctx.fillPath(using: .evenOdd)
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(path)
    ctx.setLineWidth(4)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF, 0.97)), (0.5, rgb(0xFFFFFF, 0.35)), (1, rgb(0xFFFFFF, 0.5))]),
                           start: pt(bounds.minX, bounds.minY), end: pt(bounds.maxX, bounds.maxY), options: [])
    ctx.restoreGState()
    ctx.restoreGState()
}


struct DeckPalette {
    var tile: (UInt32, UInt32)
    var glows: [(CGPoint, CGFloat, UInt32, CGFloat)]
    var sheen: CGFloat
    var blocks: [UInt32]
    var card: (UInt32, UInt32)
    var tee: (UInt32, UInt32)
    var rim: (CGFloat, CGFloat, CGFloat)
    var shade: UInt32

    static let standard = DeckPalette(
        tile: (0x8AD3FF, 0x3F7CF6),
        glows: [(pt(880, 880), 360, 0x7B6CFF, 0.25), (pt(240, 200), 340, 0xFFFFFF, 0.18)], sheen: 0.1,
        blocks: [0x5ED39A, 0xFFC23D, 0xFF8AAE], card: (0xFFFFFF, 0xF2F6FD), tee: (0x4A86E8, 0x1A4FC0),
        rim: (0.55, 0.16, 0.26), shade: 0x0B2E8A)
    static let dark = DeckPalette(
        tile: (0x163F9A, 0x0F2E6E),
        glows: [(pt(240, 200), 340, 0x5B8FE8, 0.22)], sheen: 0.04,
        blocks: [0x4DB685, 0xE0A834, 0xE07898], card: (0xC9D3E6, 0xAEBBD4), tee: (0x4A86E8, 0x1A4FC0),
        rim: (0.35, 0.1, 0.16), shade: 0x000000)
}

enum Deck {
    static let tab = CGRect(x: 330, y: 204, width: 364, height: 340)
    static let card = CGRect(x: 282, y: 344, width: 460, height: 460)
    static let tabPath = continuousRect(tab, radius: 84)
    static let cardPath = continuousRect(card, radius: 100)
    static let moat: CGFloat = 48

    static func tee(small: Bool) -> CGPath {
        let stroke: CGFloat = small ? 132 : 104, width: CGFloat = small ? 330 : 300
        let height: CGFloat = small ? 300 : 280, centerY: CGFloat = small ? 578 : 582
        let top = centerY - height / 2, bottom = centerY + height / 2
        let left = 512 - width / 2, right = 512 + width / 2
        let stemLeft = 512 - stroke / 2, stemRight = 512 + stroke / 2, barBottom = top + stroke
        let corner = stroke * 0.4, fillet = stroke * 0.21
        let corners: [(CGPoint, CGPoint, CGFloat)] = [
            (pt(right, top), pt(right, barBottom), corner), (pt(right, barBottom), pt(stemRight, barBottom), corner),
            (pt(stemRight, barBottom), pt(stemRight, bottom), fillet), (pt(stemRight, bottom), pt(stemLeft, bottom), corner),
            (pt(stemLeft, bottom), pt(stemLeft, barBottom), corner), (pt(stemLeft, barBottom), pt(left, barBottom), fillet),
            (pt(left, barBottom), pt(left, top), corner), (pt(left, top), pt(right, top), corner),
        ]
        let path = CGMutablePath()
        path.move(to: pt(512, top))
        for (a, b, radius) in corners { path.addArc(tangent1End: a, tangent2End: b, radius: radius) }
        path.closeSubpath()
        return path
    }

    static func block(_ index: Int) -> CGPath {
        let width = tab.width / 3
        let x0 = index == 0 ? tab.minX - 10 : tab.minX + CGFloat(index) * width - 2
        let x1 = index == 2 ? tab.maxX + 10 : tab.minX + CGFloat(index + 1) * width
        return tabPath.intersection(CGPath(rect: CGRect(x: x0, y: tab.minY - 10, width: x1 - x0, height: tab.height + 20),
                                           transform: nil))
    }

    static func background(_ p: DeckPalette, _ ctx: CGContext, _ area: CGRect) {
        let k = area.width / 824
        func at(_ point: CGPoint) -> CGPoint {
            CGPoint(x: area.minX + (point.x - 100) * k, y: area.minY + (point.y - 100) * k)
        }
        ctx.drawLinearGradient(gradient([(0, rgb(p.tile.0)), (1, rgb(p.tile.1))]), start: at(pt(400, 100)),
                               end: at(pt(624, 924)), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        for (center, radius, color, alpha) in p.glows {
            ctx.drawRadialGradient(gradient([(0, rgb(color, alpha)), (1, rgb(color, 0))]), startCenter: at(center),
                                   startRadius: 0, endCenter: at(center), endRadius: radius * k, options: [])
        }
        if p.sheen > 0 {
            ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF, p.sheen)), (0.45, rgb(0xFFFFFF, p.sheen * 0.15)),
                                             (0.6, rgb(0xFFFFFF, 0))]),
                                   start: at(pt(512, 100)), end: at(pt(512, 924)), options: [])
            ctx.drawRadialGradient(gradient([(0, rgb(0xFFFFFF, p.sheen * 1.4)), (1, rgb(0xFFFFFF, 0))]),
                                   startCenter: at(pt(270, 190)), startRadius: 0, endCenter: at(pt(270, 190)),
                                   endRadius: 300 * k, options: [])
        }
    }

    static func blocks(_ p: DeckPalette, in ctx: CGContext) {
        for (index, color) in p.blocks.enumerated() {
            ctx.addPath(block(index))
            ctx.setFillColor(rgb(color))
            ctx.fillPath()
        }
    }

    static func flat(_ p: DeckPalette, in ctx: CGContext) {
        blocks(p, in: ctx)
        clipped(tabPath, ctx) {
            ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF, 0.3)), (0.3, rgb(0xFFFFFF, 0))]),
                                   start: pt(0, tab.minY), end: pt(0, tab.maxY), options: [])
        }
        clipped(cardPath, ctx) {
            ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF)), (1, rgb(0xE9F0FB))]),
                                   start: pt(0, card.minY), end: pt(0, card.maxY), options: [])
        }
        let t = tee(small: false)
        clipped(t, ctx) {
            ctx.drawLinearGradient(gradient([(0, rgb(0x5A9AF0)), (1, rgb(0x1F5FD6))]), start: pt(0, t.boundingBoxOfPath.minY),
                                   end: pt(0, t.boundingBoxOfPath.maxY), options: [])
        }
    }

    static func small(_ p: DeckPalette, in ctx: CGContext) {
        blocks(p, in: ctx)
        ctx.saveGState()
        setShadow(ctx, dy: 10, blur: 20, color: rgb(p.shade, 0.35))
        ctx.addPath(cardPath)
        ctx.setFillColor(rgb(p.card.0))
        ctx.fillPath()
        ctx.restoreGState()
        ctx.addPath(tee(small: true))
        ctx.setFillColor(rgb(p.tee.1))
        ctx.fillPath()
    }

    static func mono(in ctx: CGContext) {
        ctx.saveGState()
        let outsideMoat = CGMutablePath()
        outsideMoat.addRect(CGRect(x: -1024, y: -1024, width: 3072, height: 3072))
        outsideMoat.addPath(continuousRect(card.insetBy(dx: -moat, dy: -moat), radius: 100 + moat * 0.8))
        ctx.addPath(outsideMoat)
        ctx.clip(using: .evenOdd)
        ctx.addPath(tabPath)
        ctx.setFillColor(rgb(0xFFFFFF))
        ctx.fillPath()
        ctx.restoreGState()
        let cardWithHole = CGMutablePath()
        cardWithHole.addPath(cardPath)
        cardWithHole.addPath(tee(small: false))
        ctx.addPath(cardWithHole)
        ctx.setFillColor(rgb(0xFFFFFF))
        ctx.fillPath(using: .evenOdd)
    }

    static func glass(_ p: DeckPalette, in ctx: CGContext, size: Int) {
        ctx.saveGState()
        setShadow(ctx, dy: 14, blur: 28, color: rgb(p.shade, 0.26))
        ctx.addPath(tabPath)
        ctx.setFillColor(rgb(p.blocks[1]))
        ctx.fillPath()
        ctx.restoreGState()
        blocks(p, in: ctx)
        clipped(tabPath, ctx) {
            ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF, 0.4)), (0.1, rgb(0xFFFFFF, 0.24)), (0.36, rgb(0xFFFFFF, 0.05)),
                                             (0.5, rgb(0xFFFFFF, 0))]),
                                   start: pt(0, tab.minY), end: pt(0, tab.maxY), options: [])
        }
        innerRim(tabPath, width: 9, alpha: 0.95, fade: 0.32, in: ctx)

        ctx.saveGState()
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        setShadow(ctx, dy: 18, blur: 36, color: rgb(p.shade, 0.3))
        ctx.addPath(cardPath)
        ctx.setFillColor(rgb(0xFFFFFF))
        ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.setBlendMode(.clear)
        ctx.addPath(cardPath)
        ctx.fillPath()
        ctx.endTransparencyLayer()
        ctx.restoreGState()
        if let behind = frostedBehind(p, matching: ctx, sigma: CGFloat(size) * 0.018) {
            clipped(cardPath, ctx) {
                ctx.concatenate(ctx.ctm.inverted())
                ctx.draw(behind, in: CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
            }
        }
        let outside = CGMutablePath()
        outside.addRect(CGRect(x: -1024, y: -1024, width: 3072, height: 3072))
        outside.addPath(cardPath)
        clipped(cardPath, ctx) {
            ctx.setAlpha(0.78)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            ctx.drawLinearGradient(gradient([(0, rgb(p.card.0)), (1, rgb(p.card.1))]), start: pt(0, card.minY),
                                   end: pt(0, card.maxY), options: [])
            ctx.setBlendMode(.destinationOut)
            setShadow(ctx, dy: -3, blur: 10, color: rgb(0, 0.36))
            ctx.addPath(outside)
            ctx.setFillColor(rgb(0))
            ctx.fillPath(using: .evenOdd)
            ctx.endTransparencyLayer()
            ctx.setAlpha(1)
            ctx.setBlendMode(.normal)
            ctx.saveGState()
            setShadow(ctx, dy: 0, blur: 22, color: rgb(0xFFFFFF, 0.55))
            ctx.addPath(outside)
            ctx.setFillColor(rgb(0xFFFFFF, 0.2))
            ctx.fillPath(using: .evenOdd)
            ctx.restoreGState()
            ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF, 0.32)), (0.1, rgb(0xFFFFFF, 0.19)), (0.36, rgb(0xFFFFFF, 0.04)),
                                             (0.5, rgb(0xFFFFFF, 0))]),
                                   start: pt(0, card.minY), end: pt(0, card.maxY), options: [])
        }
        innerRim(cardPath, width: 10, alpha: 1, fade: 0.38, in: ctx)
        innerShade(cardPath, width: 12, color: 0x2A4C9A, alpha: 0.22, in: ctx)
        clipped(cardPath, ctx) {
            ctx.addPath(cardPath)
            ctx.setLineWidth(6)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF, 0.97)), (0.5, rgb(0xFFFFFF, 0.3)), (1, rgb(0xFFFFFF, 0.55))]),
                                   start: pt(card.minX, card.minY), end: pt(card.maxX, card.maxY), options: [])
        }

        let t = tee(small: false)
        let bounds = t.boundingBoxOfPath
        ctx.saveGState()
        setShadow(ctx, dy: 6, blur: 12, color: rgb(p.shade, 0.28))
        ctx.addPath(t)
        ctx.setFillColor(rgb(p.tee.1))
        ctx.fillPath()
        ctx.restoreGState()
        clipped(t, ctx) {
            ctx.drawLinearGradient(gradient([(0, rgb(p.tee.0)), (1, rgb(p.tee.1))]), start: pt(0, bounds.minY),
                                   end: pt(0, bounds.maxY), options: [])
            ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF, 0.16)), (0.3, rgb(0xFFFFFF, 0))]), start: pt(0, bounds.minY),
                                   end: pt(0, bounds.maxY), options: [])
        }
        innerRim(t, width: 7, alpha: 0.8, fade: 0.5, in: ctx)
        innerShade(t, width: 8, color: 0x0A2470, alpha: 0.35, in: ctx)
    }

    static func frostedBehind(_ p: DeckPalette, matching ctx: CGContext, sigma: CGFloat) -> CGImage? {
        guard let off = CGContext(data: nil, width: ctx.width, height: ctx.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        off.concatenate(ctx.ctm)
        off.addPath(continuousRect(tileRect, radius: tileRadius))
        off.clip()
        background(p, off, tileRect)
        blocks(p, in: off)
        guard let sharp = off.makeImage() else { return nil }
        let input = CIImage(cgImage: sharp)
        let blurred = input.clampedToExtent().applyingGaussianBlur(sigma: Double(sigma)).cropped(to: input.extent)
        return CIContext(options: [.workingColorSpace: colorSpace, .outputColorSpace: colorSpace])
            .createCGImage(blurred, from: input.extent)
    }

    static func finish(_ p: DeckPalette, _ ctx: CGContext) {
        let shape = continuousRect(tileRect, radius: tileRadius)
        clipped(shape, ctx) {
            ctx.addPath(shape)
            ctx.setLineWidth(8)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF, p.rim.0)), (0.4, rgb(0xFFFFFF, p.rim.1)),
                                             (1, rgb(0xFFFFFF, p.rim.2))]),
                                   start: pt(512, 100), end: pt(512, 924), options: [])
        }
    }

    static func composerLayers() -> [VectorLayer] {
        var toCanvas = CGAffineTransform(translationX: 512, y: 512).scaledBy(x: 1024 / 824, y: 1024 / 824)
            .translatedBy(x: -512, y: -512)
        func place(_ path: CGPath) -> CGPath { path.copy(using: &toCanvas) ?? path }
        let t = tee(small: false)
        let teeHole = t.subtracting(t.copy(strokingWithWidth: 4, lineCap: .round, lineJoin: .round, miterLimit: 1))
        let p = DeckPalette.standard
        return [
            VectorLayer(name: "1-tab-green", path: place(block(0)), color: p.blocks[0]),
            VectorLayer(name: "2-tab-amber", path: place(block(1)), color: p.blocks[1]),
            VectorLayer(name: "3-tab-pink", path: place(block(2)), color: p.blocks[2]),
            VectorLayer(name: "4-card", path: place(cardPath.subtracting(teeHole)), color: 0xFFFFFF),
            VectorLayer(name: "5-t", path: place(t), color: 0x1F5FD6),
        ]
    }

    static func monoPreview(ink: UInt32, tile: (UInt32, UInt32), size: Int) throws -> CGImage {
        try canvas(size) { ctx in
            let shape = continuousRect(tileRect, radius: tileRadius)
            clipped(shape, ctx) {
                ctx.drawLinearGradient(gradient([(0, rgb(tile.0)), (1, rgb(tile.1))]), start: pt(512, 100), end: pt(512, 924),
                                       options: [])
                ctx.saveGState()
                let outsideMoat = CGMutablePath()
                outsideMoat.addRect(CGRect(x: -1024, y: -1024, width: 3072, height: 3072))
                outsideMoat.addPath(continuousRect(card.insetBy(dx: -moat, dy: -moat), radius: 100 + moat * 0.8))
                ctx.addPath(outsideMoat)
                ctx.clip(using: .evenOdd)
                for (index, alpha) in [1.0, 0.68, 0.45].enumerated() {
                    ctx.addPath(block(index))
                    ctx.setFillColor(rgb(ink, CGFloat(alpha)))
                    ctx.fillPath()
                }
                ctx.restoreGState()
                let cardWithHole = CGMutablePath()
                cardWithHole.addPath(cardPath)
                cardWithHole.addPath(tee(small: false))
                ctx.addPath(cardWithHole)
                ctx.setFillColor(rgb(ink, 0.92))
                ctx.fillPath(using: .evenOdd)
                innerRim(cardPath, width: 8, alpha: 0.9, fade: 0.3, in: ctx)
            }
        }
    }
}

func clipped(_ path: CGPath, _ ctx: CGContext, _ body: () -> Void) {
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    body()
    ctx.restoreGState()
}

func innerRim(_ path: CGPath, width: CGFloat, alpha: CGFloat, fade: CGFloat, in ctx: CGContext) {
    let bounds = path.boundingBoxOfPath
    clipped(path, ctx) {
        ctx.addPath(path)
        ctx.setLineWidth(width * 2)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF, alpha)), (fade, rgb(0xFFFFFF, 0))]), start: pt(0, bounds.minY),
                               end: pt(0, bounds.maxY), options: [])
    }
}

func innerShade(_ path: CGPath, width: CGFloat, color: UInt32, alpha: CGFloat, in ctx: CGContext) {
    let bounds = path.boundingBoxOfPath
    clipped(path, ctx) {
        ctx.addPath(path)
        ctx.setLineWidth(width * 2)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        ctx.drawLinearGradient(gradient([(0.6, rgb(color, 0)), (1, rgb(color, alpha))]), start: pt(0, bounds.minY),
                               end: pt(0, bounds.maxY), options: [])
    }
}

func deckDesign(_ palette: DeckPalette, id: String, title: String) -> Design {
    var design = Design(id: id, title: title, background: palette.tile) { p, size in
        if p.mono { Deck.mono(in: p.ctx); return }
        if !p.shadows { Deck.flat(palette, in: p.ctx); return }
        if size <= 32 { Deck.small(palette, in: p.ctx); return }
        Deck.glass(palette, in: p.ctx, size: size)
    }
    design.paintBackground = { ctx, area in Deck.background(palette, ctx, area) }
    design.tileShadow = true
    design.finishTile = { ctx in Deck.finish(palette, ctx) }
    return design
}

let deck: Design = {
    var design = deckDesign(.standard, id: "deck", title: "叠层 T")
    design.composerLayers = Deck.composerLayers()
    design.appearances = {
        [("默认", try renderTile(deckDesign(.standard, id: "deck", title: "叠层 T"), size: 256, dev: false)),
         ("深色", try renderTile(deckDesign(.dark, id: "deck-dark", title: "深色"), size: 256, dev: false)),
         ("透明（示意）", try Deck.monoPreview(ink: 0xFFFFFF, tile: (0x3A3F48, 0x1E2126), size: 256)),
         ("着色（示意）", try Deck.monoPreview(ink: 0xFFC56B, tile: (0x3A3326, 0x1F1B14), size: 256))]
    }
    return design
}()

let designs: [Design] = [
    deck,
    Design(id: "glass-t", title: "玻璃 T", background: glassBackground, highlight: glassHighlight) { p, size in
        drawGlass(p, path: glassTeePath(small: size <= 32), size: size)
    },
    Design(id: "weave", title: "两线交织", background: (0x3A3F4B, 0x16181D)) { p, size in drawWeave(p, size: size) },
    Design(id: "bird-face", title: "M2 织布鸟头像") { p, size in
        let small = size <= 32
        p.fill(softTriangle(pt(690, 446), pt(872, 530), pt(690, 614), rounding: 22), Ink.beak, monoAlpha: 0.85)
        p.fill(ellipse(pt(468, 530), 288, 288), Ink.feather)
        p.fill(ellipse(pt(566, 452), small ? 54 : 46, small ? 60 : 52), Ink.eye, monoAlpha: 0)
        if !small { p.fill(ellipse(pt(550, 432), 15, 17), rgb(0xFFFFFF), monoAlpha: 0) }
    },
    Design(id: "bird", title: "M1 织布鸟全身") { p, size in
        let small = size <= 32
        p.fill(softTriangle(pt(300, 600), pt(190, 662), pt(240, 536), rounding: 26), Ink.featherDeep, monoAlpha: 0.6)
        p.fill(softTriangle(pt(700, 466), pt(842, 518), pt(700, 570), rounding: 18), Ink.beak, monoAlpha: 0.85)
        p.fill(ellipse(pt(494, 548), 232, 218), Ink.feather)
        p.fill(ellipse(pt(420, 606), 122, 74, rotation: 0.35), Ink.featherDeep, monoAlpha: 0.6)
        p.fill(ellipse(pt(610, 458), small ? 42 : 34, small ? 46 : 38), Ink.eye, monoAlpha: 0)
        if !small { p.fill(ellipse(pt(599, 444), 11, 12), rgb(0xFFFFFF), monoAlpha: 0) }
    },
    Design(id: "buddy", title: "M3 毛线小精灵") { p, size in
        var tail = cubic(pt(640, 640), pt(750, 700), pt(810, 600), pt(750, 560), steps: 50)
        tail += cubic(pt(750, 560), pt(690, 520), pt(680, 640), pt(792, 700), steps: 50).dropFirst()
        p.fill(strokePath(tail, width: size <= 32 ? 56 : 44), Ink.feather, monoAlpha: 0.6)
        p.fill(CGPath(roundedRect: CGRect(x: 236, y: 300, width: 452, height: 430), cornerWidth: 212, cornerHeight: 200,
                      transform: nil), Ink.mark)
        for x: CGFloat in [388, 532] { p.fill(ellipse(pt(x, 500), 30, 40), Ink.eye, monoAlpha: 0) }
        let smile = CGMutablePath()
        smile.addArc(center: pt(460, 560), radius: 40, startAngle: .pi * 0.2, endAngle: .pi * 0.8, clockwise: false)
        p.fill(smile.copy(strokingWithWidth: 18, lineCap: .round, lineJoin: .round, miterLimit: 1), Ink.eye, monoAlpha: 0)
    },
    Design(id: "t-buddy", title: "M4 小写 t 吉祥物") { p, size in
        let small = size <= 32
        p.fill(teeStem(small: small), Ink.mark)
        p.fill(teeBar(small: small), Ink.feather, monoAlpha: 0.6)
        if !small {
            for x: CGFloat in [444, 498] { p.fill(ellipse(pt(x, 530), 13, 18), Ink.eye, monoAlpha: 0) }
            let smile = CGMutablePath()
            smile.addArc(center: pt(471, 572), radius: 18, startAngle: .pi * 0.2, endAngle: .pi * 0.8, clockwise: false)
            p.fill(smile.copy(strokingWithWidth: 9, lineCap: .round, lineJoin: .round, miterLimit: 1), Ink.eye, monoAlpha: 0)
        }
    },
    Design(id: "rings", title: "双环") { p, size in
        let width: CGFloat = size <= 32 ? 116 : 100
        p.ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        p.fill(CGPath(ellipseIn: CGRect(x: 248, y: 340, width: 344, height: 344), transform: nil)
            .copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 1), Ink.mark)
        p.fill(CGPath(ellipseIn: CGRect(x: 432, y: 340, width: 344, height: 344), transform: nil)
            .copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 1), rgb(0xFFFFFF, 0.72),
            monoAlpha: 0.65)
        p.ctx.endTransparencyLayer()
    },
    Design(id: "t", title: "小写 t") { p, size in
        p.fill(teeStem(small: size <= 32), Ink.mark)
        p.fill(teeBar(small: size <= 32), Ink.mark)
    },
    Design(id: "t-duo", title: "双色小写 t") { p, size in
        p.fill(teeStem(small: size <= 32), Ink.mark)
        p.fill(teeBar(small: size <= 32), Ink.feather, monoAlpha: 0.6)
    },
    Design(id: "knot", title: "编织结") { p, size in
        drawKnot(macKnot(size: size), color: Ink.mark, in: p.ctx)
    },
]

let defaultDesign = "deck"
var current = designs.first { $0.id == defaultDesign }!

func drawForeground(_ design: Design, in ctx: CGContext, size: Int, mono: Bool, shadows: Bool = true) {
    ctx.saveGState()
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    design.draw(Painter(ctx: ctx, mono: mono, shadows: shadows), size)
    ctx.endTransparencyLayer()
    ctx.restoreGState()
}


func canvas(_ size: Int, _ draw: (CGContext) throws -> Void) throws -> CGImage {
    guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                              space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw IconError("无法创建 \(size)px 位图") }
    let k = CGFloat(size) / 1024
    ctx.translateBy(x: 0, y: CGFloat(size))
    ctx.scaleBy(x: k, y: -k)
    ctx.interpolationQuality = .high
    try draw(ctx)
    guard let image = ctx.makeImage() else { throw IconError("无法输出位图") }
    return image
}

func contentGeometry(_ design: Design, size: Int) throws -> (bounds: CGRect, radius: CGFloat) {
    let side = 256
    let image = try canvas(side) { drawForeground(design, in: $0, size: size, mono: true) }
    guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { throw IconError("无法读取剪影") }
    let row = image.bytesPerRow
    var (minX, minY, maxX, maxY) = (side, side, -1, -1)
    var opaque: [(Int, Int)] = []
    for y in 0..<side {
        for x in 0..<side where bytes[y * row + x * 4 + 3] > 8 {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            opaque.append((x, y))
        }
    }
    guard maxX >= minX else { throw IconError("方案 \(design.id) 的剪影是空的") }
    let k = 1024 / CGFloat(side)
    let bounds = CGRect(x: CGFloat(minX) * k, y: CGFloat(minY) * k,
                        width: CGFloat(maxX - minX + 1) * k, height: CGFloat(maxY - minY + 1) * k)
    let cx = CGFloat(minX + maxX + 1) / 2, cy = CGFloat(minY + maxY + 1) / 2
    var farthest: CGFloat = 0
    for (x, y) in opaque {
        let dx = max(abs(CGFloat(x) - cx), abs(CGFloat(x + 1) - cx)), dy = max(abs(CGFloat(y) - cy), abs(CGFloat(y + 1) - cy))
        farthest = max(farthest, hypot(dx, dy))
    }
    return (bounds, farthest * k)
}

func fitted(_ design: Design, size: Int, extent: CGFloat, radius: CGFloat? = nil, in ctx: CGContext) throws {
    let (bounds, farthest) = try contentGeometry(design, size: size)
    var factor = extent / max(bounds.width, bounds.height)
    if let radius { factor = min(factor, radius / farthest) }
    ctx.translateBy(x: 512, y: 512)
    ctx.scaleBy(x: factor, y: factor)
    ctx.translateBy(x: -bounds.midX, y: -bounds.midY)
}

func renderTile(_ design: Design, size: Int, dev: Bool) throws -> CGImage {
    try canvas(size) { ctx in
        let shape = continuousRect(tileRect, radius: tileRadius)
        if design.tileShadow && size >= 64 {
            ctx.saveGState()
            setShadow(ctx, dy: 10, blur: 24, color: rgb(0, 0.28))
            ctx.addPath(shape)
            ctx.setFillColor(rgb(design.background.1))
            ctx.fillPath()
            ctx.restoreGState()
        }
        ctx.saveGState()
        ctx.addPath(shape)
        ctx.clip()
        drawBackground(design, in: ctx, area: tileRect)
        drawForeground(design, in: ctx, size: size, mono: false)
        ctx.restoreGState()
        if size >= 64, let finish = design.finishTile { finish(ctx) }
        if dev { drawDevMarks(in: ctx, shape: shape, size: size) }
    }
}

func drawDevMarks(in ctx: CGContext, shape: CGPath, size: Int) {
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    ctx.addPath(shape)
    ctx.setStrokeColor(Ink.devAmber)
    ctx.setLineWidth(max(2 * 1024 / CGFloat(size), 40))
    ctx.strokePath()
    ctx.restoreGState()
    guard size >= 64 else { return }
    let badge = CGRect(x: 600, y: 736, width: 220, height: 112)
    ctx.addPath(CGPath(roundedRect: badge, cornerWidth: 34, cornerHeight: 34, transform: nil))
    ctx.setFillColor(Ink.devAmber)
    ctx.fillPath()
    let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 70, nil)
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: "DEV", attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): Ink.devInk,
    ]))
    let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    ctx.saveGState()
    ctx.translateBy(x: badge.midX, y: badge.midY)
    ctx.scaleBy(x: 1, y: -1)
    ctx.textPosition = CGPoint(x: -bounds.midX, y: -bounds.midY)
    CTLineDraw(line, ctx)
    ctx.restoreGState()
}


let androidExtent: CGFloat = 54.5 * 1024 / 108
let androidRadius: CGFloat = 32 * 1024 / 108

func renderAndroidForeground(_ design: Design, size: Int) throws -> CGImage {
    try canvas(size) { ctx in
        try fitted(design, size: size, extent: androidExtent, radius: androidRadius, in: ctx)
        drawForeground(design, in: ctx, size: size, mono: false, shadows: false)
    }
}

func renderAndroidMonochrome(_ design: Design, size: Int) throws -> CGImage {
    try canvas(size) { ctx in
        try fitted(design, size: size, extent: androidExtent, radius: androidRadius, in: ctx)
        drawForeground(design, in: ctx, size: size, mono: true)
    }
}

func renderAndroidBackground(_ design: Design, size: Int) throws -> CGImage {
    try canvas(size) { drawBackground(design, in: $0, area: fullCanvas) }
}

func renderPlay(_ design: Design) throws -> CGImage {
    try canvas(512) { ctx in
        drawBackground(design, in: ctx, area: fullCanvas)
        try fitted(design, size: 512, extent: 640, in: ctx)
        drawForeground(design, in: ctx, size: 512, mono: false, shadows: false)
    }
}


func writeSVG(_ layer: VectorLayer, to path: String) throws {
    var d = ""
    func f(_ v: CGFloat) -> String { String(format: "%.2f", v) }
    layer.path.applyWithBlock { element in
        let e = element.pointee
        switch e.type {
        case .moveToPoint: d += "M\(f(e.points[0].x)) \(f(e.points[0].y))"
        case .addLineToPoint: d += "L\(f(e.points[0].x)) \(f(e.points[0].y))"
        case .addQuadCurveToPoint:
            d += "Q\(f(e.points[0].x)) \(f(e.points[0].y)) \(f(e.points[1].x)) \(f(e.points[1].y))"
        case .addCurveToPoint:
            d += "C\(f(e.points[0].x)) \(f(e.points[0].y)) \(f(e.points[1].x)) \(f(e.points[1].y)) "
                + "\(f(e.points[2].x)) \(f(e.points[2].y))"
        case .closeSubpath: d += "Z"
        @unknown default: break
        }
    }
    let svg = """
    <svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
      <path fill="\(String(format: "#%06X", layer.color))" fill-rule="evenodd" d="\(d)"/>
    </svg>

    """
    let url = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try svg.write(to: url, atomically: true, encoding: .utf8)
}

func writePNG(_ image: CGImage, to path: String) throws {
    let url = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)
    else { throw IconError("无法创建 \(path)") }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw IconError("无法写入 \(path)") }
}

let icnsSizes = [
    (16, "icon_16x16"), (32, "icon_16x16@2x"),
    (32, "icon_32x32"), (64, "icon_32x32@2x"),
    (128, "icon_128x128"), (256, "icon_128x128@2x"),
    (256, "icon_256x256"), (512, "icon_256x256@2x"),
    (512, "icon_512x512"), (1024, "icon_512x512@2x"),
]

func writeIcns(_ design: Design, to path: String, dev: Bool) throws {
    let manager = FileManager.default
    let work = manager.temporaryDirectory.appendingPathComponent("texo-icon-\(UUID().uuidString)")
    let iconset = work.appendingPathComponent("Texo.iconset")
    try manager.createDirectory(at: iconset, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: work) }
    var rendered: [Int: CGImage] = [:]
    for (size, name) in icnsSizes {
        let image = try rendered[size] ?? renderTile(design, size: size, dev: dev)
        rendered[size] = image
        try writePNG(image, to: iconset.appendingPathComponent(name + ".png").path)
    }
    let encoded = work.appendingPathComponent("Texo.icns")
    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["-c", "icns", iconset.path, "-o", encoded.path]
    try iconutil.run()
    iconutil.waitUntilExit()
    guard iconutil.terminationStatus == 0 else { throw IconError("iconutil 无法生成图标") }
    try manager.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                                withIntermediateDirectories: true)
    try Data(contentsOf: encoded).write(to: URL(fileURLWithPath: path), options: .atomic)
    print(path)
}

let densities: [(String, CGFloat)] = [("mdpi", 1), ("hdpi", 1.5), ("xhdpi", 2), ("xxhdpi", 3), ("xxxhdpi", 4)]

func writeAndroid(_ design: Design, res: String) throws {
    for (name, factor) in densities {
        let dir = "\(res)/mipmap-\(name)"
        let layer = Int(108 * factor), legacy = Int(48 * factor)
        try writePNG(try renderTile(design, size: legacy, dev: false), to: dir + "/ic_launcher.png")
        try writePNG(try renderAndroidForeground(design, size: layer), to: dir + "/ic_launcher_foreground.png")
        try writePNG(try renderAndroidBackground(design, size: layer), to: dir + "/ic_launcher_background.png")
        try writePNG(try renderAndroidMonochrome(design, size: layer), to: dir + "/ic_launcher_monochrome.png")
    }
    try writePNG(try renderTile(design, size: 192, dev: false), to: res + "/drawable-nodpi/ic_agent_texo_agent.png")
    print(res)
}

func newSheet(_ width: Int, _ height: Int, _ fill: CGColor) throws -> CGContext {
    guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                              space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw IconError("无法创建 \(width)×\(height) 画布") }
    ctx.setFillColor(fill)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return ctx
}

func drawAndroid(_ design: Design, in ctx: CGContext, frame: CGRect, circle: Bool, themed: Bool) throws {
    let px = Int(frame.width * 108 / 72)
    let layer = frame.insetBy(dx: -frame.width * 18 / 72, dy: -frame.height * 18 / 72)
    let mask = circle ? CGPath(ellipseIn: frame, transform: nil) : continuousRect(frame, radius: frame.width * 0.3)
    ctx.saveGState()
    ctx.addPath(mask)
    ctx.clip()
    if themed {
        ctx.setFillColor(rgb(0xD7E3F7))
        ctx.fill(layer)
        ctx.clip(to: layer, mask: try renderAndroidMonochrome(design, size: px))
        ctx.setFillColor(rgb(0x1F3B63))
        ctx.fill(layer)
    } else {
        ctx.draw(try renderAndroidBackground(design, size: px), in: layer)
        ctx.draw(try renderAndroidForeground(design, size: px), in: layer)
    }
    ctx.restoreGState()
}

func label(_ text: String, at point: CGPoint, size: CGFloat, color: CGColor, in ctx: CGContext) {
    let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString, size, nil)
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
    ]))
    ctx.textPosition = point
    CTLineDraw(line, ctx)
}

func writePreviews(_ design: Design, to dir: String) throws {
    try writePNG(try renderTile(design, size: 1024, dev: false), to: dir + "/texo-icon.png")
    try writePNG(try renderPlay(design), to: dir + "/texo-icon-play-512.png")
    if design.composerLayers.isEmpty {
        try writePNG(try renderAndroidBackground(design, size: 1024), to: dir + "/texo-icon-layer-background.png")
        try writePNG(try canvas(1024) { ctx in
            ctx.translateBy(x: 512, y: 512)
            ctx.scaleBy(x: 1024 / 824, y: 1024 / 824)
            ctx.translateBy(x: -512, y: -512)
            drawForeground(design, in: ctx, size: 1024, mono: false)
        }, to: dir + "/texo-icon-layer-foreground.png")
    } else {
        for layer in design.composerLayers {
            try writeSVG(layer, to: dir + "/icon-composer/\(layer.name).svg")
            try writePNG(try canvas(1024) { ctx in
                ctx.addPath(layer.path)
                ctx.setFillColor(rgb(layer.color))
                ctx.fillPath()
            }, to: dir + "/icon-composer/\(layer.name).png")
        }
    }
    if let appearances = design.appearances {
        let items = try appearances()
        let cell = 256, pad = 32, labelHeight = 40
        let sheet = try newSheet(items.count * (cell + pad) + pad, cell + 2 * pad + labelHeight, rgb(0x1E1F22))
        for (index, item) in items.enumerated() {
            let x = pad + index * (cell + pad)
            sheet.draw(item.1, in: CGRect(x: x, y: pad + labelHeight, width: cell, height: cell))
            let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString, 18, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: item.0, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font]))
            let textWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            label(item.0, at: CGPoint(x: CGFloat(x) + (CGFloat(cell) - textWidth) / 2, y: CGFloat(pad)), size: 18,
                  color: rgb(0xD5D8DE), in: sheet)
        }
        try writePNG(sheet.makeImage()!, to: dir + "/texo-icon-appearances.png")
    }

    let sizes = [256, 128, 64, 32, 16]
    let pad = 24
    let row = sizes[0] + 2 * pad
    let width = sizes.reduce(pad) { $0 + $1 + pad } + 128 + pad
    let sheet = try newSheet(width, row * 2, rgb(0xF2F3F5))
    for (index, background) in [(0, rgb(0x1E1F22)), (1, rgb(0xF2F3F5))] {
        let y = index * row
        sheet.setFillColor(background)
        sheet.fill(CGRect(x: 0, y: y, width: width, height: row))
        var x = pad
        for size in sizes {
            sheet.draw(try renderTile(design, size: size, dev: false),
                       in: CGRect(x: x, y: y + (row - size) / 2, width: size, height: size))
            x += size + pad
        }
        sheet.draw(try renderTile(design, size: 128, dev: true),
                   in: CGRect(x: x, y: y + (row - 128) / 2, width: 128, height: 128))
    }
    try writePNG(sheet.makeImage()!, to: dir + "/texo-icon-sizes.png")

    let side: CGFloat = 216, gap: CGFloat = 48
    let android = try newSheet(Int(side * 3 + gap * 4), Int(side + gap * 2), rgb(0xE9ECEF))
    for index in 0..<3 {
        let frame = CGRect(x: gap + CGFloat(index) * (side + gap), y: gap, width: side, height: side)
        try drawAndroid(design, in: android, frame: frame, circle: index == 0, themed: index == 2)
    }
    try writePNG(android.makeImage()!, to: dir + "/texo-icon-android.png")
    print(dir)
}

func writeContactSheet(to path: String) throws {
    let rowHeight: CGFloat = 176, width: CGFloat = 1180
    let sheet = try newSheet(Int(width), Int(rowHeight * CGFloat(designs.count) + 40), rgb(0xF4F5F7))
    let neighbours: [UInt32] = [0x3A8DFF, 0x34C759, 0xFF9F0A, 0xFF375F]
    for (index, design) in designs.enumerated() {
        let top = CGFloat(designs.count - 1 - index) * rowHeight + 20
        label("\(design.title)（\(design.id)）", at: CGPoint(x: 24, y: top + rowHeight - 30), size: 18,
              color: rgb(0x2B2F36), in: sheet)
        for (k, wallpaper) in [(0, (0x1B2A4A as UInt32, 0x5B3A7A as UInt32)), (1, (0xDDE7F5, 0xF6E9F2))].enumerated() {
            let area = CGRect(x: 24 + CGFloat(k) * 380, y: top + 10, width: 360, height: 118)
            sheet.saveGState()
            sheet.addPath(CGPath(roundedRect: area, cornerWidth: 14, cornerHeight: 14, transform: nil))
            sheet.clip()
            sheet.drawLinearGradient(gradient([(0, rgb(wallpaper.1.0)), (1, rgb(wallpaper.1.1))]),
                                     start: CGPoint(x: area.minX, y: area.minY), end: CGPoint(x: area.maxX, y: area.maxY),
                                     options: [])
            let dock = CGRect(x: area.minX + 20, y: area.minY + 14, width: area.width - 40, height: 84)
            sheet.addPath(CGPath(roundedRect: dock, cornerWidth: 22, cornerHeight: 22, transform: nil))
            sheet.setFillColor(k == 0 ? rgb(0xFFFFFF, 0.16) : rgb(0xFFFFFF, 0.55))
            sheet.fillPath()
            var x = dock.minX + 12
            for slot in 0..<5 {
                let frame = CGRect(x: x, y: dock.minY + 10, width: 64, height: 64)
                if slot == 2 {
                    sheet.draw(try renderTile(design, size: 128, dev: false), in: frame.insetBy(dx: -6.5, dy: -6.5))
                } else {
                    let tile = frame.insetBy(dx: 64 * 0.098 * 0.5, dy: 64 * 0.098 * 0.5)
                    sheet.addPath(continuousRect(tile, radius: tile.width * 0.225))
                    sheet.setFillColor(rgb(neighbours[slot < 2 ? slot : slot - 1]))
                    sheet.fillPath()
                }
                x += 64
            }
            sheet.restoreGState()
        }
        sheet.draw(try renderTile(design, size: 32, dev: false), in: CGRect(x: 788, y: top + 60, width: 32, height: 32))
        sheet.draw(try renderTile(design, size: 16, dev: false), in: CGRect(x: 832, y: top + 68, width: 16, height: 16))
        try drawAndroid(design, in: sheet, frame: CGRect(x: 880, y: top + 28, width: 84, height: 84), circle: true, themed: false)
        try drawAndroid(design, in: sheet, frame: CGRect(x: 990, y: top + 28, width: 84, height: 84), circle: false, themed: true)
    }
    try writePNG(sheet.makeImage()!, to: path)
    print(path)
}

func writeRepository() throws {
    try writeIcns(current, to: "app/Resources/Texo.icns", dev: false)
    try writeIcns(current, to: "app/Resources/Texo-Dev.icns", dev: true)
    try writeAndroid(current, res: "android/app/src/main/res")
    try writePreviews(current, to: "docs/design/assets")
}

func design(named id: String) throws -> Design {
    guard let found = designs.first(where: { $0.id == id }) else {
        throw IconError("没有方案 \(id)；可选：\(designs.map(\.id).joined(separator: "、"))")
    }
    return found
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case nil:
    try writeRepository()
case "--design" where arguments.count == 2:
    current = try design(named: arguments[1])
    try writeRepository()
case "preview" where (2...3).contains(arguments.count):
    if arguments.count == 3 { current = try design(named: arguments[2]) }
    try writePreviews(current, to: arguments[1])
case "candidates" where arguments.count == 2:
    for candidate in designs {
        let dir = arguments[1] + "/" + candidate.id
        try writeIcns(candidate, to: dir + "/Texo.icns", dev: false)
        try writeIcns(candidate, to: dir + "/Texo-Dev.icns", dev: true)
        try writeAndroid(candidate, res: dir + "/android-res")
        try writePreviews(candidate, to: dir + "/preview")
    }
    try writeContactSheet(to: arguments[1] + "/contact-sheet.png")
default:
    throw IconError("用法：swift tool/make-icon.swift [--design <方案> | candidates <目录> | preview <目录> [方案]]")
}
