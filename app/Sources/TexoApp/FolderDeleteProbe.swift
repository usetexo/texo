import AppKit
import TexoCore
import Foundation

///
/// ```sh
/// TEXO_PROBE=folderdel app/.build/debug/Context
/// ```
///
enum FolderDeleteProbe {
    @MainActor
    static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("folder-delete")
        defer { ProbeSupport.releaseProbeRoot(root) }
        WorkspacesStore.save(Workspaces())
        var ok = true
        func check(_ pass: Bool, _ what: String) {
            print(pass ? "✓ \(what)" : "✗ \(what)")
            if !pass { ok = false }
        }

        let model = WorkspaceModel()
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        defer { model.stop() }
        var layout = SidebarLayout()
        let alpha = layout.addFolder(name: "Alpha")
        let cicd = layout.addFolder(name: "CI/CD", parent: alpha)
        let log = layout.addFolder(name: "版本日志", parent: alpha)
        let shared = layout.addFolder(name: "SHARED", parent: log)
        let saas = layout.addFolder(name: "SaaS", parent: log)
        let empty = layout.addFolder(name: "空的")
        layout.placement["s1"] = shared
        layout.placement["s2"] = saas
        layout.placement["s3"] = alpha
        model.layout = layout

        model.requestRemoveFolder(alpha)
        check(model.folderConfirmation != nil, "装着东西的分组会先弹确认")
        check(model.layout.folder(alpha) != nil, "弹窗还开着时，分组一个都没被删")
        check(model.layout.placement.count == 3, "弹窗还开着时，会话一条都没被提走")

        check(model.folderConfirmation?.folders == 4, "数得出底下 4 个子分组")
        check(model.folderConfirmation?.contents == 3, "数得出里面 3 条会话")
        check(model.folderConfirmation?.name == "Alpha", "弹窗写的是这个分组的名字")

        model.folderConfirmation = nil
        check(model.layout.folder(alpha) != nil, "取消之后 Alpha 还在")
        check(model.layout.folder(shared) != nil, "取消之后子分组也还在")
        check(model.layout.placement.count == 3, "取消之后会话还在原位")

        model.requestRemoveFolder(alpha)
        model.confirmRemoveFolder()
        for (id, name) in [(alpha, "Alpha"), (cicd, "CI/CD"), (log, "版本日志"),
                           (shared, "SHARED"), (saas, "SaaS")] {
            check(model.layout.folder(id) == nil, "确认之后 \(name) 没了")
        }
        check(model.layout.placement.isEmpty, "里面的会话提回了根级（placement 清空）")
        check(model.folderConfirmation == nil, "确认之后弹窗自己收了")

        check(model.layout.folder(empty) != nil, "空分组还在（前面那一趟没误伤）")
        model.requestRemoveFolder(empty)
        check(model.folderConfirmation == nil, "空分组不弹确认")
        check(model.layout.folder(empty) == nil, "空分组直接删掉了")

        var archivedLayout = SidebarLayout()
        let archivedFolder = archivedLayout.addFolder(name: "运维问题")
        let child = archivedLayout.addFolder(name: "已处理", parent: archivedFolder)
        var archives: [Session] = []
        for index in 0..<20 {
            guard var session = ProbeSupport.fakeSession(id: "archived-\(index)", socket: "/tmp/folder-delete.sock",
                pid: 1, kind: .agentStream(), title: "已处理 \(index)") else { return false }
            session.archived = true
            archives.append(session)
            archivedLayout.placement[session.id] = index.isMultiple(of: 2) ? archivedFolder : child
        }
        model.workspaces = Workspaces(list: [.init(id: "archives", name: "归档项目", layout: archivedLayout,
            members: Set(archives.map(\.id)))])
        for session in archives { model.updateForProbe(session) }
        check(model.currentSessions.isEmpty, "20 条已归档会话不出现在主树")
        let separatedLayout = model.layout
        model.requestRemoveFolder(archivedFolder)
        check(model.folderConfirmation?.contents == 0, "20 条归档不再计入删除分组的活动会话数")
        check(model.layout.placement.isEmpty && model.workspaces.current.members.isEmpty,
              "归档的位置与成员已移出活动布局")
        check(model.archivedWorkspaceName(archives[0].id) == "归档项目",
              "归档模块仍保留原工作区的恢复信息")
        model.folderConfirmation = nil
        check(model.layout == separatedLayout && model.archivedSessions.count == 20,
              "取消后归档状态与原分组位置都保留")
        model.requestRemoveFolder(archivedFolder)
        model.confirmRemoveFolder()
        check(model.layout.folders.isEmpty && model.layout.placement.isEmpty, "确认后仅删除归档会话的分组位置")
        check(model.archivedSessions.count == 20 && model.currentSessions.isEmpty,
              "删分组后 20 条归档仍在归档页，不重新显示在主树")
        check(ProbeSupport.waitFor(timeout: 5, { !model.hasPendingWorkspaceWrites })
              && WorkspacesStore.load()?["archives"]?.layout.folders.isEmpty == true,
              "明确删除的分组持久保存，不被整树丢失防护误拦")

        guard let active = ProbeSupport.fakeSession(id: "active", socket: "/tmp/folder-delete.sock", pid: 1,
            kind: .agentStream()) else { return false }
        let mixed = model.layout.addFolder(name: "混合")
        let external = "external:codex:archived-thread"
        model.layout.placement[archives[0].id] = mixed
        model.layout.placement[active.id] = mixed
        model.layout.placement[external] = mixed
        model.updateForProbe(active)
        model.requestRemoveFolder(mixed)
        check(model.folderConfirmation?.contents == 2, "混合分组只统计未归档会话与外部行")
        model.confirmRemoveFolder()
        check(model.archivedSessions.count == 20, "混合分组删除保留归档状态与记录")
        check(model.currentSessions.map(\.id) == [active.id] && model.layout.placement[active.id] == nil,
              "未归档会话保留并移到根级")
        check(model.layout.rootExternals?.contains(external) == true, "外部行保留根级位置")

        check(ProbeSupport.flushWorkspaceWrites(model), "mixed folder deletion is durable before restoration")
        var restored = archives[0]
        restored.archived = false
        model.updateForProbe(restored)
        check(ProbeSupport.flushWorkspaceWrites(model), "the restored archive is durably placed")
        check(model.layout.placement[restored.id] == nil && model.workspaces.owner(of: restored.id) == "archives",
              "原分组已删时恢复到原工作区根级")
        check(model.archivedSessions.count == 19 && model.currentSessions.count == 2,
              "恢复只移出对应归档，不影响其他历史")
        return ok
    }
}
