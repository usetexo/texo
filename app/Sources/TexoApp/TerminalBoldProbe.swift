import AppKit
import Foundation
import GhosttyTerminal
import IOSurface
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=bold app/.build/debug/Context
/// ```
///
///
///
///
///
///
enum TerminalBoldProbe {
    private static let windowSize = NSSize(width: 900, height: 600)
    private static var sample: String {
        ProcessInfo.processInfo.environment["TEXO_BOLD_SAMPLE"] ?? "正常 normal ABC 123"
    }

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        guard let binary = ProbeSupport.locate("texo-session") else {
            print("· 跳过「终端怎么画粗体」：找不到 texo-session，先 cargo build")
            return true
        }
        let root = ProbeSupport.claimProbeRoot(setEnv: false)
        defer { ProbeSupport.releaseProbeRoot(root) }

        let ready = root.appendingPathComponent("ready-bold").path
        let script = """
            printf 'BOLDPROBE\\n'; : > '\(ready)'; \
            printf '\(sample)\\n'; printf '\\033[1m\(sample)\\033[0m\\n'; exec sleep 300
            """
        guard let host = ProbeSupport.spawnSession(
            binary: binary, root: root, id: "bold", cols: 80, rows: 24,
            script: script, ready: ready
        ), let session = ProbeSupport.fakeSession(
            id: "bold", socket: host.socket, pid: host.pid
        ) else {
            print("✗ 起不来 texo-session")
            return false
        }
        defer { host.process.terminate() }

