import Foundation
import Testing

@testable import TexoCore

@Suite("侧栏视图状态")
struct SidebarViewStateTests {
    private func scratch() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("texo-view-state-\(UUID().uuidString)")
            .appendingPathComponent("view-state.json")
    }

    private func everything() -> SessionFilter {
        var filter = SessionFilter()
        filter.text = "deploy"
        filter.onlyAttention = true
        filter.onlyAgents = true
        filter.onlyPriority = .high
        filter.onlyStatus = .doing
        filter.tags = ["今天", "线上"]
        filter.onlySuspended = true
        filter.hideSuspended = true
        filter.showArchived = true
        return filter
    }

    @Test("每一格都存得下、读得回")
    func roundTripsEveryField() {
        let url = scratch()
        let state = SidebarViewState(
            filters: ["a": everything()], sorts: ["a": .recent, "b": .name]
        )
        SidebarViewStateStore.save(state, to: url)

        let back = SidebarViewStateStore.load(from: url)
        #expect(back == state, "少一格的表现是重开 app 那一格悄悄回到默认")
        #expect(back.filters["a"] == everything())
        #expect(back.sorts["b"] == .name)
    }

    @Test("没这份文件就是没筛过，不是坏了")
    func missingFileIsEmpty() {
        #expect(SidebarViewStateStore.load(from: scratch()) == SidebarViewState())
    }

    @Test("上一版写下的文件照读，缺的格子走默认")
    func oldFileWithFewerKeysStillLoads() throws {
        let url = scratch()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(#"{"filters":{"a":{"onlyAgents":true}},"sorts":{"a":"recent"}}"#.utf8)
            .write(to: url)

        let back = SidebarViewStateStore.load(from: url)
        #expect(back.filters["a"]?.onlyAgents == true)
        #expect(back.filters["a"]?.onlyWeb == false)
        #expect(back.filters["a"]?.text == "")
        #expect(back.filters["a"]?.onlyPriority == nil)
        #expect(back.sorts["a"] == .recent)
    }

    @Test("网页筛选按工作区保存，重读后仍与 Agent 筛选互斥")
    func webFilterRoundTripsPerWorkspace() throws {
        let url = scratch()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var web = SessionFilter()
        web.onlyWeb = true
        var agents = SessionFilter()
        agents.onlyAgents = true
        let state = SidebarViewState(filters: ["web": web, "agents": agents])
        SidebarViewStateStore.save(state, to: url)
        #expect(SidebarViewStateStore.load(from: url) == state)

        let contradictory = try JSONDecoder().decode(
            SessionFilter.self, from: Data(#"{"onlyWeb":true,"onlyAgents":true}"#.utf8)
        )
        #expect(contradictory.onlyWeb && !contradictory.onlyAgents)
    }

    @Test("已经下线的「只看接下来」那一格照读不误，别的格子不受牵连")
    func retiredUpNextKeyIsIgnored() throws {
        let url = scratch()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(#"{"filters":{"a":{"onlyUpNext":true,"onlyAgents":true}},"sorts":{}}"#.utf8)
            .write(to: url)

        let back = SidebarViewStateStore.load(from: url)
        #expect(back.filters["a"]?.onlyAgents == true)
        #expect(back.filters["a"]?.isActive == true)
    }

    @Test("认不出的排序模式只丢那一个工作区")
    func unknownSortModeDoesNotVoidTheRest() throws {
        let url = scratch()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(#"{"filters":{},"sorts":{"a":"byMoonPhase","b":"name"}}"#.utf8).write(to: url)

        let back = SidebarViewStateStore.load(from: url)
        #expect(back.sorts["a"] == nil, "认不出的那个退回手动顺序")
        #expect(back.sorts["b"] == .name, "别的工作区不该跟着一起没")
    }

    @Test("回退统一侧栏后仍能读取双视图版本保存的设置")
    func splitViewPreferencesRemainReadable() throws {
        let url = scratch()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(#"{"filters":{"a":{"text":"deploy","onlyAgents":false}},"sorts":{"a":"name"},"modes":{"a":"resources"},"resourceFilters":{"a":{"onlyAttention":true}},"resourceSorts":{"a":"recent"}}"#.utf8)
            .write(to: url)

        let back = SidebarViewStateStore.load(from: url)
        #expect(back.filters["a"]?.text == "deploy")
        #expect(back.filters["a"]?.onlyAgents == false)
        #expect(back.filters["a"]?.onlyAttention == false)
        #expect(back.sorts["a"] == .name)
        SidebarViewStateStore.save(back, to: url)
        #expect(SidebarViewStateStore.load(from: url) == back)
    }

    @Test("认不出的档位当没筛过，不让整份文件报废")
    func unknownEnumCaseFallsBackToNoFilter() throws {
        let url = scratch()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(#"{"filters":{"a":{"onlyAgents":true,"onlyStatus":"blocked","onlyPriority":9}}}"#.utf8)
            .write(to: url)

        let back = SidebarViewStateStore.load(from: url)
        #expect(back.filters["a"]?.onlyAgents == true)
        #expect(back.filters["a"]?.onlyStatus == nil)
        #expect(back.filters["a"]?.onlyPriority == nil)
    }

    @Test("坏文件当没有，下一次保存把它盖掉")
    func corruptFileIsTreatedAsEmpty() throws {
        let url = scratch()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("{ 半截".utf8).write(to: url)

        #expect(SidebarViewStateStore.load(from: url) == SidebarViewState())
        SidebarViewStateStore.save(SidebarViewState(sorts: ["a": .priority]), to: url)
        #expect(SidebarViewStateStore.load(from: url).sorts["a"] == .priority)
    }

    @Test("空条件不算筛过 —— 图标该不亮，搜索行该不出现")
    func emptyFilterIsNotActive() {
        let url = scratch()
        SidebarViewStateStore.save(SidebarViewState(filters: ["a": SessionFilter()]), to: url)
        let back = SidebarViewStateStore.load(from: url)
        #expect(back.filters["a"]?.isActive == false)
    }
}
