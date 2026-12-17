import Foundation
import Testing
@testable import TexoCore

@Suite("Layout migration namespace isolation",.serialized)
struct LayoutNamespaceTests {
    @Test func customIdentityNeverResolvesOrReadsTheDefaultLegacySource() throws {
        let root=URL(fileURLWithPath:"/tmp").appendingPathComponent("texo-layout-ns-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        let legacy=root.appendingPathComponent("private-legacy"),sentinel=Data("private sentinel layout".utf8)
        try sentinel.write(to:legacy)
        let home=root.appendingPathComponent("home"),custom=root.appendingPathComponent("account-b")
        var resolutions=0
        let copied=SidebarLayoutStore.migrateIfNeeded(to:custom.appendingPathComponent("layout.json"),environment:["HOME":home.path,"TEXO_HOME":custom.path],defaultLegacy:{resolutions += 1;return legacy})
        #expect(!copied);#expect(resolutions == 0)
        #expect(!FileManager.default.fileExists(atPath:custom.appendingPathComponent("layout.json").path))
        #expect(try Data(contentsOf:legacy) == sentinel)
        // Positive/negative control uses only the private sentinel: the implicit
        // default identity still resolves and copies through the actual store.
        let normal=home.appendingPathComponent(".texo/layout.json")
        #expect(SidebarLayoutStore.migrateIfNeeded(to:normal,environment:["HOME":home.path],defaultLegacy:{resolutions += 1;return legacy}))
        #expect(resolutions == 1);#expect(try Data(contentsOf:normal) == sentinel)
    }
    @Test func explicitImportRemainsAvailableButImplicitArbitraryDestinationDoesNot() throws {
        let root=URL(fileURLWithPath:"/tmp").appendingPathComponent("texo-layout-import-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        let legacy=root.appendingPathComponent("private-source"),target=root.appendingPathComponent("other/layout.json")
        try Data("explicit private import".utf8).write(to:legacy)
        var calls=0
        #expect(!SidebarLayoutStore.migrateIfNeeded(to:target,environment:["HOME":root.path],defaultLegacy:{calls += 1;return legacy}))
        #expect(calls == 0)
        #expect(SidebarLayoutStore.migrateIfNeeded(to:target,from:legacy,environment:["HOME":root.path,"TEXO_HOME":root.appendingPathComponent("other").path]))
        #expect(try Data(contentsOf:target) == Data(contentsOf:legacy))
    }
    @Test func configuredOtherIdentityCannotImportIntoTheDefaultDestination() throws {
        let root=URL(fileURLWithPath:"/tmp").appendingPathComponent("texo-layout-conflict-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        let home=root.appendingPathComponent("private-home"),target=home.appendingPathComponent(".texo/layout.json")
        let source=root.appendingPathComponent("private-source"),sentinel=Data("private source".utf8)
        try sentinel.write(to:source)
        var calls=0
        for custom in [root.appendingPathComponent("other").path,home.appendingPathComponent(".texo-other").path] {
            #expect(!SidebarLayoutStore.migrateIfNeeded(to:target,environment:["HOME":home.path,"TEXO_HOME":custom],defaultLegacy:{calls += 1;return source}))
        }
        #expect(calls == 0)
        #expect(!FileManager.default.fileExists(atPath:target.path))
        #expect(try Data(contentsOf:source) == sentinel)
        // Explicitly naming the original default namespace preserves its upgrade.
        #expect(SidebarLayoutStore.migrateIfNeeded(to:target,environment:["HOME":home.path,"TEXO_HOME":home.appendingPathComponent(".texo").path],defaultLegacy:{calls += 1;return source}))
        #expect(calls == 1)
        let replacement=Data("keep existing private destination".utf8)
        try replacement.write(to:target)
        #expect(!SidebarLayoutStore.migrateIfNeeded(to:target,from:source))
        #expect(try Data(contentsOf:target) == replacement)
        #expect(try Data(contentsOf:source) == sentinel)
    }
    @Test func symlinkedCustomRootDoesNotResolveAnotherIdentitysLegacyProvider() throws {
        let root=URL(fileURLWithPath:"/tmp").appendingPathComponent("texo-layout-link-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        let home=root.appendingPathComponent("home"),normal=home.appendingPathComponent(".texo"),alias=root.appendingPathComponent("custom")
        try FileManager.default.createDirectory(at:normal,withIntermediateDirectories:true)
        try FileManager.default.createSymbolicLink(at:alias,withDestinationURL:normal)
        var calls=0
        #expect(!SidebarLayoutStore.migrateIfNeeded(to:alias.appendingPathComponent("layout.json"),environment:["HOME":home.path,"TEXO_HOME":alias.path],defaultLegacy:{calls += 1;return root.appendingPathComponent("unused")}))
        #expect(calls == 0)
        #expect(!FileManager.default.fileExists(atPath:normal.appendingPathComponent("layout.json").path))
    }

}