        let pane = TerminalPane(session: session)
        defer { pane.detach() }
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10_000, y: -10_000), size: windowSize),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(
            rootView: TerminalPaneView(pane: pane, isVisible: true, isFocused: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        )
        window.makeKeyAndOrderFront(nil)
        _ = ProbeSupport.waitFor(timeout: 10) { (pane.viewportText ?? "").contains("BOLDPROBE") }
        ProbeSupport.settle(1.2)   // Wait for Ghostty to render a frame.

        guard let terminal = findTerminal(of: pane.state, in: window) else {
            print("✗ 窗口里找不到终端 view")
            return false
        }
        guard let frame = pixels(of: terminal) else {
            check(false, "读到了 ghostty 画的那块像素", "层树里找不到 IOSurface")
            return false
        }
        print("── ghostty 交出来的那一帧：\(frame.width)×\(frame.height) 像素")

        let bands = frame.inkBands()
        check(bands.count >= 3, "认出了三行字（标记 / 正常 / 粗体）", "只认出 \(bands.count) 段")
        guard bands.count >= 3 else { return false }
        let plain = frame.measure(bands[1])
        let bold = frame.measure(bands[2])
        print("── 终端")
        print(String(format: "   正常：墨 %.0f，亮点 %d，最亮 %.3f", plain.ink, plain.lit, plain.peak))
        print(String(format: "   粗体：墨 %.0f，亮点 %d，最亮 %.3f", bold.ink, bold.lit, bold.peak))
        let terminalRatio = plain.ink > 0 ? bold.ink / plain.ink : 0
        print(String(
            format: "   → 粗体比正常多 %.1f%% 的墨；最亮值 %@（差 %.3f）",
            (terminalRatio - 1) * 100,
            abs(bold.peak - plain.peak) < 0.02 ? "没变" : "变了", bold.peak - plain.peak
        ))

        print("── 面板的候选（同样是 2x 像素、同样数墨）")
        let monaco = TerminalFont.nsFont()
        let base = Offscreen.ink(sample, font: monaco, stroke: nil)
        var best: (name: String, delta: CGFloat)?
        for (name, font, stroke) in candidates(monaco) {
            let ink = Offscreen.ink(sample, font: font, stroke: stroke)
            let ratio = base > 0 ? ink / base : 0
            let delta = abs(ratio - terminalRatio)
            print(String(format: "   %-22@ 比正常多 %.1f%%（离终端 %.1f 个百分点）",
                         name as NSString, (ratio - 1) * 100, delta * 100))
            if best == nil || delta < best!.delta { best = (name, delta) }
        }
        if let best {
            print("   → 最接近终端的是 \(best.name)（差 \(String(format: "%.1f", best.delta * 100)) 个百分点）")
        }
        return ok
    }

    private static func candidates(_ monaco: NSFont) -> [(String, NSFont, CGFloat?)] {
        let size = TerminalFont.size
        return [
            ("Monaco 正常（不加粗）", monaco, nil),
            ("SF Mono medium", .monospacedSystemFont(ofSize: size, weight: .medium), nil),
            ("SF Mono semibold（原先）", .monospacedSystemFont(ofSize: size, weight: .semibold), nil),
            ("SF Mono bold（现在）", .monospacedSystemFont(ofSize: size, weight: .bold), nil),
            ("SF Mono heavy", .monospacedSystemFont(ofSize: size, weight: .heavy), nil),
            ("SF Mono bold + 描边 -1.5", .monospacedSystemFont(ofSize: size, weight: .bold), -1.5),
            ("Monaco 描边 -2.5", monaco, -2.5),
            ("Monaco 描边 -4.0", monaco, -4.0),
        ]
    }


    private enum Offscreen {
        @MainActor
        static func ink(_ text: String, font: NSFont, stroke: CGFloat?) -> CGFloat {
            let scale: CGFloat = 2
            let size = NSSize(width: 320, height: 24)
            let image = NSImage(size: NSSize(width: size.width * scale, height: size.height * scale))
            image.lockFocus()
            NSGraphicsContext.current?.cgContext.scaleBy(x: scale, y: scale)
            NSColor(srgbRed: 0.094, green: 0.102, blue: 0.118, alpha: 1).setFill()
            NSRect(origin: .zero, size: size).fill()
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: NSColor(white: 0.84, alpha: 1),
            ]
            if let stroke {
                attrs[.strokeWidth] = stroke
                attrs[.strokeColor] = NSColor(white: 0.84, alpha: 1)
            }
            NSAttributedString(string: text, attributes: attrs).draw(at: NSPoint(x: 2, y: 4))
            image.unlockFocus()
            guard let rep = NSBitmapImageRep(data: image.tiffRepresentation ?? Data()),
                  let cg = rep.cgImage
            else { return 0 }
            return Frame(cgImage: cg)?.measure(0 ..< cg.height).ink ?? 0
        }
    }


    private struct Frame {
        let width: Int
        let height: Int
        let luma: [CGFloat]
        let background: CGFloat

        init?(cgImage: CGImage) {
            let w = cgImage.width, h = cgImage.height
            var data = [UInt8](repeating: 0, count: w * h * 4)
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(
                      data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  )
            else { return nil }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            self.init(width: w, height: h, rgba: data, bytesPerRow: w * 4, bgra: false)
        }

        init(width: Int, height: Int, rgba: [UInt8], bytesPerRow: Int, bgra: Bool) {
            self.width = width
            self.height = height
            var luma = [CGFloat](repeating: 0, count: width * height)
            for y in 0 ..< height {
                for x in 0 ..< width {
                    let i = y * bytesPerRow + x * 4
                    let r = CGFloat(rgba[bgra ? i + 2 : i]) / 255
                    let g = CGFloat(rgba[i + 1]) / 255
                    let b = CGFloat(rgba[bgra ? i : i + 2]) / 255
                    luma[y * width + x] = 0.2126 * r + 0.7152 * g + 0.0722 * b
                }
            }
            self.luma = luma
            var histogram = [Int](repeating: 0, count: 64)
            for value in luma { histogram[min(63, Int(value * 63))] += 1 }
            let top = histogram.enumerated().max { $0.element < $1.element }?.offset ?? 0
            background = CGFloat(top) / 63
        }

        func inkBands(threshold: CGFloat = 0.06) -> [Range<Int>] {
            var bands: [Range<Int>] = []
            var start: Int?
            for y in 0 ..< height {
                let inked = (0 ..< width).contains {
                    luma[y * width + $0] - background > threshold
                }
                switch (inked, start) {
                case (true, nil): start = y
                case (false, let s?):
                    if y - s >= 3 { bands.append(s ..< y) }
                    start = nil
                default: break
                }
            }
            if let s = start, height - s >= 3 { bands.append(s ..< height) }
            return bands
        }

        func measure(_ rows: Range<Int>) -> (ink: CGFloat, lit: Int, peak: CGFloat) {
            var ink: CGFloat = 0
            var lit = 0
            var peak: CGFloat = 0
            for y in rows.clamped(to: 0 ..< height) {
                for x in 0 ..< width {
                    let value = luma[y * width + x] - background
                    if value > 0.06 { lit += 1 }
                    if value > 0 { ink += value }
                    peak = max(peak, luma[y * width + x])
                }
            }
            return (ink, lit, peak)
        }
    }

    @MainActor
    private static func pixels(of view: NSView) -> Frame? {
        func find(_ layer: CALayer) -> IOSurfaceRef? {
            if let contents = layer.contents {
                let object = contents as AnyObject
                if CFGetTypeID(object) == IOSurfaceGetTypeID() {
                    // swiftlint:disable:next force_cast
                    return (object as! IOSurfaceRef)
                }
            }
            for sub in layer.sublayers ?? [] {
                if let found = find(sub) { return found }
            }
            return nil
        }
        guard let layer = view.layer, let surface = find(layer) else { return nil }
        IOSurfaceLock(surface, .readOnly, nil)
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        let stride = IOSurfaceGetBytesPerRow(surface)
        let bytes = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        var buffer = [UInt8](repeating: 0, count: stride * height)
        buffer.withUnsafeMutableBytes { raw in
            raw.baseAddress?.copyMemory(from: bytes, byteCount: stride * height)
        }
        if let dump = ProcessInfo.processInfo.environment["TEXO_BOLD_DUMP"],
           let space = CGColorSpace(name: CGColorSpace.sRGB),
           let ctx = CGContext(
               data: &buffer, width: width, height: height, bitsPerComponent: 8,
               bytesPerRow: stride, space: space,
               bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                   | CGBitmapInfo.byteOrder32Little.rawValue
           ),
           let image = ctx.makeImage(),
           let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        {
            try? png.write(to: URL(fileURLWithPath: dump))
            print("── 这一帧存到了 \(dump)")
        }
        return Frame(width: width, height: height, rgba: buffer, bytesPerRow: stride, bgra: true)
    }

    @MainActor
    private static func findTerminal(of state: TerminalViewState, in window: NSWindow) -> NSView? {
        func search(_ view: NSView) -> NSView? {
            if let terminal = view as? TerminalView, terminal.delegate === state { return terminal }
            for sub in view.subviews { if let hit = search(sub) { return hit } }
            return nil
        }
        return window.contentView.flatMap(search)
    }
}
