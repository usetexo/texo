import AppKit
import Foundation
import GhosttyTerminal
import IOSurface

///
///
///
struct SurfaceGeometry: Equatable {
    let wantPixels: CGSize
    let surfacePixels: CGSize?
    let scale: CGFloat
    let contentsScale: CGFloat
    let gravity: String
    let grid: String

    var problems: [String] {
        var out: [String] = []
        if contentsScale != scale {
            out.append("contentsScale=\(contentsScale) 不是 \(scale)")
        }
        if let pixels = surfacePixels, pixels != wantPixels {
            out.append("IOSurface=\(fmt(pixels)) 而这块地方要 \(fmt(wantPixels))")
        }
        if gravity != CALayerContentsGravity.topLeft.rawValue {
            out.append("gravity=\(gravity) 不是 topLeft")
        }
        return out
    }

    var line: String {
        let head = problems.isEmpty ? "✓" : "✗"
        var parts = [
            "geometry \(head)",
            "want=\(fmt(wantPixels))",
            "surface=\(surfacePixels.map(fmt) ?? "无")",
            "scale=\(scale)/\(contentsScale)",
            "gravity=\(gravity)",
            grid,
        ]
        if !problems.isEmpty { parts.append("—— " + problems.joined(separator: "；")) }
        return parts.joined(separator: " ")
    }

    @MainActor
    init?(view: NSView, grid: String) {
        guard let window = view.window, let layer = view.layer else { return nil }
        guard view.bounds.width > 0, view.bounds.height > 0 else { return nil }
        scale = window.backingScaleFactor
        wantPixels = CGSize(
            width: (view.bounds.width * scale).rounded(),
            height: (view.bounds.height * scale).rounded()
        )
        surfacePixels = Self.ioSurfaceSize(layer.contents)
        contentsScale = layer.contentsScale
        gravity = layer.contentsGravity.rawValue
        self.grid = grid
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
}

private func fmt(_ size: CGSize) -> String {
    func trim(_ v: CGFloat) -> String {
        v == v.rounded() ? "\(Int(v))" : String(format: "%.2f", v)
    }
    return "\(trim(size.width))x\(trim(size.height))"
}

///
///
@MainActor
final class SurfaceGeometryWatch {
    ///
    private var generation = 0
    private var running = false
    private var last: SurfaceGeometry?
    private var lastWrite = Date.distantPast
    private let read: () -> (view: NSView, grid: String)?

    init(read: @escaping () -> (view: NSView, grid: String)?) {
        self.read = read
    }

    var isEnabled: Bool {
        ProcessInfo.processInfo.environment["TEXO_TERMINAL_DEBUG"] == "1"
    }

    func start() {
        guard isEnabled, !running else { return }
        running = true
        generation += 1
        schedule(generation)
    }

    func stop() {
        running = false
        generation += 1
        last = nil
    }

    private func schedule(_ mine: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, mine == generation, running else { return }
            sample()
            schedule(mine)
        }
    }

    private func sample() {
        guard let source = read(),
              let now = SurfaceGeometry(view: source.view, grid: source.grid)
        else { return }
        let changed = now != last
        let heartbeat = Date().timeIntervalSince(lastWrite) > 60
        guard changed || heartbeat else { return }
        last = now
        lastWrite = Date()
        TerminalDebugLog.sink("[texo] " + now.line + (changed ? "" : " (心跳)"))
    }

}
