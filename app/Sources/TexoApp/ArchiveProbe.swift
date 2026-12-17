import AppKit
import CryptoKit
import TexoCore
import SwiftUI

/// Isolated archive catalog, restoration events, read-only history and native page rendering.
enum ArchiveProbe {
    @MainActor
    static func workRun() -> Bool {
        let root = ProbeSupport.claimProbeRoot("archive-sidebar-work")
        defer { ProbeSupport.releaseProbeRoot(root) }
        do {try PrivateModelProbeSeed.prepare(root:root.path)}catch {return false}
        var ok = true
        func check(_ passed: Bool, _ what: String) {
            print(passed ? "✓ \(what)" : "✗ \(what)")
            ok = ok && passed
        }
        // The private root can have only one workspace writer. Replace its
        // inventory and create fresh presentations for each measurement.
        let model = WorkspaceModel()
        defer { model.stop() }
        for count in [0, 20_000] {
            guard var active = ProbeSupport.fakeSession(id: "active", socket: "/tmp/archive-work.sock", pid: 1,
                kind: .agentStream()) else { return false }
            model.workspaces = Workspaces(list: [.init(id: "project", name: "项目", members: [active.id])])
            var inventory = [active]
            for index in 0..<count {
                var archive = active
                archive.id = "archive-\(index)"
                archive.archived = true
                inventory.append(archive)
            }
            model.inventoryForProbe(inventory)
            let presentation = SidebarListViewModel(model: model, window: model.activeWindow)
            presentation.start()
            let rootPresentation = WorkspaceRootCoordinator(model: model, window: model.activeWindow)
            check(rootPresentation.snapshot.welcome.recentSessions.allSatisfy { !$0.archived },
                  "首页最近会话缓存只持有活动数据")
            // Detach the initial broker-list fixture before measuring routine
            // updates; holding this fixture is not part of the production UI.
            guard let warmed = ProbeSupport.fakeSession(id: active.id, socket: "/tmp/archive-work.sock", pid: 1,
                kind: .agentStream(), title: "热身") else { return false }
            active = warmed
            model.updateForProbe(active)
            let archivePresentation = ArchiveViewModel(model: model)
            let archiveBuilds = archivePresentation.derivationCount
            let before = model.sidebarInventoryWork
            let started = CFAbsoluteTimeGetCurrent()
            for index in 0..<100 {
                guard let updated = ProbeSupport.fakeSession(id: active.id, socket: "/tmp/archive-work.sock", pid: 1,
                    kind: .agentStream(), title: "更新 \(index)") else { return false }
                active = updated
                model.updateForProbe(active)
                presentation.start()
                archivePresentation.refreshForProbe()
            }
            let milliseconds = (CFAbsoluteTimeGetCurrent() - started) * 1000
            print("archive-sidebar-work archives=\(count) updates=100 inspected=\(model.sidebarInventoryWork-before) milliseconds=\(milliseconds)")
            check(archivePresentation.derivationCount == archiveBuilds,
                  "活动更新不重建已打开的归档窗口展示")
            check(model.sidebarInventoryWork - before == 100, "\(count) 条历史时 100 次更新只索引 100 条变更")
            check(model.sidebarSessions.map(\.id) == [active.id], "\(count) 条历史不进入活动会话输入")
            check(model.workspaces.current.members == [active.id] && model.layout.placement.isEmpty,
                  "\(count) 条历史不进入活动布局")
            if count > 0 {
                let snapshot = presentation.snapshot
                let rows = presentation.rowCalculationCount
                guard var archived = ProbeSupport.fakeSession(id: inventory[1].id, socket: "/tmp/archive-work.sock", pid: 1,
                    kind: .agentStream(), title: "归档备注变动") else { return false }
                archived.archived = true
                model.updateForProbe(archived)
                presentation.start()
                check(presentation.snapshot == snapshot && presentation.rowCalculationCount == rows,
                      "归档更新不重建活动侧栏行")
                check(model.archivedSessions.count == count, "归档页仍保留完整历史")
                archivePresentation.refreshForProbe()
                check(archivePresentation.snapshot.sessions.contains(archived)
                      && archivePresentation.snapshot.documents[archived.id] == [],
                      "archive changes refresh the open catalog and preserve empty document lists")
                model.layout.rightPane = active.id
                model.activeWindow.focusedColumn = .right
                var closing = active
                closing.archived = true
                model.updateForProbe(closing)
                check(model.rightSessionID == nil && model.activeWindow.focusedColumn == .left,
                      "归档右栏会话时移除钉住位置并恢复左栏焦点")
                model.updateForProbe(active)
                check(model.sidebarSessions.map(\.id) == [active.id] && model.archivedSessions.count == count,
                      "恢复只取回对应活动会话及其布局")
                guard let document = ProbeSupport.fakeSession(id: "archive-document", socket: "/tmp/archive-doc.sock",
                    pid: 2, kind: .web, title: "Attached", parent: archived.id) else { return false }
                archivePresentation.refreshForProbe()
                let revision = model.archiveInventoryRevision
                model.updateForProbe(document)
                archivePresentation.refreshForProbe()
                check(model.archiveInventoryRevision == revision
                      && archivePresentation.snapshot.documents[archived.id]?.first?.session?.id == document.id,
                      "an active child document refreshes its archived parent without an archive revision")
            }
            check(ProbeSupport.flushWorkspaceWrites(model, timeout: 20),
                  "archive fixture saved with \(count) historical sessions")
        }
        return ok
    }

