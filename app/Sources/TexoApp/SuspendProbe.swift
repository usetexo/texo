import AppKit
import TexoCore
import Foundation
import SwiftUI

/// `TEXO_PROBE=suspend app/.build/debug/Context`
enum SuspendProbe {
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
        var layout = SidebarLayout()
        _ = layout.addFolder(name: "靶子")
        model.layout = layout
        guard let target = ProbeSupport.fakeSession(id: "susp01", socket: "/tmp/s1.sock", pid: 1),
              let other = ProbeSupport.fakeSession(id: "susp02", socket: "/tmp/s2.sock", pid: 2)
        else {
            print("✗ 造不出靶子会话")
            return false
        }
        model.updateForProbe(target)
        model.updateForProbe(other)

        let width: CGFloat = 260
        let height: CGFloat = 400
        let hosting = NSHostingView(
            rootView: SidebarList(model: model).frame(width: width, height: height)
        )
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.5)
        defer { window.orderOut(nil) }

        func rowIslands() -> [ContextMenuIsland] {
            ContextMenuIsland.registered.allObjects.filter { $0.window === window && !$0.catchAll }
        }
        func sessionRows() -> [ContextMenuIsland] {
            rowIslands().filter { island in
                let m = island.build()
                m.update()
                return m.items.contains { $0.title == "结束会话" }
            }
        }
        ///
        func relayout() {
            autoreleasepool {
                hosting.layoutSubtreeIfNeeded()
                ProbeSupport.settle(0.3)
            }
        }

        let rows = sessionRows()
        check(rows.count == 2, "两条会话各有一行", "有 \(rows.count) 行")
        guard rows.count == 2 else {
            print("  （岛上都是些什么：\(rowIslands().map { $0.build().items.map(\.title).first ?? "空" })）")
            return false
        }

        let rowMenu = rows[0].build()
        rowMenu.update()
        check(!rowMenu.items.contains { $0.title == "挂起" }, "tab 菜单已移除重复的挂起入口")
        guard let statusMenu = rowMenu.items.first(where: { $0.title == "状态" })?.submenu else {
            check(false, "状态子菜单存在")
            return false
        }
        statusMenu.update()
        let choices = statusMenu.items.filter { !$0.isSeparatorItem }
        check(choices.map(\.title) == ["待办", "在做", "等待中", "完成", "未设置"], "状态名称与清除入口正确")
        check(choices.prefix(4).allSatisfy { $0.image != nil }, "四种状态均带图标")
        check(choices.last?.state == .on, "未设置时选中清除入口")
        guard let waiting = statusMenu.items.firstIndex(where: { $0.title == "等待中" }) else { return false }
        statusMenu.performActionForItem(at: waiting)
        ProbeSupport.settle(0.2)
        guard let changedID = model.sessions.first(where: { model.layout.statusOf($0.id) == .waiting })?.id else {
            check(false, "选择等待中后保存状态")
            return false
        }
        check(true, "选择等待中后保存状态")
        let refreshed = rows[0].build()
        refreshed.update()
        if let submenu = refreshed.items.first(where: { $0.title == "状态" })?.submenu {
            submenu.update()
            check(submenu.items.first { $0.title == "等待中" }?.state == .on, "再次打开菜单保留选中态")
            if let clear = submenu.items.firstIndex(where: { $0.title == "未设置" }) {
                submenu.performActionForItem(at: clear)
                ProbeSupport.settle(0.2)
                check(model.layout.statusOf(changedID) == nil, "未设置可清除状态")
            } else { check(false, "清除入口存在") }
        } else { check(false, "状态菜单可重新打开") }
        let suspendedID = target.id


        func rowIDs() -> [String] {
            model.rows(in: model.activeWindow).map(\.id).filter { $0.hasPrefix("s:") }
        }
        func shot() -> Bitmap? {
            relayout()
            return Bitmap(view: hosting)
        }

        let pristine = shot()
        model.setSuspended(true, for: suspendedID)
        let before = shot()
        check(
            rowIDs().contains("s:\(suspendedID)"), "光挂起不藏：那一行还在",
            "\(rowIDs())"
        )

        model.filter.hideSuspended = true
        let hidden = shot()
        check(
            !rowIDs().contains("s:\(suspendedID)"), "「藏起挂起的」之后它不在行里了",
            "\(rowIDs())"
        )
        check(rowIDs().count == 1, "另一条没被连累", "\(rowIDs())")
        if let before, let hidden {
            check(!before.sameContent(as: hidden), "侧栏画面跟着变了，不只是清单变了")
        } else {
            check(false, "两张侧栏图都拍得出来")
        }

        model.filter.hideSuspended = false
        model.filter.onlySuspended = true
        relayout()
        check(rowIDs() == ["s:\(suspendedID)"], "「只看挂起」之后只剩它", "\(rowIDs())")

        model.filter.onlySuspended = false
        model.setSuspended(false, for: suspendedID)
        let restored = shot()
        check(rowIDs().count == 2, "都撤掉之后两行回来了", "\(rowIDs())")
        if let pristine, let restored {
            check(pristine.sameContent(as: restored), "画面也回到了什么都没标的样子")
        } else {
            check(false, "头尾两张图都拍得出来")
        }

        return ok
    }

    ///
    /// ```sh
    /// TEXO_PROBE=suspendshot app/.build/debug/Context
    /// ```
    ///
    ///
    @MainActor
    static func shot() -> Bool {
        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        let model = WorkspaceModel()
        var layout = SidebarLayout()
        _ = layout.addFolder(name: "靶子")
        let cast: [(String, String, String?)] = [
            ("data-service", "idle", nil),
            ("构建版本发布管理系统", "idle", nil),
            ("符号化重构", "waiting", "要不要跑 rm -rf build/"),
            ("dashboard-site", "idle", nil),
            ("ai-backend", "idle", nil),
        ]
        var sessions: [Session] = []
        for (i, row) in cast.enumerated() {
            guard let s = ProbeSupport.fakeSession(
                id: "shot\(i)", socket: "/tmp/shot\(i).sock", pid: UInt32(100 + i),
                title: row.0, state: row.1, why: row.2
            ) else { continue }
            sessions.append(s)
        }
        guard sessions.count == cast.count else {
            print("✗ 造不出那几条靶子会话")
            return false
        }
        layout.setSuspended(true, for: sessions[1].id)
        layout.setSuspended(true, for: sessions[2].id)
        layout.setSuspended(true, for: sessions[4].id)
        layout.setPriority(.normal, for: sessions[0].id)   // Two horizontal amber lines
        layout.setPriority(.high, for: sessions[4].id)
        model.layout = layout
        for s in sessions { model.updateForProbe(s) }

        let amber = AppTheme.priorityNormal
        let candidates: [(String, Color, Color)] = [
            ("现在这枚：琥珀 Y300（＝优先级「中」，同一个常量）", amber, AppTheme.sidebar),
            ("中性灰（第一版方块，被问「是不是该用黄色」）", AppTheme.mutedText, AppTheme.sidebar),
            ("粉笔黄（＝身份那族的亮度和饱和度，被否：不好看）",
             Color(red: 0.902, green: 0.839, blue: 0.616), AppTheme.sidebar),
            ("暗一档的芥末黄（被否：像禁用掉的琥珀）",
             Color(red: 0.72, green: 0.52, blue: 0.05), AppTheme.text),
        ]

        let width: CGFloat = 250
        let rowsPerBlock = sessions.count + 1
        let blockHeight = RowView.rowHeight * CGFloat(rowsPerBlock)
        let height = blockHeight * CGFloat(candidates.count)
        let full = NSImage(size: NSSize(width: width, height: height))
        var y = height
        for (label, fill, ink) in candidates {
            let one = VStack(spacing: 0) {
                HStack {
                    Text(label)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(AppTheme.accent)
                    Spacer()
                }
                .padding(.horizontal, 7)
                .frame(width: width, height: RowView.rowHeight)
                ForEach(sessions, id: \.id) { session in
                    SessionRow(
            bits: model.rowSnapshot(
                Tree.Row(node: .session(session), depth: 0), in: model.activeWindow
            ).session ?? .empty,
                        session: session, machineLabel: nil, model: model, favicons: model.favicons,
                        changeCount: 0, pendingCount: 0, expanded: false, showsClose: false,
                        toggleExpanded: {}, badgeBackdrop: AppTheme.sidebar
                    )
                    .padding(.horizontal, 7)
                    .frame(width: width, height: RowView.rowHeight)
                    .environment(\.suspendMarkPalette, SuspendMarkPalette(fill: fill, ink: ink))
                }
            }
            .background(AppTheme.sidebar)
            let host = NSHostingView(rootView: one)
            host.frame = NSRect(x: 0, y: 0, width: width, height: blockHeight)
            host.layoutSubtreeIfNeeded()
            ProbeSupport.settle(0.2)
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            y -= blockHeight
            full.lockFocus()
            rep.draw(in: NSRect(x: 0, y: y, width: width, height: blockHeight))
            full.unlockFocus()
        }

        guard let tiff = full.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:])
        else {
            print("✗ 出图失败")
            return false
        }
        let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-suspend.png"
        try? png.write(to: URL(fileURLWithPath: path))
        print("  （画在 \(path)：每块第 2、3、5 行挂起；第 1 行标「中」、第 3 行在等你、第 5 行标「高」）")
        return true
    }
}
