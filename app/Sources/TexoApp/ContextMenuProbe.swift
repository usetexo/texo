import AppKit
import TexoCore
import Foundation
import SwiftUI
import os

///
/// ```sh
/// TEXO_PROBE=ctxmenu app/.build/debug/Context
/// ```
///
/// Native rows and the footer supply menus through AppKit. Only the uncovered
/// list area uses a catch-all island. Record both paths before modal tracking.
enum ContextMenuProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ pass: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            let tail = detail()
            print(pass ? "✓ \(what)" : "✗ \(what)" + (tail.isEmpty ? "" : " —— \(tail)"))
            if !pass { ok = false }
        }

        // Render all fallback initials even on machines with the vendor apps installed.
        for agent in MenuIcon.Agent.allCases where agent != .ctxAgent {
            guard let letters = AgentMonogram.letters(agent),
                  let ctx = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8,
                                      bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let pixels = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return false }
            ctx.translateBy(x: 0, y: 32)
            ctx.scaleBy(x: 2, y: -2)
            let rect = CGRect(x: 0, y: 0, width: 16, height: 16)
            for filled in [false, true] {
                ctx.clear(rect)
                AgentMonogram.draw(letters, filled: filled, in: rect, context: ctx)
                func ink(_ columns: Range<Int>) -> Bool {
                    for y in 6..<26 {
                        for x in columns where pixels[y * 128 + x * 4 + 3] > 128 { return true }
                    }
                    return false
                }
                check(ink(4..<16) && ink(16..<28), "Both initials render for \(letters), filled=\(filled)")
            }
        }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        let sourceWindow = model.activeWindow
        sourceWindow.workspaceID = model.workspaces.currentID
        defer { model.omnibar.dismiss(); model.stop() }
        var layout = SidebarLayout()
        let first = layout.addFolder(name: "甲")
        let second = layout.addFolder(name: "乙")
        model.layout = layout

        let width: CGFloat = 260
        let height: CGFloat = 400
        let hosting = NSHostingView(
            rootView: SidebarList(model: model, window: sourceWindow)
                .environment(\.windowState, sourceWindow).frame(width: width, height: height)
        )
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = ProbeSupport.OffscreenWindow(
            contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.5)
        defer { window.orderOut(nil) }

        var popped: [NSMenu] = []
        let original = ContextMenuIsland.present
        ContextMenuIsland.present = { menu, _, _ in popped.append(menu) }
        defer { ContextMenuIsland.present = original }

        guard let list = SidebarScrollCostProbe.descendants(hosting)
            .compactMap({ ($0 as? NSTableView)?.delegate as? SidebarNativeListCoordinator }).first,
              let provider = list.menuProvider else { return false }
        let rows = list.items.indices.compactMap { index -> SidebarNativeRowView? in
            guard case let .row(snapshot) = list.items[index], case .folder = snapshot.row.node else { return nil }
            return list.table.view(atColumn: 0, row: index, makeIfNecessary: false) as? SidebarNativeRowView
        }
        let islands = ContextMenuIsland.registered.allObjects.filter { $0.window === window && $0.catchAll }
        check(rows.map(\.rowID) == ["f:" + first, "f:" + second], "Both groups own their native row menus")
        check(islands.count == 1, "列表上有兜底那个岛")
        guard rows.count == 2, let island = islands.first else { return false }
        var requests: [String] = []
        list.menuProvider = { item in
            requests.append(item.id)
            if let menu = provider(item) { popped.append(menu) }
            return nil // Stop AppKit before it enters its menu tracking loop.
        }
        defer { list.menuProvider = provider }

        func center(_ view: NSView) -> NSPoint {
            view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        }
        func click(_ kind: NSEvent.EventType, at point: NSPoint, modifiers: NSEvent.ModifierFlags = []) {
            guard let event = NSEvent.mouseEvent(
                with: kind, location: point, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ) else { return }
            ContextMenuIsland.currentEvent = { event }
            window.sendEvent(event)
            ContextMenuIsland.currentEvent = { NSApp.currentEvent }
            ProbeSupport.settle(0.05)
        }
        func titles(_ menu: NSMenu) -> [String] { menu.items.map(\.title) }
        func settled(_ menu: NSMenu) -> NSMenu {
            menu.update()
            ProbeSupport.settle(0.1)
            return menu
        }


        click(.rightMouseDown, at: center(rows[0]))
        check(requests == [rows[0].rowID] && popped.count == 1, "右键一行，弹了一份菜单", "弹了 \(popped.count) 份")
        guard let rowMenu = popped.last.map(settled) else { return false }
        check(titles(rowMenu).contains(L10n.tr("Rename")), "弹的是这一行（分组）的菜单", "\(titles(rowMenu))")
        check(
            !titles(rowMenu).contains("安装 Agent 状态上报…") && !titles(rowMenu).contains(L10n.tr("Open Project…")), "不是兜底那份",
            "\(titles(rowMenu))"
        )
        check(rowMenu.items.contains { $0.isSectionHeader }, "菜单用段标题分组", "\(titles(rowMenu))")
        check(!rowMenu.items.contains { $0.isSeparatorItem }, "段之间不插分隔线", "\(titles(rowMenu))")
        check(
            rowMenu.items.contains { $0.title == L10n.tr("Status") && $0.submenu != nil },
            "状态收进子菜单（色点留在里面）", "\(titles(rowMenu))"
        )
        check(
            rowMenu.items.contains { $0.title == L10n.tr("Priority") && $0.submenu != nil },
            "优先级收进子菜单", "\(titles(rowMenu))"
        )
        let holder = rowMenu.items.first { $0.title == L10n.tr("Move to…") }
        check(holder?.submenu != nil, "里面有「移到…」子菜单", "\(titles(rowMenu))")
        if let sub = holder?.submenu.map(settled) {
            check(!sub.items.isEmpty, "子菜单展开有东西", "\(titles(sub))")
        }


        //
        check(rowMenu is SnapshotMenu, "弹出去的是快照，不是 NSHostingMenu 本体", NSStringFromClass(type(of: rowMenu)))
        let before = rowMenu.items.map(ObjectIdentifier.init)
        let subBefore = holder?.submenu.map(ObjectIdentifier.init)
        let sourceMenu = (rowMenu as? SnapshotMenu)?.source
        let sourceHolder = sourceMenu?.items.first { $0.title == L10n.tr("Move to…") }
        let snapshotTouches = OSAllocatedUnfairLock(initialState: 0)
        let sourceTouches = OSAllocatedUnfairLock(initialState: 0)
        let watchSnapshot = holder?.observe(\.submenu, options: [.old, .new]) { _, _ in snapshotTouches.withLock { $0 += 1 } }
        let watchSource = sourceHolder?.observe(\.submenu, options: [.old, .new]) { _, _ in sourceTouches.withLock { $0 += 1 } }
        model.flash("探针")                       // A regular publish event
        model.rename(folder: second, to: "乙二")  // The layout changes, redrawing the row and renaming the potential drop target.
        ProbeSupport.settle(0.3)
        _ = settled(rowMenu)
        watchSnapshot?.invalidate()
        watchSource?.invalidate()
        let snapshotTouched = snapshotTouches.withLock { $0 }
        let sourceTouched = sourceTouches.withLock { $0 }
        check(
            rowMenu.items.map(ObjectIdentifier.init) == before,
            "publish 之后顶层的项还是同一批对象", "\(titles(rowMenu))"
        )
        check(
            holder?.submenu.map(ObjectIdentifier.init) == subBefore,
            "带子菜单的那一项还挂着同一只子菜单"
        )
        check(snapshotTouched == 0, "publish 期间快照那一项的 submenu 一次都没被碰", "碰了 \(snapshotTouched) 次")
        let sourceClass = sourceMenu.map { NSStringFromClass(type(of: $0)) } ?? "nil"
        check(
            sourceHolder?.submenu != nil && !sourceClass.contains("NSHostingMenu"),
            "源头是手写的 NSMenu（不是 NSHostingMenu），没有 SwiftUI 的观察者",
            sourceClass
        )
        check(
            sourceTouched == 0,
            "publish 期间源头那份的 submenu 一次都没被碰", "碰了 \(sourceTouched) 次"
        )


        let collapsedBefore = model.layout.folder(first)?.collapsed ?? false
        click(.leftMouseDown, at: center(rows[0]))
        click(.leftMouseUp, at: center(rows[0]))
        check(popped.count == 1, "左键没有弹菜单", "弹了 \(popped.count) 份")
        check(
            (model.layout.folder(first)?.collapsed ?? false) != collapsedBefore,
            "左键穿过岛落到了行上（分组点一下就折叠）"
        )


        // Exercise hit testing and AppKit's menu(for:) entry point directly.
        // Sending a real control click can enter a native menu tracking loop,
        // including from an offscreen window, and would interrupt the user.
        var built = 0
        let recorder = list.menuProvider
        list.menuProvider = { item in built += 1; return provider(item) }
        if let event = NSEvent.mouseEvent(with: .leftMouseDown, location: center(rows[1]),
            modifierFlags: .control, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
            guard let parent = hosting.superview else { return false }
            ContextMenuIsland.currentEvent = { event }
            let hit = hosting.hitTest(parent.convert(event.locationInWindow, from: nil))
            let supplied = hit?.menu(for: event)
            ContextMenuIsland.currentEvent = { NSApp.currentEvent }
            check(hit === rows[1] && supplied?.items.contains(where: { $0.title == L10n.tr("Rename") }) == true && built == 1,
                  "⌃点击命中该行并经 menu(for:) 提供菜单", "问了 \(built) 次")
        } else { check(false, "造得出 ⌃点击事件") }
        check(popped.count == 1, "而且没有再从右键那条路多弹一份", "弹了 \(popped.count) 份")
        list.menuProvider = recorder


        let lowest = rows.map { $0.convert($0.bounds, to: nil).minY }.min() ?? 0
        let blank = NSPoint(x: width / 2, y: max(lowest - 60, 4))
        click(.rightMouseDown, at: blank)
        check(popped.count == 2 && requests == [rows[0].rowID, "sidebar-footer"], "右键空白处弹菜单", "弹了 \(popped.count) 份")
        if let menu = popped.last.map(settled) {
            check(titles(menu).contains(L10n.tr("New…")), "空白处弹的是新建那份", "\(titles(menu))")
            check(!titles(menu).contains("安装 Agent 状态上报…"), "不再包含全局 hook 安装入口")
            check(!titles(menu).contains(L10n.tr("Rename")), "而不是哪一行的", "\(titles(menu))")
        }

        // Above the scroll view the island itself must supply the same creation menu.
        let gap = island.convert(NSPoint(x: island.bounds.midX, y: island.bounds.maxY - SidebarListAreaView.topGap / 2), to: nil)
        click(.rightMouseDown, at: gap)
        check(popped.count == 3 && requests.count == 2 && titles(popped[2]) == titles(popped[1]),
              "Uncovered list space opens the creation menu exactly once")
        guard popped.count == 3 else { return false }
        for menu in popped {
            check(titles(menu).contains(L10n.tr("New Dispatch Task…")) == BuildEdition.current.showsTasksAndApprovals,
                  "Dispatch action matches the edition")
        }


        if let renameIndex = rowMenu.items.firstIndex(where: { $0.title == L10n.tr("Rename") }) {
            rowMenu.performActionForItem(at: renameIndex)
            ProbeSupport.settle(0.1)
            check(model.renaming == first, "从快照上点「重命名」，落到了模型上", "renaming = \(String(describing: model.renaming))")
            model.renaming = nil
            ProbeSupport.settle(0.3)
        } else {
            check(false, "菜单里有「重命名」", "\(titles(rowMenu))")
        }

        model.workspaces.setCwd("/tmp/menu-source", for: model.workspaceID(of: sourceWindow))
        let otherID = model.workspaces.add(name: "另一个工作区")
        model.workspaces.setCwd("/tmp/menu-other", for: otherID)
        let otherWindow = WindowState(workspaceID: otherID)
        model.register(otherWindow)
        model.activate(otherWindow)
        for (menu, folder) in [(rowMenu, Optional(first)), (popped[1], nil), (popped[2], nil)] {
            if let index = menu.items.firstIndex(where: { $0.title == L10n.tr("New…") }) {
                menu.performActionForItem(at: index)
                ProbeSupport.settle(0.3)
                check(model.omnibar.current != nil
                    && model.omnibar.current?.folder == folder
                    && model.omnibar.current?.directory == "/tmp/menu-source",
                      "\(folder == nil ? "空白处" : "分组")右键新建保留来源窗口和落点",
                      "folder=\(String(describing: model.omnibar.current?.folder)), cwd=\(model.omnibar.current?.directory ?? "nil"), panel=\(model.omnibar.window != nil)")
                model.omnibar.dismiss()
            } else { check(false, "右键菜单保留新建入口") }
        }
        model.unregister(otherWindow)
        model.activate(sourceWindow)
        return ok
    }
}
