import AppKit
import Foundation
import GhosttyTerminal
import IOSurface
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=scale app/.build/debug/Context
/// ```
///
///
///
enum ScaleProbe {
    private static let windowSize = NSSize(width: 900, height: 600)

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        guard let binary = ProbeSupport.locate("texo-session") else {
            print("✗ 找不到 texo-session，先 cargo build")
            return false
        }
        let root = ProbeSupport.claimProbeRoot(setEnv: false)
        defer { ProbeSupport.releaseProbeRoot(root) }

        guard let hostA = spawn(binary, root: root, id: "scaleA"),
              let hostB = spawn(binary, root: root, id: "scaleB"),
              let sessionA = ProbeSupport.fakeSession(
                  id: "scaleA", socket: hostA.socket, pid: hostA.pid
              ),
              let sessionB = ProbeSupport.fakeSession(
                  id: "scaleB", socket: hostB.socket, pid: hostB.pid
              )
        else {
            print("✗ 起不来两个 texo-session")
            return false
        }
        defer { hostA.process.terminate(); hostB.process.terminate() }

        let paneA = TerminalPane(session: sessionA)
        let paneB = TerminalPane(session: sessionB)
        defer { paneA.detach(); paneB.detach() }

        let selection = Selection("scaleA")
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: windowSize),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(
            rootView: Deck(selection: selection, panes: ["scaleA": paneA, "scaleB": paneB])
        )
        window.makeKeyAndOrderFront(nil)
        _ = ProbeSupport.waitFor(timeout: 10) { (paneA.viewportText ?? "").contains("SCALE") }
        ProbeSupport.settle(0.8)

        guard let terminal = findTerminal(of: paneA.state, in: window) else {
            print("✗ 窗口里找不到 A 的终端 view")
            return false
        }

        func audit(_ moment: String) -> Bool {
            let report = Report(view: terminal)
            print("── \(moment)")
            print(report.description)
            var clean = true
            for problem in report.problems {
                check(false, "\(moment)：\(problem)")
                clean = false
            }
            if clean { check(true, "\(moment)：每一层都是 1:1") }
            return clean
        }

        _ = audit("刚起来")

        selection.current = "scaleB"
        ProbeSupport.settle(0.6)
        selection.current = "scaleA"
        ProbeSupport.settle(0.8)
        _ = audit("切走再切回来")

        window.setContentSize(NSSize(width: windowSize.width + 0.5, height: windowSize.height))
        ProbeSupport.settle(0.8)
        _ = audit("窗口宽度带半个点")

        //
        //
        var seen: Set<CGFloat> = []
        var worstSurface: String?
        func sample() {
            guard let layer = terminal.layer else { return }
            seen.insert(layer.contentsScale)
            if let pixels = ioSurfaceSize(layer.contents),
               layer.contentsScale != 0,
               pixels.height / layer.contentsScale != terminal.bounds.height
            {
                worstSurface = "IOSurface=\(fmt(pixels))"
                    + " contentsScale=\(layer.contentsScale)"
                    + " → 占 \(trim(pixels.height / layer.contentsScale)) 点，"
                    + "而视图是 \(trim(terminal.bounds.height)) 点"
            }
        }

        for step in 0 ..< 40 {
            let width = windowSize.width - CGFloat(step) * 7
            window.setContentSize(NSSize(width: width, height: windowSize.height - CGFloat(step) * 3))
            for _ in 0 ..< 12 {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
                sample()
            }
        }
        for _ in 0 ..< 400 {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
            sample()
        }

        print("── 拉扯窗口期间见过的 contentsScale")
        print(seen.sorted().map { "\($0)" }.joined(separator: " / "))
        check(
            seen == [window.backingScaleFactor],
            "拉扯窗口的过程中 contentsScale 一直是 \(window.backingScaleFactor)",
            "还见过 \(seen.subtracting([window.backingScaleFactor]).sorted())"
        )
        check(worstSurface == nil, "IOSurface 的像素数和它占的点数始终对得上", worstSurface ?? "")
        _ = audit("拉扯完，静置")

        var alphas: Set<Float> = []
        func sampleAlpha() {
            var node: CALayer? = terminal.layer
            var product: Float = 1
            var depth = 0
            while let layer = node, depth < 14 {
                product *= layer.presentation()?.opacity ?? layer.opacity
                node = layer.superlayer
                depth += 1
            }
            alphas.insert((product * 1000).rounded() / 1000)
        }
        for round in 0 ..< 6 {
            selection.current = round % 2 == 0 ? "scaleB" : "scaleA"
            for _ in 0 ..< 120 {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
                if selection.current == "scaleA" { sampleAlpha() }
            }
        }
        selection.current = "scaleA"
        ProbeSupport.settle(1.0)
        sampleAlpha()
        print("── 露在外面时，这块屏的合成 alpha（整条链相乘）")
        print(alphas.sorted().map { "\($0)" }.joined(separator: " / "))
        check(
            alphas.max() == 1.0,
            "切换落定之后这块屏是完全不透明的",
            "整条链最大只到 \(alphas.max() ?? 0)"
        )
        check(
            terminal.layer.map { ($0.presentation()?.opacity ?? $0.opacity) == 1 } ?? false,
            "终端自己那层的 opacity 是 1"
        )

        //
        //
        let split = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: windowSize),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        split.contentView = NSHostingView(
            rootView: SplitHarness(selection: selection, panes: ["scaleA": paneA, "scaleB": paneB])
        )
        split.makeKeyAndOrderFront(nil)
        ProbeSupport.settle(0.6)

        var offenders: [String] = []
        for step in 0 ..< 60 {
            split.setContentSize(NSSize(
                width: 700 + CGFloat(step) * 4.5,
                height: windowSize.height
            ))
            ProbeSupport.settle(0.05)
            guard let view = findTerminal(of: paneA.state, in: split) else { continue }
            let origin = view.convert(CGPoint.zero, to: nil)
            let scale = split.backingScaleFactor
            let px = CGPoint(x: origin.x * scale, y: origin.y * scale)
            let sizePx = CGSize(width: view.bounds.width * scale, height: view.bounds.height * scale)
            let offGrid = px.x != px.x.rounded() || px.y != px.y.rounded()
                || sizePx.width != sizePx.width.rounded()
                || sizePx.height != sizePx.height.rounded()
            if offGrid {
                offenders.append(
                    "窗口宽 \(trim(split.frame.width))："
                        + "原点=\(fmt(origin)) → 像素 \(fmt(px))，"
                        + "尺寸=\(fmt(view.bounds.size)) → 像素 \(fmt(sizePx))"
                )
            }
        }
        print("── 侧栏在旁边时，终端落在哪个像素上（扫了 60 个窗口宽度）")
        if offenders.isEmpty {
            print("每一个都落在整像素上")
        } else {
            for line in offenders.prefix(12) { print(line) }
            if offenders.count > 12 { print("……还有 \(offenders.count - 12) 个") }
        }
        check(
            offenders.isEmpty,
            "HSplitView 旁边的终端始终落在整像素上",
            "\(offenders.count)/60 个窗口宽度让它落在半个像素上"
        )

        return ok
    }


    private struct Report: CustomStringConvertible {
        let scale: CGFloat
        let bounds: CGRect
        let lines: [String]
        let problems: [String]

        @MainActor
        init(view: NSView) {
            let scale = view.window?.backingScaleFactor ?? 0
            self.scale = scale
            bounds = view.bounds

            let wantPixels = CGSize(
                width: view.bounds.width * scale,
                height: view.bounds.height * scale
            )
            var lines: [String] = [
                "window.backingScaleFactor=\(scale)",
                "view.bounds=\(fmt(view.bounds.size)) 期望像素=\(fmt(wantPixels))",
            ]
            var problems: [String] = []

            if let layer = view.layer {
                lines.append("layer " + describe(layer))
                if layer.contentsScale != scale {
                    problems.append(
                        "视图自己那层的 contentsScale=\(layer.contentsScale)，不是 \(scale)"
                    )
                }
                if let metal = layer as? CAMetalLayer {
                    let want = CGSize(
                        width: (view.bounds.width * scale).rounded(),
                        height: (view.bounds.height * scale).rounded()
                    )
                    if metal.drawableSize != want {
                        problems.append(
                            "drawableSize=\(fmt(metal.drawableSize))，"
                                + "而 bounds×scale=\(fmt(want))"
                        )
                    }
                }
                for (i, sub) in (layer.sublayers ?? []).enumerated() {
                    lines.append("  sublayer[\(i)] " + describe(sub))
                    if sub.contentsScale != scale {
                        problems.append(
                            "ghostty 子层[\(i)] 的 contentsScale=\(sub.contentsScale)，不是 \(scale)"
                        )
                    }
                    if sub.frame != view.bounds {
                        problems.append(
                            "ghostty 子层[\(i)] 的 frame=\(fmt(sub.frame))，而 bounds=\(fmt(view.bounds))"
                        )
                    }
                    if let pixels = ioSurfaceSize(sub.contents) {
                        let want = CGSize(
                            width: (sub.bounds.width * scale).rounded(),
                            height: (sub.bounds.height * scale).rounded()
                        )
                        lines.append("    IOSurface=\(fmt(pixels)) 期望=\(fmt(want))")
                        if pixels != want {
                            problems.append(
                                "ghostty 子层[\(i)] 的 IOSurface 是 \(fmt(pixels))，"
                                    + "而它占的地方要 \(fmt(want)) 像素"
                            )
                        }
                    }
                }
            }

            var ancestor = view.superview
            var depth = 0
            while let current = ancestor, depth < 12 {
                if let layer = current.layer {
                    let note = "祖先[\(depth)] \(type(of: current)) " + describe(layer)
                    lines.append(note)
                    if layer.shouldRasterize, layer.rasterizationScale != scale {
                        problems.append(
                            "祖先 \(type(of: current)) 开了 shouldRasterize，"
                                + "rasterizationScale=\(layer.rasterizationScale)，不是 \(scale)"
                        )
                    }
                    if layer.contentsScale != scale {
                        problems.append(
                            "祖先 \(type(of: current)) 的 contentsScale=\(layer.contentsScale)，"
                                + "不是 \(scale)"
                        )
                    }
                }
                let origin = current.convert(CGPoint.zero, to: nil)
                if (origin.x * scale).truncatingRemainder(dividingBy: 1) != 0
                    || (origin.y * scale).truncatingRemainder(dividingBy: 1) != 0
                {
                    problems.append(
                        "祖先 \(type(of: current)) 的原点 \(fmt(origin)) 落在半个像素上"
                    )
                }
                ancestor = current.superview
                depth += 1
            }

            self.lines = lines
            self.problems = problems
        }

        var description: String { lines.joined(separator: "\n") }
    }

    private static func describe(_ layer: CALayer) -> String {
        var parts = [
            "\(type(of: layer))",
            "frame=\(fmt(layer.frame))",
            "opacity=\(layer.opacity)",
            "isOpaque=\(layer.isOpaque)",
            "contentsScale=\(layer.contentsScale)",
            "gravity=\(layer.contentsGravity.rawValue)",
            "minFilter=\(layer.minificationFilter.rawValue)",
            "magFilter=\(layer.magnificationFilter.rawValue)",
        ]
        if layer.shouldRasterize {
            parts.append("shouldRasterize=true rasterizationScale=\(layer.rasterizationScale)")
        }
        if let metal = layer as? CAMetalLayer {
            parts.append("drawableSize=\(fmt(metal.drawableSize))")
        }
        if layer.contents != nil {
            parts.append("contents=\(ioSurfaceSize(layer.contents).map { "IOSurface \(fmt($0))" } ?? "有")")
        }
        return parts.joined(separator: " ")
    }

    private static func ioSurfaceSize(_ contents: Any?) -> CGSize? {
        guard let contents else { return nil }
        let object = contents as AnyObject
        guard CFGetTypeID(object) == IOSurfaceGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast
        let surface = object as! IOSurfaceRef
        return CGSize(
            width: IOSurfaceGetWidth(surface),
            height: IOSurfaceGetHeight(surface)
        )
    }

    private static func fmt(_ size: CGSize) -> String {
        "\(trim(size.width))x\(trim(size.height))"
    }

    private static func fmt(_ point: CGPoint) -> String {
        "(\(trim(point.x)),\(trim(point.y)))"
    }

    private static func fmt(_ rect: CGRect) -> String {
        "\(fmt(rect.origin))+\(fmt(rect.size))"
    }

    private static func trim(_ value: CGFloat) -> String {
        value == value.rounded() ? "\(Int(value))" : String(format: "%.3f", value)
    }


    @MainActor
    private static func spawn(
        _ binary: String, root: URL, id: String
    ) -> ProbeSupport.SessionHost? {
        let ready = root.appendingPathComponent("ready-\(id)").path
        let script = "printf 'SCALE \(id)\\n'; : > '\(ready)'; exec /bin/sh -i"
        return ProbeSupport.spawnSession(
            binary: binary, root: root, id: id,
            cols: 80, rows: 24, script: script, ready: ready
        )
    }


    @MainActor
    private static func findTerminal(of state: TerminalViewState, in window: NSWindow) -> NSView? {
        guard let root = window.contentView else { return nil }
        return search(root, state)
    }

    @MainActor
    private static func search(_ view: NSView, _ state: TerminalViewState) -> NSView? {
        if let terminal = view as? TerminalView, terminal.delegate === state { return terminal }
        for sub in view.subviews {
            if let hit = search(sub, state) { return hit }
        }
        return nil
    }
}

@MainActor
private final class Selection: ObservableObject {
    @Published var current: String
    init(_ current: String) { self.current = current }
}

private struct Deck: View {
    @ObservedObject var selection: Selection
    let panes: [String: TerminalPane]

    var body: some View {
        ZStack {
            ForEach(panes.keys.sorted(), id: \.self) { id in
                let isActive = id == selection.current
                if let pane = panes[id] {
                    TerminalPaneView(pane: pane, isVisible: isActive, isFocused: isActive)
                        .opacity(isActive ? 1 : 0)
                        .allowsHitTesting(isActive)
                        .zIndex(isActive ? 1 : 0)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

///
private struct SplitHarness: View {
    @ObservedObject var selection: Selection
    let panes: [String: TerminalPane]

    var body: some View {
        HSplitView {
            Color.gray.opacity(0.2)
                .frame(minWidth: 220, idealWidth: 250, maxWidth: 420)
            ZStack(alignment: .top) {
                Deck(selection: selection, panes: panes)
                    .padding(.top, AppTheme.topBarHeight + 1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
