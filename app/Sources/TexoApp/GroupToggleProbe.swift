import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=grouptoggle app/.build/debug/Context
/// ```
///
///
///
enum GroupToggleProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ pass: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            let tail = detail()
            print(pass ? "✓ \(what)" : "✗ \(what) —— \(tail)")
            ok = ok && pass
        }

        let home = ProbeSupport.claimProbeRoot("grouptoggle")
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        let window = model.activeWindow
        window.workspaceID = model.workspaces.currentID
        defer { model.omnibar.dismiss(); model.stop() }
        var layout = SidebarLayout()
        let first = layout.addFolder(name: "甲")
        _ = layout.addFolder(name: "乙")
        model.layout = layout
        model.setStatus(.todo, for: first, in: window)

        let width: CGFloat = 260
        let height: CGFloat = 400
        let hosting = NSHostingView(
            rootView: SidebarList(model: model, window: window)
                .environment(\.windowState, window).frame(width: width, height: height)
        )
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let offscreen = ProbeSupport.OffscreenWindow(
            contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false
        )
        offscreen.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        offscreen.contentView = hosting
        offscreen.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.5)
        defer { offscreen.orderOut(nil) }

        let rows = ContextMenuIsland.registered.allObjects
            .filter { !$0.catchAll && $0.window === offscreen }
            .sorted { a, b in a.convert(NSPoint.zero, to: nil).y > b.convert(NSPoint.zero, to: nil).y }
        check(rows.count == 2, "两行各有一个岛", "有 \(rows.count) 个")
        guard rows.count == 2 else { return false }
        func center(_ view: NSView) -> NSPoint {
            view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        }

        func mouse(_ kind: NSEvent.EventType, at point: NSPoint) {
            guard let event = NSEvent.mouseEvent(
                with: kind, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: offscreen.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ) else { return }
            ContextMenuIsland.currentEvent = { event }
            offscreen.sendEvent(event)
            ContextMenuIsland.currentEvent = { NSApp.currentEvent }
        }

        func collapsed() -> Bool { model.layout.folder(first)?.collapsed ?? false }

        func order(of id: String) -> [String] {
            model.layout.folders
                .filter { $0.parent == nil }
                .sorted { ($0.order < $1.order) || ($0.order == $1.order && $0.id < $1.id) }
                .map(\.id)
        }

        @discardableResult
        func click(_ between: (() -> Void)? = nil, gap: TimeInterval = 0.05) -> Bool {
            let before = collapsed()
            mouse(.leftMouseDown, at: center(rows[0]))
            if let between { between() } else { ProbeSupport.settle(gap) }
            mouse(.leftMouseUp, at: center(rows[0]))
            ProbeSupport.settle(0.05)
            return collapsed() != before
        }

        @discardableResult
        func clickFixed(_ between: () -> Void) -> Bool {
            let before = collapsed()
            let point = center(rows[0])
            mouse(.leftMouseDown, at: point)
            between()
            mouse(.leftMouseUp, at: point)
            ProbeSupport.settle(0.05)
            return collapsed() != before
        }


        var misses = 0
        for _ in 0..<40 { if !click() { misses += 1 } }
        check(misses == 0, "基线：干净的 40 下一下不丢", "丢了 \(misses) 下")


        misses = 0
        for _ in 0..<20 {
            if !click({
                model.flash("探针压力")
                ProbeSupport.settle(0.05)
            }) { misses += 1 }
        }
        check(misses == 0, "按下中 publish 不丢点击", "丢了 \(misses)/20 下")


        misses = 0
        var renamed = 0
        for index in 0..<20 {
            if !click({
                renamed += 1
                model.rename(folder: first, to: renamed % 2 == 0 ? "甲" : "甲改\(index)")
                ProbeSupport.settle(0.05)
            }) { misses += 1 }
        }
        check(misses == 0, "按下中改本行不丢点击", "丢了 \(misses)/20 下")


        misses = 0
        for _ in 0..<20 {
            let point = center(rows[0])
            let before = collapsed()
            mouse(.leftMouseDown, at: point)
            ProbeSupport.settle(0.05)
            mouse(.leftMouseDragged, at: NSPoint(x: point.x + 2, y: point.y + 1))
            mouse(.leftMouseUp, at: NSPoint(x: point.x + 2, y: point.y + 1))
            ProbeSupport.settle(0.05)
            if collapsed() == before { misses += 1 }
        }
        check(misses == 0, "按下中微移两像素不丢点击", "丢了 \(misses)/20 下")


        misses = 0
        for _ in 0..<10 {
            let landed = click(gap: 0.01)
            if !landed { misses += 1; continue }
            if !click(gap: 0.01) { misses += 1 }
        }
        check(misses == 0, "快速连点不丢点击", "丢了 \(misses)/20 下")


        misses = 0
        for index in 0..<20 {
            if !clickFixed({
                var fresh = model.layout
                _ = fresh.addFolder(name: "插队\(index)", id: "shuffle-\(index)")
                fresh.move("shuffle-\(index)", kind: .folder, to: nil, index: 0, sessions: [])
                model.layout = fresh
                ProbeSupport.settle(0.05)
            }) { misses += 1 }
        }
        check(misses == 0, "按下中上方插行不丢点击", "丢了 \(misses)/20 下")


        misses = 0
        var removedAny = false
        for _ in 0..<20 {
            if !clickFixed({
                var fresh = model.layout
                if let other = fresh.folders.first(where: { $0.id != first })?.id {
                    _ = fresh.removeFolder(other)
                    model.layout = fresh
                    removedAny = true
                }
                ProbeSupport.settle(0.05)
            }) { misses += 1 }
        }
        check(misses == 0, "按下中删行不丢点击", removedAny ? "丢了 \(misses) 下" : "没有可删的行，本组空跑")


        for hold in stride(from: 0.30, through: 0.90, by: 0.05) {
            var landed = 0
            let rounds = 3
            for _ in 0..<rounds {
                if clickFixed({ ProbeSupport.settle(hold) }) { landed += 1 }
            }
            print("HOLD \(String(format: "%.2f", hold))s → \(landed)/\(rounds)")
            check(landed == rounds, "按住 \(String(format: "%.2f", hold)) 秒松手正好动一下", "\(landed)/\(rounds)")
        }


        misses = 0
        var glyphWorked = 0
        for _ in 0..<20 {
            let before = collapsed()
            let statusBefore = model.status(of: first, in: window)
            let glyphPoint = rows[0].convert(NSPoint(x: 51, y: rows[0].bounds.midY), to: nil)
            mouse(.leftMouseDown, at: glyphPoint)
            ProbeSupport.settle(0.05)
            mouse(.leftMouseUp, at: glyphPoint)
            ProbeSupport.settle(0.05)
            if model.status(of: first, in: window) != statusBefore { glyphWorked += 1 }
            if collapsed() != before { misses += 1 }
        }
        check(misses == 0, "点状态点不当点整行", "当成整行了 \(misses)/20 次")
        check(glyphWorked > 0, "状态点本身还点得动", "\(glyphWorked)/20 次推了状态")

        if ProcessInfo.processInfo.environment["TEXO_PROBE_GROUP_DRAG"] == "1" {
            var dragged = 0
            for _ in 0..<5 {
                let from = center(rows[0])
                let to = center(rows[1])
                let before = order(of: first)
                mouse(.leftMouseDown, at: from)
                ProbeSupport.settle(0.05)
                var step = from
                for _ in 0..<8 {
                    step = NSPoint(x: step.x + (to.x - from.x) / 8, y: step.y + (to.y - from.y) / 8)
                    mouse(.leftMouseDragged, at: step)
                    ProbeSupport.settle(0.01)
                }
                mouse(.leftMouseUp, at: step)
                ProbeSupport.settle(0.1)
                if order(of: first) != before { dragged += 1 }
            }
            check(dragged > 0, "真拖拽能换序", "\(dragged)/5 次生效")
        }

        print(misses == 0 && ok ? "grouptoggle 全绿" : "grouptoggle 有失败项")
        return ok
    }
}