    @MainActor
    static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("archives")
        defer { ProbeSupport.releaseProbeRoot(root) }
        do {try PrivateModelProbeSeed.prepare(root:root.path)}catch {return false}
        var ok = true
        func check(_ passed: Bool, _ what: String) { print(passed ? "✓ \(what)" : "✗ \(what)"); ok = ok && passed }
        let model = WorkspaceModel()
        guard let active = ProbeSupport.fakeSession(id: "active", socket: "/tmp/archive-test.sock", pid: 1),
              var archive = ProbeSupport.fakeSession(id: "archived", socket: "/tmp/archive-test.sock", pid: 1,
                  kind: .agentStream(), title: "跨 Mac 同步修复记录", createdAt: 100) else { return false }
        archive.archived = true
        var layout = SidebarLayout()
        layout.folders = [.init(id: "group", name: "同步")]
        layout.placement[archive.id] = "group"
        model.workspaces = Workspaces(list: [.init(id: "project", name: "项目", layout: layout, members: [active.id, archive.id])])
        model.updateForProbe(active)
        model.updateForProbe(archive)
        check(model.currentSessions.map(\.id) == [active.id], "主树与工作区计数排除归档")
        check(model.sessionCountsByWorkspace["project"] == 1, "工作区数字只统计未归档 tab")
        check(model.archivedSessions.map(\.id) == [archive.id], "独立归档页收集本机归档")
        check(ArchiveView.matching(model.archivedSessions, query: "跨 mac").count == 1, "标题搜索不区分大小写")
        check(ArchiveView.matching(model.archivedSessions, query: "missing").isEmpty, "没有匹配时为空")
        let transcript = AgentStreamModel(probeSessionID: archive.id)
        transcript.ingestForProbe(#"{"type":"user_message","seq":1,"text":"检查同步布局"}"#)
        transcript.ingestForProbe(#"{"type":"assistant_message","seq":2,"item":"reply","text":"布局同步已修复，归档仅保存在本机。"}"#)
        let target = AttachTarget.viaBroker(socket: Paths.brokerSocket(), session: archive.id)
        let identity = "\(String(describing: target))/\(archive.id)"
        let key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        let cache = root.appendingPathComponent("panel-cache/\(key).json")
        try? FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? transcript.cachedPanelForProbe() { try? data.write(to: cache) }
        transcript.detach()
        var read = false
        Task { @MainActor in
            let messages = await AgentStreamModel.archivedMessages(sessionID: archive.id)
            check(messages.count == 2 && messages.last?.text.contains("仅保存在本机") == true, "不连接 Agent 也可读取本机保存的历史")
            read = true
        }
        check(ProbeSupport.waitFor { read }, "只读历史加载完成")
        var restored = archive
        restored.archived = false
        model.updateForProbe(restored)
        check(model.archivedSessions.isEmpty && model.currentSessions.contains { $0.id == archive.id }, "恢复事件移出归档并回到主树")
        check(model.workspaces["project"]?.layout.placement[archive.id] == "group", "恢复保留原 group")
        guard let archivedDocument = ProbeSupport.fakeSession(
            id: "archived-doc", socket: "/tmp/archive-doc.sock", pid: 2,
            kind: .web, title: "归档前的接口资料", parent: archive.id
        ) else { return false }
        model.updateForProbe(archivedDocument)
        check(!model.rows(in: model.activeWindow).contains { $0.id == "s:archived-doc" },
              "Agent 子文档默认收起")
        model.toggleDocuments(archive)
        let documentSidebar = SidebarListViewModel(model: model, window: model.activeWindow)
        let documentRows = documentSidebar.snapshot.rows
        let documentIndex = documentRows.firstIndex(where: { $0.id == "s:archived-doc" })
        let agentIndex = documentRows.firstIndex(where: { $0.id == "s:archived" })
        check(documentIndex != nil && agentIndex != nil && documentIndex! > agentIndex!
            && documentRows[documentIndex!].depth == documentRows[agentIndex!].depth + 1
            && documentRows.filter { $0.id == "s:archived-doc" }.count == 1,
              "生产侧栏把已保存资料画成 Agent 后面的缩进子行")
        model.toggleDocuments(archive)
        check(!model.rows(in: model.activeWindow).contains { $0.id == "s:archived-doc" },
              "再次点击资料数量会收起子文档")
        model.updateForProbe(archive)
        let archiveDocuments = ArchiveViewModel(model: model)
        check(archiveDocuments.snapshot.documents[archive.id]?.first?.title == "归档前的接口资料",
              "归档 Agent 后资料关联和归档页文档列表仍保留")
        let host = NSHostingView(rootView: ArchiveView(model: model, initialSelection: archive.id).preferredColorScheme(.dark))
        host.frame = NSRect(x: 0, y: 0, width: 980, height: 680)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        let until = Date().addingTimeInterval(0.8)
        while Date() < until { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
        host.layoutSubtreeIfNeeded()
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/private/tmp/texo-archive-page.png"
                do { try png.write(to: URL(fileURLWithPath: path)); check(true, "归档页原生截图：\(path)") }
                catch { check(false, "归档页原生截图") }
            }
        }
        return offlineRun() && ok
    }

