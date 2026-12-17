import Foundation
import Testing
@testable import TexoCore

struct WorkspaceLocalViewStateTests {
    private func source()->Workspaces {
        var source=Workspaces(list:[.init(id:"demo",name:"demo",members:["abc123"]),.init(id:"proton",name:"proton")],currentID:"proton")
        source.updateLayout(of:"demo") { layout in
            layout.folders=[.init(id:"project",name:"项目",collapsed:true)]
            layout.placement["abc123"]="project"
            layout.rightPane="abc123"
            layout.rightPaneFraction=0.55
        }
        return source
    }
    @Test("旧显示状态迁到本机文件，业务缓存和共享投影保持结构")
    func migrateAndRestore() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("texo-local-view-\(UUID())")
        defer {try? FileManager.default.removeItem(at:root)}
        let workspaces=source(),view=WorkspaceLocalViewState(workspaces)
        let url=root.appendingPathComponent("view-state.json")
        #expect(SidebarViewStateStore.save(.init(sorts:["demo":.recent],layout:view),to:url))
        let cache=workspaces.businessCache
        #expect(cache.currentID=="demo")
        #expect(cache["demo"]?.layout.folder("project")?.collapsed==false)
        #expect(cache["demo"]?.layout.rightPane==nil)
        #expect(cache["demo"]?.layout.rightPaneFraction==nil)
        let reloaded=SidebarViewStateStore.load(from:url)
        #expect(reloaded.layout?.applying(to:cache)==workspaces)
        #expect(reloaded.sorts["demo"] == .recent)
        let identity=WorkspaceSyncIdentity(machine:"mac")
        #expect(WorkspaceSyncProjection(cache,identity:identity)==WorkspaceSyncProjection(workspaces,identity:identity))
    }
    @Test("两台设备有各自视图偏好，缺少的工作区不会生成结构或改归属")
    func localValuesDoNotCreateBusinessData() {
        let first=source(),cache=first.businessCache
        let second=WorkspaceLocalViewState(cache)
        #expect(second.applying(to:cache)==cache)
        #expect(WorkspaceLocalViewState(first).applying(to:cache)==first)
        var missing=WorkspaceLocalViewState(first)
        missing.currentID="missing"
        #expect(missing.applying(to:cache).currentID==cache.currentID)
        #expect(missing.applying(to:cache).owner(of:"abc123")=="demo")
    }
    @Test("迁移目标写失败时保留兼容缓存里的唯一旧显示状态")
    func failedPreferenceMigrationKeepsLegacyCopy() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("texo-local-view-failure-\(UUID())")
        defer {try? FileManager.default.removeItem(at:root)}
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let blocked=root.appendingPathComponent("blocked")
        try Data("file".utf8).write(to:blocked)
        let before=source()
        let durable=SidebarViewStateStore.save(.init(layout:.init(before)),to:blocked.appendingPathComponent("view-state.json"))
        #expect(!durable)
        let file=root.appendingPathComponent("workspaces.json")
        let writer=WorkspacePersistence(url:file,localPresentation:durable)
        let edit=WorkspacePersistence.Edit(before:before,after:before,identity:nil,excluded:[],writer:"fixture",automatic:false,moving:[],removedFolders:[])
        writer.enqueue(edit,revision:1) {_ in}
        #expect(await writer.flush())
        #expect(WorkspacesStore.load(from:file)==before)
    }
}
