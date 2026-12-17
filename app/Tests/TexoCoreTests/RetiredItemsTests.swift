import CryptoKit
import Foundation
import Testing

@testable import TexoCore

///
@Suite("事项下线")
struct RetiredItemsTests {
    private let outer = "d1330cab-7165-46d4-9c77-e97ab1123b32"
    private let inner = "4cd59ef5-a355-422c-a24f-d1ed27bbfee5"
    private let external = "external:claude:7522bad3-3d79-4ffd-a8db-8f1ef045a8f9"


    @Test("装在事项里的分组和外部行提到事项原来所在的分组里")
    func contentsLiftIntoTheItemsContainer() {
        var layout = SidebarLayout()
        let box = layout.addFolder(name: "盒子", id: "153B334B-B5AB-45FE-ADE2-B2350EBDA69B")
        // Import a legacy snapshot whose parent is a retired item, rather than
        // issuing a new command against a nonexistent folder.
        layout.folders.append(.init(id:"INNER-FOLDER",name:"装在事项里",parent:outer))
        layout.placement[outer] = box
        layout.placement[external] = outer

        let changed1 = layout.dissolveRetiredItems()
        #expect(changed1)
        #expect(layout.folder("INNER-FOLDER")?.parent == box)
        #expect(layout.placement[external] == box)
        #expect(layout.placement[outer] == nil)
    }

    @Test("事项套事项：一路提到最外面那件所在的地方，并占着它原来那一格")
    func nestedItemsLiftAllTheWay() {
        var layout = SidebarLayout()
        let box = layout.addFolder(name: "盒子", id: "BOX")
        layout.folders.append(SidebarLayout.Folder(id: "BEFORE", name: "前", parent: box, order: 0))
        layout.folders.append(SidebarLayout.Folder(id: "AFTER", name: "后", parent: box, order: 2))
        layout.mergedContainers = [box]
        layout.placement[outer] = box
        layout.order[outer] = 1
        layout.placement[inner] = outer
        layout.placement[external] = inner

        layout.dissolveRetiredItems()

        #expect(layout.placement[external] == box)
        #expect(layout.order[external] == 1, "接着用最外面那件事的号，不沉到末尾")
        let tree = Tree.build(
            layout: layout, sessions: [],
            externals: [ExternalRow(id: external, title: "外部", createdAt: 0, container: box)]
        )
        #expect(tree.first?.children.map(\.id) == ["f:BEFORE", "x:" + external, "f:AFTER"])
        #expect(layout.placement[inner] == nil)
    }

    @Test("事项摆在最外层时，里面的外部行记成「摆在最外层」，不退回底部 APP 分组")
    func externalsLiftedToRootStayArranged() {
        var layout = SidebarLayout()
        layout.placement[external] = outer

        layout.dissolveRetiredItems()

        #expect(layout.placement[external] == nil)
        #expect(layout.isArranged(external: external))
        #expect(layout.rootExternals == [external])
    }

    @Test("事项自己的记号、序号、并线状态一起清掉")
    func itemsOwnEntriesAreDropped() {
        var layout = SidebarLayout()
        layout.order[outer] = 3
        layout.setTags(["今天"], for: outer)
        layout.setStatus(.doing, for: outer)
        layout.mergedContainers = [outer, SidebarLayout.rootContainerKey]

        let changed2 = layout.dissolveRetiredItems()
        #expect(changed2)
        #expect(layout.order[outer] == nil)
        #expect(layout.tags == nil)
        #expect(layout.status == nil)
        #expect(layout.mergedContainers == [SidebarLayout.rootContainerKey])
    }

    @Test("「甲装乙、乙装甲」这种坏数据：两件都没了，装着的东西落到最外层")
    func cyclesLiftToRoot() {
        var layout = SidebarLayout()
        layout.placement[outer] = inner
        layout.placement[inner] = outer
        layout.folders.append(.init(id:"STUCK",name:"被困的",parent:outer))

        layout.dissolveRetiredItems()

        #expect(layout.folder("STUCK")?.parent == nil)
        #expect(layout.placement.isEmpty)
    }