    @MainActor
    private static func offlineRun() -> Bool {
        let root = ProbeSupport.claimProbeRoot("offline-archives")
        defer { ProbeSupport.releaseProbeRoot(root) }
        do {try PrivateModelProbeSeed.prepare(root:root.path)}catch {return false}
        var ok = true
        func check(_ passed: Bool, _ title: String) { print("\(passed ? "✓" : "✗") \(title)"); ok = passed && ok }
        let model = WorkspaceModel()
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        defer { model.stop() }
        guard let raw = ProbeSupport.fakeSession(id: "same", socket: "/tmp/offline-agent.sock", pid: 0,
            kind: .agentStream(), state: "exited", code: 0) else { return false }
        let a = raw.tagged(origin: .init(name: "a", socket: "/tmp/offline-a.sock"))
        let b = raw.tagged(origin: .init(name: "b", socket: "/tmp/offline-b.sock"))
        model.workspaces = Workspaces(list: [.init(id: "project", name: "项目", members: [a.id, b.id])])
        model.layout.addFolder(name: "原分组", id: "group")
        model.layout.placement[a.id] = "group"
        model.ingestForProbe([a, b])
        model.requestArchive(a)
        check(ProbeSupport.waitFor { model.session(withID: a.id)?.archived == true }, "远端离线也能归档 agent")
        check(model.currentSessions.map(\.id) == [b.id] && model.archivedSessions.map(\.id) == [a.id],
              "归档立即收起且保留恢复入口，不影响其他机器同名会话")
        check(RemoteArchiveStore.load().entries[a.id]?.pending == true && model.banner == nil,
              "离线操作已落盘，不显示连接失败或成功浮层")
        model.updateForProbe(a)
        check(model.session(withID: a.id)?.archived == true, "迟到未归档广播不能让离线归档闪回")
        check(ProbeSupport.waitFor { !model.hasPendingWorkspaceWrites }, "离线归档布局保存完成")
        let restarted = WorkspaceModel()
        restarted.ignoreSyncedWorkspaceLayoutForProbe = true
        defer { restarted.stop() }
        check(restarted.archivedSessions.map(\.id) == [a.id], "离线重启后归档仍可见")
        var restored = false
        Task { await restarted.restoreArchived(session: a.id); restored = true }
        check(ProbeSupport.waitFor { restored } && restarted.archivedSessions.isEmpty
            && restarted.workspaces.owner(of: a.id) == "project"
            && restarted.workspaces["project"]?.layout.placement[a.id] == "group",
              "离线恢复回原工作区和分组")
        check(RemoteArchiveStore.load().entries[a.id]?.session.archived == false,
              "恢复替代原归档操作，重连只补发最新状态")
        return ok
    }
}
