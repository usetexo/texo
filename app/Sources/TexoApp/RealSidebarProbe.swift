import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=realsidebar app/.build/debug/Context
/// ```
///
///
enum RealSidebarProbe {
    @MainActor
    static func run() -> Bool {
        let real = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".texo")
        let fm = FileManager.default

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }
        let icons = home.appendingPathComponent("favicons")
        try? fm.removeItem(at: icons)
        try? fm.copyItem(at: real.appendingPathComponent("favicons"), to: icons)
        guard let objects = CoreStateSnapshot.objects(root: real.path)
        else {
            print("✗ 读不到 ~/.texo 的当前会话账本 —— 这个自检只在有真实数据的机器上有意义")
            return false
        }

        var sessions: [Session] = objects.compactMap { object in
            guard let data = try? JSONSerialization.data(
                withJSONObject: ["seq": 1, "res": "session", "session": object]
            ), let line = String(data: data, encoding: .utf8),
               case let .response(_, .session(session))? = try? BrokerDecoder.decode(line: line)
            else { return nil }
            return session
        }
        print("  （解出 \(sessions.count)/\(objects.count) 条会话）")

        //
        //
        let wanted = ProcessInfo.processInfo.environment["TEXO_WS"]
        let file = real.appendingPathComponent("workspaces.json")
        var picked: Workspace?
        if let spaces = WorkspacesStore.load(from: file) {
            picked = wanted.flatMap { name in spaces.list.first { $0.name == name } }
                ?? spaces.list.first { $0.id == spaces.currentID }
                ?? spaces.list.first
        }
        var layout = picked?.layout
            ?? SidebarLayoutStore.load(from: real.appendingPathComponent("layout.json"))
        if let picked {
            print("  （工作区「\(picked.name)」，\(picked.layout.folders.count) 个分组）")
        } else {
            print("  （读不到 workspaces.json，退回冻住的那份 layout.json）")
        }
        if let members = picked?.members {
            sessions = sessions.filter { members.contains($0.id) }
            print("  （这个工作区认领了 \(sessions.count) 条）")
        }
        for folder in layout.folders where folder.collapsed {
            layout.toggleCollapsed(folder.id)
        }

        let model = WorkspaceModel()
        model.layout = layout
        model.favicons.prefetch(sessions: sessions.compactMap { session in
            session.url.map { (id: session.id, url: $0) }
        })

        if ProcessInfo.processInfo.environment["TEXO_MARK_DEMO"] != nil {
            let archs: [SidebarLayout.Status] = [.todo, .doing, .waiting, .done]
            for (i, session) in sessions.prefix(8).enumerated() {
                layout.setStatus(archs[i % archs.count], for: session.id)
                if i % 2 == 0 { layout.setPriority(i % 4 == 0 ? .high : .low, for: session.id) }
                if i % 3 == 0 { layout.setTags(["今天"], for: session.id) }
            }
            for (i, folder) in layout.folders.prefix(4).enumerated() {
                layout.setStatus(archs[i % archs.count], for: folder.id)
                layout.setPriority(.high, for: folder.id)
                layout.setTags(["一摊"], for: folder.id)
            }
            model.layout = layout
        }

        let nodes = Tree.build(layout: layout, sessions: sessions, externals: [])
        let all = Tree.rows(nodes)
        let from = min(
            Int(ProcessInfo.processInfo.environment["TEXO_FROM"] ?? "") ?? 0,
            max(all.count - 1, 0)
        )
        let rows = Array(all.dropFirst(from).prefix(58))
        print("  （画 \(rows.count) 行，一共 \(all.count) 行）")

        let width: CGFloat = 250
        let indicator = DropIndicator()

        func shoot(to name: String) -> Bool {
            let list = VStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    RowView(snap: model.rowSnapshot(row, in: model.activeWindow), model: model, indicator: indicator)
                        .frame(height: RowView.rowHeight)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 10)
            .frame(width: width)
            .background(AppTheme.sidebar)

            let hosting = NSHostingView(rootView: list)
            hosting.frame = NSRect(
                x: 0, y: 0, width: width,
                height: CGFloat(rows.count) * RowView.rowHeight + 20
            )
            let window = NSWindow(
                contentRect: hosting.frame, styleMask: [.borderless],
                backing: .buffered, defer: false
            )
            window.contentView = hosting
            window.makeKeyAndOrderFront(nil)
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(1.0))
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.3))
            defer { window.orderOut(nil) }

            guard let rep: NSBitmapImageRep = hosting
                .bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return false }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            guard let data = rep.representation(using: .png, properties: [:]) else { return false }
            let out = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/\(name).png"
            try? data.write(to: URL(fileURLWithPath: out))
            print("✓ 真实侧栏画在 \(out)")
            return true
        }

        return shoot(to: "texo-real-sidebar")
    }
}
