import AppKit
import TexoCore
import Foundation

///
/// ```sh
/// ```
///
@MainActor
enum ProgressBarProbe {
    static func run() -> Bool {
        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let cases: [(title: String, state: String, progress: [String: Any]?)] = [
            ("cargo build --release", "busy", ["state": "normal", "percent": 42]),
            ("swift build -c release", "busy", ["state": "normal", "percent": 90]),
            ("npm install", "busy", ["state": "indeterminate"]),
            ("pytest -x", "busy", ["state": "error", "percent": 63]),
            ("rsync 备份", "busy", ["state": "paused", "percent": 30]),
            ("zsh", "idle", nil),
        ]
        var sessions: [Session] = []
        for (i, item) in cases.enumerated() {
            var object: [String: Any] = [
                "id": String(format: "pb%04d", i), "title": item.title, "renamed": true,
                "created_at": 1_000 - i, "kind": "terminal", "command": ["/bin/zsh"],
                "cwd": NSHomeDirectory(), "state": item.state,
                "liveness": "hosted", "socket": home.appendingPathComponent("run/s-\(i).sock").path, "pid": 1,
            ]
            if let progress = item.progress { object["progress"] = progress }
            guard let data = try? JSONSerialization.data(
                withJSONObject: ["seq": 1, "res": "session", "session": object]
            ), let line = String(data: data, encoding: .utf8),
               case let .response(_, .session(session))? = try? BrokerDecoder.decode(line: line)
            else {
                print("✗ 第 \(i) 条造出来的会话解不开")
                return false
            }
            print("  \(item.title)：\(session.progress?.summary ?? "无进度")")
            sessions.append(session)
        }

        let model = WorkspaceModel()
        let rows = Tree.rows(Tree.build(layout: model.layout, sessions: sessions, externals: []))
        let width: CGFloat = 260
        defer { model.stop() }
        final class Canvas: NSView {
            override var isFlipped: Bool { true }
            override func draw(_ dirtyRect: NSRect) {
                SidebarInk.sidebar.setFill()
                dirtyRect.fill()
            }
        }

        func shoot(_ appearance: NSAppearance.Name, to path: String) -> Bool {
            let height = SidebarNativeMetrics.row
            let canvas = Canvas(frame: NSRect(x: 0, y: 0, width: width, height: CGFloat(rows.count) * height + 20))
            for (index, row) in rows.enumerated() {
                let view = SidebarNativeRowView(frame: NSRect(x: 0, y: 10 + CGFloat(index) * height,
                                                              width: width, height: height))
                canvas.addSubview(view)
                view.configure(.row(model.rowSnapshot(row, in: model.activeWindow)), extras: .init())
            }
            let window = NSWindow(
                contentRect: canvas.frame.offsetBy(dx: -10_000, dy: -10_000),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.appearance = NSAppearance(named: appearance)
            window.contentView = canvas
            window.orderFront(nil)
            defer { window.orderOut(nil) }
            canvas.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.5))
            canvas.layoutSubtreeIfNeeded()

            let scale = 2
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(canvas.bounds.width) * scale,
                pixelsHigh: Int(canvas.bounds.height) * scale, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ) else { return false }
            rep.size = canvas.bounds.size
            NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
                canvas.cacheDisplay(in: canvas.bounds, to: rep)
            }
            guard let data = rep.representation(using: .png, properties: [:]) else { return false }
            do { try data.write(to: URL(fileURLWithPath: path)) } catch { return false }
            print("✓ 进度条画在 \(path)")
            return true
        }

        let base = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-progress"
        return shoot(.darkAqua, to: base + "-dark.png") && shoot(.aqua, to: base + "-light.png")
    }
}
