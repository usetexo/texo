import Foundation
import Testing

@testable import TexoCore

@Suite("浏览身份")
struct WebProfileTests {
    private func scratch() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("texo-profiles-\(UUID().uuidString)")
            .appendingPathComponent("settings.json")
    }

    @Test("没建过身份时，一切照旧")
    func noProfilesMeansTheOldBehaviour() {
        let settings = AppSettings()
        #expect(!settings.hasWebProfiles)
        #expect(settings.webProfile(token: nil) == nil)
        #expect(settings.webProfileName(token: nil) == "Default")
    }

    @Test("重名会被自动改开")
    func duplicateNamesGetANumber() {
        var settings = AppSettings()
        let first = settings.addWebProfile(name: "工作")
        let second = settings.addWebProfile(name: "工作")
        #expect(first.name == "工作")
        #expect(second.name == "工作 2")

        let impostor = settings.addWebProfile(name: "默认")
        #expect(impostor.name == "默认 2")
    }

    @Test("改名不动 id —— 动了就等于把登录态扔了")
    func renamingKeepsTheIdentity() {
        var settings = AppSettings()
        let profile = settings.addWebProfile(name: "工作")
        settings.renameWebProfile(profile.id, to: "公司")

        #expect(settings.webProfiles.first?.id == profile.id)
        #expect(settings.webProfileName(token: profile.token) == "公司")

        settings.renameWebProfile(profile.id, to: "   ")
        #expect(settings.webProfileName(token: profile.token) == "公司")
    }

    @Test("色点跟着 id 走，同一份身份每次进程都是同一个颜色")
    func theColourIsStableAcrossLaunches() {
        let id = UUID(uuidString: "6F1A2B3C-4D5E-4F60-8A91-B2C3D4E5F607")!
        let profile = WebProfile(id: id, name: "工作")
        #expect(profile.paletteIndex == Int(0x6F) % WebProfile.paletteCount)
        #expect(WebProfile.paletteIndex(token: profile.token) == profile.paletteIndex)

        #expect(WebProfile.paletteIndex(token: nil) == 0)
        #expect(WebProfile.paletteIndex(token: "不是个 uuid") == 0)
    }

    @Test("上一版写的 settings.json 读得动，默认页面不会被当成损坏丢掉")
    func anOlderSettingsFileStillLoads() throws {
        let url = scratch()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try #"{"homePage":"https://ghostty.org"}"#.write(to: url, atomically: true, encoding: .utf8)

        let loaded = AppSettingsStore.load(from: url)
        #expect(loaded.homePage == "https://ghostty.org")
        #expect(loaded.webProfiles.isEmpty)
        #expect(
            !FileManager.default.fileExists(atPath: url.appendingPathExtension("corrupt").path),
            "缺一个新字段不是损坏"
        )
    }

    @Test("身份清单存得下、读得回")
    func profilesRoundTrip() {
        let url = scratch()
        var settings = AppSettings()
        let profile = settings.addWebProfile(name: "工作")
        AppSettingsStore.save(settings, to: url)

        let loaded = AppSettingsStore.load(from: url)
        #expect(loaded.webProfiles == [profile])
        #expect(loaded.webProfileName(token: profile.token) == "工作")
    }
}

@Suite("folder 绑定的浏览身份")
struct LayoutWebProfileTests {
    @Test("没绑的子 folder 继承最近一个绑了的祖先")
    func inheritsFromTheNearestAncestor() {
        var layout = SidebarLayout()
        let company = layout.addFolder(name: "公司")
        layout.setWebProfile("work-token", for: company)
        let project = layout.addFolder(name: "某项目", parent: company)
        let deeper = layout.addFolder(name: "更里面", parent: project)

        #expect(layout.declaredWebProfile(of: company) == "work-token")
        #expect(layout.declaredWebProfile(of: project) == "work-token")
        #expect(layout.declaredWebProfile(of: deeper) == "work-token")
        #expect(layout.declaredWebProfile(of: nil) == nil, "根级没绑就是没人表过态")
    }

    @Test("「明确要默认」和「没设」不是一回事")
    func anExplicitDefaultStopsTheSearch() {
        var layout = SidebarLayout()
        let company = layout.addFolder(name: "公司")
        layout.setWebProfile("work-token", for: company)
        let personal = layout.addFolder(name: "私人的", parent: company)
        layout.setWebProfile(WebProfile.defaultToken, for: personal)

        #expect(layout.declaredWebProfile(of: personal) == WebProfile.defaultToken)
        #expect(Workspace(name: "w", layout: layout).resolvedWebProfile(of: personal) == nil)

        layout.setWebProfile(nil, for: personal)
        #expect(layout.declaredWebProfile(of: personal) == "work-token")
    }

