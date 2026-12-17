import AppKit
import TexoCore
import SwiftUI

///
///
///
/// ```sh
/// TEXO_HOME=/tmp/texo-wsswitch TEXO_SMOKE=wsswitch app/.build/debug/Context
/// ```
///
///
enum WorkspaceSwitchSmoke {
    @MainActor
    static func runIfAsked(model: WorkspaceModel) {
        guard ProcessInfo.processInfo.environment["TEXO_SMOKE"] == "wsswitch",
              model.windows.count == 1
        else { return }
        var log: [String] = []
        var failed = 0
        var here = ""
        var parked: CGFloat = 0
        var painted: [CGFloat] = []
        var watching = false

        func check(_ ok: Bool, _ what: String, _ saw: String) {
            log.append((ok ? "  ✓ " : "  ✗ ") + what + " —— " + saw)
            if !ok { failed += 1 }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            guard let window = model.windows.first, let scroll = sidebar(model: model, of: window) else {
                log.append("  ✗ 找不到侧栏那只 NSScrollView")
                failed += 1
                return
            }
            log.append("这扇窗在「\(name(model, window))」")
            let bottom = max(
                0, (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height
            )
            scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
            scroll.reflectScrolledClipView(scroll.contentView)
            check(offset(model: model, of: window) > 100, "先把侧栏滚下去", "偏移 \(Int(offset(model: model, of: window)))")
            here = model.workspaceID(of: window)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            guard let window = model.windows.first else { return }
            parked = offset(model: model, of: window)
            let target = model.workspaces.list
                .map(\.id)
                .filter { $0 != here && folders(model, $0) > 0 }
                .min { folders(model, $0) < folders(model, $1) }
            guard let target else {
                log.append("  ✗ 没有第二个有东西的工作区，这台机器上验不了")
                failed += 1
                return
            }
            log.append("离开「\(name(model, window))」时停在 \(Int(parked))，切到「\(model.workspaces[target]?.name ?? "?")」")
            model.switchTo(workspace: target, in: window)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
            guard let window = model.windows.first else { return }
            let rows = model.rows(in: window).count
            check(rows > 1, "切过去那一摊本身是有东西的", "\(rows) 行")
            check(
                offset(model: model, of: window) < 1, "第一次切过去从头画起，不接着上一摊的滚动位置",
                "偏移 \(Int(offset(model: model, of: window)))"
            )
            let observer = CFRunLoopObserverCreateWithHandler(
                nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 1_000_000
            ) { _, _ in
                MainActor.assumeIsolated {
                    guard watching, let window = model.windows.first else { return }
                    let y = offset(model: model, of: window)
                    if painted.last != y { painted.append(y) }
                }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            log.append("切回「\(model.workspaces[here]?.name ?? "?")」")
            watching = true
            model.switchTo(workspace: here, in: window)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.6) {
            watching = false
            if let window = model.windows.first {
                let back = offset(model: model, of: window)
                check(
                    abs(back - parked) < 4, "切回来还停在上次那个位置",
                    "离开时 \(Int(parked))，回来 \(Int(back))"
                )
                check(
                    (painted.first.map { abs($0 - parked) < 4 }) ?? false,
                    "回到位置只花一帧，中间没有一帧落在别处",
                    "逐帧偏移 \(painted.prefix(4).map { Int($0) })"
                )
            }
            log.append(failed == 0 ? "全过" : "\(failed) 条没过")
            FileHandle.standardError.write(Data((log.joined(separator: "\n") + "\n").utf8))
            exit(failed == 0 ? 0 : 1)
        }
    }

    @MainActor
    private static func sidebar(model: WorkspaceModel, of window: WindowState) -> NSScrollView? {
        guard let root = model.windowCoordinator.host(for: window).window?.contentView else { return nil }
        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let scroll = view as? NSScrollView { found.append(scroll) }
            view.subviews.forEach(walk)
        }
        walk(root)
        return found
            .filter { $0.frame.width > 120 && $0.contentSize.height > 100 }
            .min { $0.convert($0.bounds.origin, to: root).x < $1.convert($1.bounds.origin, to: root).x }
    }

    @MainActor
    private static func offset(model: WorkspaceModel, of window: WindowState) -> CGFloat {
        sidebar(model: model, of: window)?.contentView.bounds.origin.y ?? -1
    }

    @MainActor
    private static func folders(_ model: WorkspaceModel, _ workspace: String) -> Int {
        model.workspaces[workspace]?.layout.folders.count ?? 0
    }

    @MainActor
    private static func name(_ model: WorkspaceModel, _ window: WindowState) -> String {
        model.workspaces[model.workspaceID(of: window)]?.name ?? "?"
    }
}
