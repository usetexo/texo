import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=attnplace .build-app/Texo.app/Contents/MacOS/TexoApp
/// ```
///
enum AttentionPlacementProbe {
    @MainActor
    static func run() -> Bool {
        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        model.workspaces = Workspaces(list: [Workspace(id: "probe-a", name: "默认")])
        let fixtures: [(String, String, String)] = [
            ("wwwwww", "整理今天的新闻", "waiting"),
            ("iiiiii", "修登录页", "idle"),
            ("bbbbbb", "跑一遍全部检查", "busy"),
            ("dddddd", "写周报", "idle"),
        ]
        let sessions = fixtures.compactMap { id, title, state in
            ProbeSupport.fakeSession(
                id: id, socket: "/tmp/texo-probe-not-real.sock", pid: 1, kind: .claude,
                title: title, state: state,
                why: state == "waiting" ? SessionState.reviewPendingReason : nil
            )
        }
        guard sessions.count == fixtures.count else {
            print("✗ 造得出假会话")
            return false
        }
        model.ingestForProbe(sessions)
        ProbeSupport.settle(0.5)

        let size = NSSize(width: 280, height: 640)
        var ok = true
        for placement in AttentionInboxPlacement.allCases {
            let hosting = NSHostingView(
                rootView: SidebarView(model: model, attentionPlacement: placement)
            )
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.contentView = hosting
            window.makeKeyAndOrderFront(nil)
            ProbeSupport.settle(0.6)
            hosting.layoutSubtreeIfNeeded()
            defer { window.orderOut(nil) }
            if let png = Bitmap(view: hosting)?.rep.representation(using: .png, properties: [:]) {
                let url = URL(fileURLWithPath: "/tmp/texo-attention-\(placement.rawValue).png")
                try? png.write(to: url)
                print("✓ \(placement.rawValue)：\(url.path)")
            } else {
                print("✗ 画不出 \(placement.rawValue)")
                ok = false
            }
        }
        return ok
    }
}