    @Test("身份删掉之后，绑着它的文件夹要跟着解绑")
    func deletingAProfileUnbindsItsFolders() {
        var layout = SidebarLayout()
        let a = layout.addFolder(name: "公司")
        let b = layout.addFolder(name: "别的")
        layout.setWebProfile("work-token", for: a)
        layout.setWebProfile("other-token", for: b)

        layout.forgetWebProfile("work-token")
        #expect(layout.folder(a)?.webProfile == nil)
        #expect(layout.folder(b)?.webProfile == "other-token", "别人的绑定不该被动")
    }

    @Test("手改坏出环的布局不会把这里转死")
    func aCycleDoesNotHang() {
        var layout = SidebarLayout()
        let a = layout.addFolder(name: "a")
        let b = layout.addFolder(name: "b", parent: a)
        layout.folders[0].parent = b
        #expect(layout.declaredWebProfile(of: a) == nil)
    }
}

@Suite("工作区绑定的浏览身份")
struct WorkspaceWebProfileTests {
    @Test("没有文件夹表过态时，整个工作区跟着它那一格走")
    func theWorkspaceIsTheFallback() {
        var workspaces = Workspaces(list: [Workspace(name: "公司")])
        let id = workspaces.currentID
        let project = workspaces.currentLayout.addFolder(name: "某项目")
        let deeper = workspaces.currentLayout.addFolder(name: "更里面", parent: project)

        #expect(workspaces.current.resolvedWebProfile(of: project) == nil, "没绑就是默认")

        workspaces.setWebProfile("work-token", for: id)
        #expect(workspaces.current.resolvedWebProfile(of: nil) == "work-token")
        #expect(workspaces.current.resolvedWebProfile(of: project) == "work-token")
        #expect(workspaces.current.resolvedWebProfile(of: deeper) == "work-token")
    }

    @Test("文件夹表过态就压过工作区那一格")
    func aFolderOverridesTheWorkspace() {
        var workspaces = Workspaces(list: [Workspace(name: "公司")])
        workspaces.setWebProfile("work-token", for: workspaces.currentID)
        let personal = workspaces.currentLayout.addFolder(name: "私人的")
        workspaces.currentLayout.setWebProfile("home-token", for: personal)

        #expect(workspaces.current.resolvedWebProfile(of: personal) == "home-token")

        workspaces.currentLayout.setWebProfile(WebProfile.defaultToken, for: personal)
        #expect(workspaces.current.resolvedWebProfile(of: personal) == nil)
    }

    @Test("身份删掉之后，别的工作区里的绑定也要清")
    func deletingAProfileSweepsEveryWorkspace() {
        var workspaces = Workspaces(list: [Workspace(name: "公司"), Workspace(name: "私人")])
        let company = workspaces.list[0].id
        let personal = workspaces.list[1].id
        workspaces.setWebProfile("work-token", for: company)
        workspaces.setWebProfile("home-token", for: personal)
        let folder = workspaces[personal]!.layout.addFolder(name: "某项目")
        workspaces[personal]!.layout.setWebProfile("work-token", for: folder)

        workspaces.forgetWebProfile("work-token")

        #expect(workspaces[company]?.webProfile == nil)
        #expect(workspaces[personal]?.layout.folder(folder)?.webProfile == nil)
        #expect(workspaces[personal]?.webProfile == "home-token", "别人的绑定不该被动")
    }

    @Test("空串在工作区这一层收成 nil")
    func theSentinelIsMeaninglessAtTheTop() {
        var workspaces = Workspaces(list: [Workspace(name: "公司")])
        workspaces.setWebProfile(WebProfile.defaultToken, for: workspaces.currentID)
        #expect(workspaces.current.webProfile == nil)
    }

    @Test("旧的 workspaces.json 里没这一格，读出来就是默认")
    func decodingAnOlderFileKeepsTheOldBehaviour() throws {
        let layout = #"{"folders":[],"priority":{},"placement":{},"order":{}}"#
        let json = #"{"list":[{"id":"w1","name":"默认","layout":\#(layout),"members":[]}],"currentID":"w1"}"#
        let decoded = try JSONDecoder().decode(Workspaces.self, from: Data(json.utf8))
        #expect(decoded.current.webProfile == nil)
        #expect(decoded.current.resolvedWebProfile(of: nil) == nil)
    }
}
