import AppKit
import TexoCore
import Foundation
import SwiftUI

///
///     TEXO_PROBE=tagglyph app/.build/debug/Context
///
enum TagGlyphProbe {
    @MainActor
    static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("tagglyph")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = true
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            if condition() {
                print("✓ \(message)")
            } else {
                print("✗ \(message)")
                ok = false
            }
        }

        let none = width(TagGlyphs(tags: []))
        let one = width(TagGlyphs(tags: ["今天"]))
        let two = width(TagGlyphs(tags: ["今天", "线上"]))
        let five = width(TagGlyphs(tags: ["今天", "线上", "甲", "乙", "丙"]))

        check(none == 0, "没贴标签时一个字都不画（量到 \(none) 点）")
        check(one > 0, "贴一个就画得出来（\(one) 点）—— 这一档就是这次修的那个洞")
        check(two > one, "两个比一个宽（\(two) > \(one)）")
        check(five < two * 2, "五个不会铺满整行（\(five) 点，两个是 \(two)）")
        check(five > two, "五个仍然比两个宽 —— `+N` 那枚真的画了（\(five) > \(two)）")

        let neutral = bitmap(TagGlyphs(tags: ["今天"]).frame(width: 180, height: 40))
        let blue = bitmap(TagGlyphs(tags: ["今天"], colors: ["今天": .blue]).frame(width: 180, height: 40))
        check(neutral?.representation(using: .png, properties: [:]) != blue?.representation(using: .png, properties: [:]),
              "同一枚标签改色后，实际渲染像素改变")
        check(width(TagGlyphs(tags: ["今天"], colors: ["今天": .blue])) == one,
              "改色不增加标签宽度")

        let tagging = WorkspaceModel()
        tagging.workspaces = Workspaces(list: [Workspace(id: "w", name: "打标签")])
        let json = """
        {"id":"tagme0","title":"靶子","kind":"terminal","command":["zsh"],
         "state":"idle","liveness":"hosted","socket":"/tmp/texo-probe-tag.sock"}
        """
        if let session = try? JSONDecoder().decode(Session.self, from: Data(json.utf8)) {
            tagging.ingestForProbe([session])
            tagging.beginTagging(session.id)
            check(tagging.taggingSession == session.id, "点「新标签」之后弹窗知道在给谁打")
            tagging.commitNewTag("今天", color: .purple)
            check(tagging.layout.tags(of: session.id).contains("今天"),
                  "弹窗交上来的那个字真的贴上去了")
            check(tagging.taggingSession == nil, "贴完弹窗自己收起来")
            check(tagging.knownTags.contains("今天"), "它也进了「打过的标签」那张单子")
            check(tagging.layout.tagColor("今天") == .purple, "新建时所选颜色一起保存")

            let row = Tree.Row(node: .session(session), depth: 0)
            let before = tagging.rowSnapshot(row, in: tagging.activeWindow)
            tagging.setTagColor(.red, for: "今天", in: tagging.activeWindow)
            let after = tagging.rowSnapshot(row, in: tagging.activeWindow)
            check(before != after && after.session?.tagColors["今天"] == .red,
                  "会话行快照包含颜色，改色立即刷新")
            let folder = tagging.layout.addFolder(name: "项目", id: "project")
            tagging.toggleTag("今天", for: folder)
            if let f = tagging.layout.folder(folder) {
                let row = Tree.Row(node: .folder(f, children: []), depth: 0)
                check(tagging.rowSnapshot(row, in: tagging.activeWindow).folder?.tagColors["今天"] == .red,
                      "分组与会话使用相同标签颜色")
            }

            let holder = TexoMenu.make()
            SidebarNativeMenus.addTagMenu(holder, node: session.id, model: tagging,
                                         window: tagging.activeWindow)
            if let tagMenu = holder.items.first?.submenu, let (parent, index) = item("蓝色", in: tagMenu) {
                parent.performActionForItem(at: index)
                check(tagging.layout.tagColor("今天") == .blue, "真实原生菜单选蓝色，写回布局")
            } else { check(false, "原生标签菜单包含颜色选项") }

            _ = tagging.workspaces.add(name: "另一个", id: "other")
            let firstWindow = WindowState(workspaceID: "w")
            tagging.beginTagging(session.id, in: firstWindow)
            tagging.workspaces.currentID = "other"
            tagging.commitNewTag("原工作区", color: .green)
            check(tagging.workspaces["w"]?.layout.tagColor("原工作区") == .green
                  && tagging.workspaces["other"]?.layout.tags(of: session.id).isEmpty == true,
                  "弹窗提交仍写回发起窗口的工作区")
        } else {
            check(false, "造得出假会话")
        }
        if let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] {
            let palette = VStack(alignment: .leading, spacing: 14) {
                Text("侧边栏标签").font(.headline).foregroundStyle(AppTheme.text)
                ForEach(SidebarLayout.TagColor.allCases, id: \.self) { color in
                    HStack {
                        Text("项目会话").font(.system(size: 13)).foregroundStyle(AppTheme.text)
                        TagGlyphs(tags: [color.label], colors: [color.label: color])
                        Spacer()
                    }
                }
                TagGlyphs(tags: ["默认灰色"])
                TagGlyphs(tags: ["今天", "线上", "计划"], colors: ["今天": .blue, "线上": .red])
            }.padding(24).frame(width: 280).background(AppTheme.sidebar)
            if let png = bitmap(palette)?.representation(using: .png, properties: [:]) {
                do { try png.write(to: URL(fileURLWithPath: path)); print("✓ 标签颜色截图：\(path)") }
                catch { check(false, "标签颜色截图保存失败") }
            } else { check(false, "标签颜色截图渲染失败") }
            if let png = bitmap(NativeControlMount(make: { NewTagSheetView(colors: [:], commit: { _, _ in }, cancel: {}) }) { _ in })?
                .representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path + ".sheet.png"))
            }
        }
        return ok
    }

    @MainActor
    private static func item(_ title: String, in menu: NSMenu) -> (NSMenu, Int)? {
        menu.update()
        for (index, entry) in menu.items.enumerated() {
            if entry.title == title { return (menu, index) }
            if let submenu = entry.submenu, let found = item(title, in: submenu) { return found }
        }
        return nil
    }

    @MainActor
    private static func bitmap(_ view: some View) -> NSBitmapImageRep? {
        let hosting = NSHostingView(rootView: view)
        hosting.frame.size = hosting.fittingSize
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        hosting.layoutSubtreeIfNeeded()
        guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return nil }
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        return bitmap
    }

    @MainActor
    private static func width(_ view: some View) -> CGFloat {
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let hosting = NSHostingView(rootView: view)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        let w = hosting.fittingSize.width
        window.orderOut(nil)
        return w
    }
}
