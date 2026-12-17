import Foundation
import Testing
@testable import TexoCore

@Suite struct WorkspacesEmptyOverwriteGuardTests {
    private func makeURL() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ws-empty-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("workspaces.json")
    }

    @Test func refusesWholeTreeWipeOverContent() throws {
        let url = try makeURL()
        var workspace = Workspace(name: "Alpha")
        workspace.members = ["s1"]
        let content = Workspaces(list: [workspace])
        #expect(content.hasLayoutContent, "构造的内容树应被认作「有内容」")
        #expect(WorkspacesStore.save(content, to: url), "首次写入应成功")

        #expect(WorkspacesStore.save(Workspaces(), to: url) == false, "整份空树必须被拒绝")
        #expect(WorkspacesStore.load(from: url)?.hasLayoutContent == true, "被拒后盘上仍是原来那份")

        #expect(WorkspacesStore.save(content, to: url), "有内容的写入不受影响")
    }

    @Test func allowsEmptyOverEmpty() throws {
        let url = try makeURL()
        #expect(WorkspacesStore.save(Workspaces(), to: url), "空对空应允许（首次初始化）")
    }
}
