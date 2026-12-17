import AppKit
import TexoCore
import Foundation
import SwiftUI
import os

enum SubmenuButtonProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ pass: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            let tail = detail()
            print(pass ? "✓ \(what)" : "✗ \(what)" + (tail.isEmpty ? "" : " —— \(tail)"))
            if !pass { ok = false }
        }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        defer { model.omnibar.dismiss(); model.stop() }
        var layout = SidebarLayout()
        let first = layout.addFolder(name: "甲")
        _ = layout.addFolder(name: "乙")
        model.layout = layout
        let window = model.activeWindow

        func touches(_ item: NSMenuItem?) -> Int {
            let touched = OSAllocatedUnfairLock(initialState: 0)
            let watch = item?.observe(\.submenu, options: [.old, .new]) { _, _ in touched.withLock { $0 += 1 } }
            model.flash("探针")
            model.rename(folder: first, to: "甲二")
            ProbeSupport.settle(0.3)
            model.flash(nil)
            ProbeSupport.settle(0.2)
            watch?.invalidate()
            return touched.withLock { $0 }
        }


        guard let folder = model.layout.folder(first) else {
            check(false, "造得出分组")
            return false
        }
        let plus = mount(
            FolderRow(bits: .empty, folder: folder, model: model, hovering: true)
                .frame(width: 260, height: RowView.rowHeight),
            width: 260, height: RowView.rowHeight
        )
        shoot(plus.hosting, to: "/tmp/texo-submenubtn-folder.png")
        click(in: plus, at: NSPoint(x: plus.hosting.bounds.maxX - 12, y: plus.hosting.bounds.midY))
        check(model.omnibar.current?.creation == .program(.ctxAgent), "分组加号直接打开统一新建浮层")
        check(model.omnibar.current?.folder == first, "新建浮层保留点击的分组落点")
        model.flash("探针")
        model.rename(folder: first, to: "甲二")
        ProbeSupport.settle(0.3)
        check(model.omnibar.current?.folder == first, "模型更新不收起浮层或丢失分组")
        model.flash(nil)
        model.omnibar.dismiss()

        let newRow = mount(NewSessionRow(model: model).frame(width: 260), width: 260, height: 36)
        click(in: newRow, at: NSPoint(x: 90, y: 18))
        check(model.omnibar.current?.creation == .program(.ctxAgent)
            && model.omnibar.current?.folder == nil, "侧栏新建直接打开浮层并落到根级")
        model.omnibar.dismiss()


        model.addTag("今天", to: first)
        let bar = mount(
            NativeControlMount(make: {
                let view = SidebarTopBarView(model: model, window: window, onlyFilterMenu: true)
                view.apply(model.topBarSnapshot(in: window))
                return view
            }) { _ in }
                .frame(width: 22, height: 26),
            width: 22, height: 26
        )
        shoot(bar.hosting, to: "/tmp/texo-submenubtn-topbar.png")
        let barMenus = popAll(in: bar)
        check(barMenus.count == 1, "点筛选弹了一份菜单", "弹了 \(barMenus.count) 份")
        if let menu = barMenus.first {
            check(menu is NativeActionHoldingMenu, "弹的是现拼的原生 NSMenu，不是 SwiftUI 菜单", NSStringFromClass(type(of: menu)))
            let titles = menu.items.map(\.title)
            let headers = menu.items.filter { $0.isSectionHeader }.map(\.title)
            check(headers == ["Sort", "Filter"], "排序和筛选分成两段，段标题是 Sort / Filter", "\(headers)")
            check(!menu.items.contains(where: { $0.isSeparatorItem }), "段与段之间不插分隔线", "\(titles)")
            let status = menu.items.first { $0.title == "只看状态" }
            let tags = menu.items.first { $0.title == "只看标签" }
            check(status?.submenu?.items.isEmpty == false, "「只看状态」子菜单有东西", "\(titles)")
            check(tags?.submenu?.items.map(\.title).contains("今天") == true,
                  "「只看标签」子菜单列出打过的标签", "\(titles)")
            let n = touches(status) + touches(tags)
            check(n == 0, "开着时 publish，两个子菜单一次都没被碰", "碰了 \(n) 次")
            if let today = tags?.submenu?.items.first(where: { $0.title == "今天" }),
               let action = today.action {
                NSApp.sendAction(action, to: today.target, from: today)
                ProbeSupport.settle(0.2)
                check(model.filter(in: window).tags.contains("今天"), "从快照上点「今天」真的筛上了",
                      "\(model.filter(in: window).tags)")
            } else {
                check(false, "「今天」那一项带动作")
            }
        }

        return ok
    }

    private struct Mounted {
        let hosting: NSView
        let window: NSWindow
    }

    @MainActor
    private static func mount<V: View>(_ view: V, width: CGFloat, height: CGFloat) -> Mounted {
        let hosting = NSHostingView(rootView: view.preferredColorScheme(.dark))
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.4)
        return Mounted(hosting: hosting, window: window)
    }

    @MainActor
    private static func click(in mounted: Mounted, at point: NSPoint) {
        let location = mounted.hosting.convert(point, to: nil)
        for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(with: kind, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: mounted.window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0) {
                mounted.window.sendEvent(event)
            }
        }
        ProbeSupport.settle(0.3)
    }

    @MainActor
    private static func popAll(in mounted: Mounted) -> [NSMenu] {
        var anchors: [NSView] = []
        func walk(_ v: NSView) {
            if v is MenuAnchorView.Flipped { anchors.append(v) }
            v.subviews.forEach(walk)
        }
        walk(mounted.hosting)

        var popped: [NSMenu] = []
        let original = MenuAnchor.present
        MenuAnchor.present = { menu, _ in popped.append(menu) }
        defer { MenuAnchor.present = original }
        for anchor in anchors {
            let point = anchor.convert(NSPoint(x: anchor.bounds.midX, y: anchor.bounds.midY), to: nil)
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(
                    with: kind, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: mounted.window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0
                ) else { continue }
                mounted.window.sendEvent(event)
                ProbeSupport.settle(0.1)
            }
        }
        for menu in popped {
            menu.update()
            menu.items.forEach { $0.submenu?.update() }
        }
        ProbeSupport.settle(0.1)
        return popped
    }

    @MainActor
    private static func shoot(_ view: NSView, to path: String) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
        print("  · \(path)（\(rep.pixelsWide)×\(rep.pixelsHigh)）")
    }
}