    @Test("会话、分组、外部行一样都不认错；跑第二遍什么都不动")
    func leavesEverythingElseAloneAndIsIdempotent() {
        var layout = SidebarLayout()
        let box = layout.addFolder(name: "盒子", id: "08EF0955-843E-44B8-B6D3-D7A21424F17B")
        let lower = layout.addFolder(name: "小写", id: "0f546e7d-08ed-40b0-9a82-0fe2725a927c")
        layout.placement["22ayfk"] = box
        layout.placement["dev/abc123"] = lower
        layout.placement[external] = box
        layout.setPriority(.high, for: "22ayfk")
        let before = layout

        let changed3 = layout.dissolveRetiredItems()
        #expect(!changed3, "没有事项的布局一格都不动")
        #expect(layout == before)

        layout.placement[external] = outer
        layout.placement[outer] = box
        let changed4 = layout.dissolveRetiredItems()
        #expect(changed4)
        let once = layout
        let changed5 = layout.dissolveRetiredItems()
        #expect(!changed5)
        #expect(layout == once)
    }

    @Test("认得出事项 id 的样子：只认小写 UUID")
    func recognizesItemIDs() {
        #expect(SidebarLayout.looksLikeRetiredItemID(outer))
        #expect(!SidebarLayout.looksLikeRetiredItemID(outer.uppercased()), "分组是大写的")
        #expect(!SidebarLayout.looksLikeRetiredItemID("22ayfk"))
        #expect(!SidebarLayout.looksLikeRetiredItemID(external))
        #expect(!SidebarLayout.looksLikeRetiredItemID(""))
    }


    @Test("读旧的 workspaces.json：事项从归属名单里拿掉，树顺手收拾好")
    func decodingOldWorkspacesDropsItems() throws {
        let json = """
        {"currentID":"w","list":[{"id":"w","name":"demo","members":["22ayfk","\(outer)"],
        "layout":{"folders":[{"id":"BOX","name":"盒子","order":0,"collapsed":false}],
        "priority":{},"order":{"\(outer)":0},"placement":{"\(outer)":"BOX","\(external)":"\(outer)"},
        "collapsedItems":["\(outer)"],"itemBindings":{"\(outer)":{"cwd":"/tmp"}}}}]}
        """
        let decoded = try JSONDecoder().decode(Workspaces.self, from: Data(json.utf8))
        let workspace = decoded.list[0]
        #expect(workspace.members == ["22ayfk"])
        #expect(workspace.layout.placement == [external: "BOX"])
        #expect(workspace.layout.order[outer] == nil)
    }


    private func scratch() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-retired-\(UUID().uuidString)")
            .appendingPathComponent("web-credentials.json")
    }

    private func itemEntry(_ key: SymmetricKey) -> (id: String, box: String) {
        let keys = DerivedKeys(master: key)
        let id = keys.id(canonical: "task-item\n\(outer)")
        let plain = Data(#"{"kind":"item","id":"\#(outer)","title":"一件事","refs":[]}"#.utf8)
        return (id, keys.seal(plain, id: id)!.base64EncodedString())
    }

    @Test("盘上的事项密文原样带着走，也不会被当成一条凭据")
    func vaultKeepsRetiredEntriesOnDisk() throws {
        let url = scratch()
        let key = SymmetricKey(size: .bits256)
        let entry = itemEntry(key)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let file = #"{"version":1,"cipher":"AES-256-GCM","kdf":"HKDF-SHA256","entries":[{"id":"\#(entry.id)","box":"\#(entry.box)"}]}"#
        try file.write(to: url, atomically: true, encoding: .utf8)

        let vault = WebCredentialVault(url: url, keySource: FixedVaultKey(key), clock: { 100 })
        #expect(vault.savedKeys().isEmpty)
        vault.save(
            WebCredential(user: "a", password: "1"),
            for: WebCredentialKey(profile: nil, scheme: "https", host: "example.com", port: 443, realm: "r")
        )
        let reopened = try JSONSerialization.jsonObject(with: #require(WebCredentialVault(url:url,keySource:FixedVaultKey(key)).exportContainer())) as! [String: Any]
        let ids = (reopened["entries"] as! [[String: Any]]).map { $0["id"] as! String }
        #expect(ids.count == 2)
        #expect(ids.contains(entry.id))
    }

    @Test("别的设备同步过来的事项密文：收下不碰")
    func mergeKeepsRetiredEntries() throws {
        let key = SymmetricKey(size: .bits256)
        let entry = itemEntry(key)
        let incoming = #"{"version":1,"cipher":"AES-256-GCM","kdf":"HKDF-SHA256","entries":[{"id":"\#(entry.id)","box":"\#(entry.box)"}]}"#
        let vault = WebCredentialVault(url: scratch(), keySource: FixedVaultKey(key), clock: { 100 })

        #expect(vault.merge(remoteContainer: Data(incoming.utf8)))
        #expect(vault.savedKeys().isEmpty)
        let container = try JSONSerialization.jsonObject(with: vault.exportContainer()!) as! [String: Any]
        #expect((container["entries"] as! [[String: Any]]).count == 1)
    }
}
