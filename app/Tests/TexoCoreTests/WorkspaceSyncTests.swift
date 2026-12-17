import CryptoKit
import Foundation
import Testing
@testable import TexoCore

@Suite("Mac 工作区双向同步")
struct WorkspaceSyncTests {
    let a = WorkspaceSyncIdentity(machine: "mac-one", remoteMachines: ["two": "mac-two", "core": "remote:core"])
    let b = WorkspaceSyncIdentity(machine: "mac-two", remoteMachines: ["one": "mac-one", "core": "remote:core"])

    @Test("混合位置只解码一次仍保持相同位置、缺省位置及 ID 决胜顺序")
    func mixedPositionOrdering() {
        var layout = SidebarLayout()
        layout.order = ["a": 0, "b": 1, "c": 2, "d": 4, "e": -1]
        let base = Workspaces(list: [.init(id: "w", name: "w", layout: layout,
            members: ["a", "b", "c", "d", "e"])])
        var projection = WorkspaceSyncProjection(base, identity: a)
        for (id, position) in [("a", "C"), ("b", "A"), ("c", "A")] {
            projection.fields[WorkspaceSyncProjection.key(["session", "mac-one/" + id, "position"])] =
                try! WorkspaceSyncProjection.encoder.encode(position)
        }
        let applied = projection.applying(to: base, identity: a)
        let order = applied["w"]!.layout.order
        #expect(["b", "c", "a", "e", "d"].map { order[$0] } == [0, 1, 2, 3, 4])
        #expect(projection.applying(to: applied, identity: a) == applied)
    }

    @Test("非标准 JSON 地址不得覆盖或变成标准地址可读的新字段")
    func canonicalFieldLookupIsPreserved() {
        let base = Workspaces(list: [.init(id: "w", name: "local")])
        var projection = WorkspaceSyncProjection(base, identity: a)
        projection.fields["[\"workspace\", \"w\", \"name\"]"] = Data("\"wrong\"".utf8)
        #expect(projection.applying(to: base, identity: a)["w"]?.name == "local")
        projection.fields.removeValue(forKey: WorkspaceSyncProjection.key(["workspace", "w", "name"]))
        #expect(projection.applying(to: base, identity: a)["w"]?.name == Workspaces.firstName)
    }

    @Test("接收端重启时本地树缺少新 tab，不得把缺席发布成跨机器删除")
    func incompletePeerSnapshotDoesNotDeleteSessions() throws {
        let key = FixedVaultKey(), source = vault(key), peer = vault(key, time: 500)
        var original = original()
        for id in ["new-a", "new-b", "new-c", "new-d", "new-e"] {
            original.adopt(id, into: "w")
            original.updateLayout(of: "w") {
                $0.placement[id] = "child"
                $0.order[id] = 1
            }
        }
        let baseline = WorkspaceSyncProjection(original, identity: a)
        source.publishWorkspaces(baseline, previous: nil, writer: a.machine)
        _ = peer.merge(remoteContainer: try #require(source.exportContainer()))
        var incomplete = baseline.applying(to: Workspaces(), identity: b)
        for id in ["new-a", "new-b", "new-c", "new-d", "new-e"] {
            incomplete.forget(session: "one/" + id)
        }
        incomplete.rename("w", to: "另一次本地编辑")
        peer.publishWorkspaces(WorkspaceSyncProjection(incomplete, identity: b), previous: baseline, writer: b.machine)
        _ = source.merge(remoteContainer: try #require(peer.exportContainer()))
        let result = try #require(source.syncedWorkspaces()).applying(to: original, identity: a)
        #expect(result["w"]?.name == "另一次本地编辑")
        for id in ["new-a", "new-b", "new-c", "new-d", "new-e"] {
            #expect(result.owner(of: id) == "w")
            #expect(result["w"]?.layout.placement[id] == "child")
            #expect(result["w"]?.layout.order[id] == 1)
        }
    }

    @Test("缺席不等于删除，来源 broker 明确删除或归档仍撤回全部共享字段")
    func missingSnapshotVersusConfirmedRemoval() throws {
        let one = vault(FixedVaultKey())
        let original = original(), initial = WorkspaceSyncProjection(original, identity: a)
        one.publishWorkspaces(initial, previous: nil, writer: a.machine)
        var absent = original
        absent.forget(session: "abc123")
        let trimmed = WorkspaceSyncProjection(absent, identity: a)
        one.publishWorkspaces(trimmed, previous: initial, writer: a.machine)
        #expect(one.syncedWorkspaces() == initial)
        one.publishWorkspaces(trimmed, previous: trimmed, writer: a.machine, excludingSessions: ["mac-one/abc123"])
        #expect(one.syncedWorkspaces() == trimmed)
        let removed = one.exportContainer()
        one.publishWorkspaces(trimmed, previous: trimmed, writer: a.machine, excludingSessions: ["mac-one/abc123"])
        #expect(one.exportContainer() == removed)
    }

    @Test("来源 broker 完整清单确认离线删除，空的接收端清单不能删除别台会话")
    func completeSourceInventoryIsScopedToItsMachine() throws {
        let one = vault(FixedVaultKey()), initial = WorkspaceSyncProjection(original(), identity: a)
        one.publishWorkspaces(initial, previous: nil, writer: a.machine)
        one.publishWorkspaces(initial, previous: initial, writer: b.machine, sourceSessions: [])
        #expect(one.syncedWorkspaces() == initial)
        one.publishWorkspaces(initial, previous: initial, writer: a.machine, sourceSessions: ["mac-one/abc123"])
        #expect(one.syncedWorkspaces() == initial)
        one.publishWorkspaces(initial, previous: initial, writer: a.machine, sourceSessions: [])
        #expect(one.syncedWorkspaces()?.containsSession("abc123", identity: a) == false)
        let deleted = one.exportContainer()
        one.publishWorkspaces(initial, previous: initial, writer: a.machine, sourceSessions: [])
        #expect(one.exportContainer() == deleted)
    }

    @Test("另一台 Mac 迟到的远端自动认领不能覆盖创建工作区，双向交换均收敛", arguments: [false, true])
    func remoteCreationVersusAutomaticAdoption(responseFirst: Bool) throws {
        let key = FixedVaultKey(), one = vault(key), two = vault(key, time: 200)
        let initial = Workspaces(list: [.init(id: "proton", name: "proton"), .init(id: "demo", name: "demo")])
        let before = WorkspaceSyncProjection(initial, identity: a)
        one.publishWorkspaces(before, previous: nil, writer: a.machine)
        _ = two.merge(remoteContainer: try #require(one.exportContainer()))

        var source = initial
        source.adopt("core/wnb4wh", into: "proton")
        source.updateLayout(of: "proton") { $0.order["core/wnb4wh"] = 0; $0.setTemporary(true, for: "core/wnb4wh") }
        let adopted = WorkspaceSyncProjection(source, identity: a)
        if !responseFirst {
            one.publishWorkspaces(adopted, previous: before, writer: a.machine,
                automaticallyAdopting: ["remote:core/wnb4wh"])
        }
        // All placement values can be identical to the preceding broadcast.
        one.publishWorkspaces(adopted, previous: responseFirst ? before : adopted, writer: a.machine,
            placingSessions: ["remote:core/wnb4wh"])

        var peer = initial
        let peerIdentity = WorkspaceSyncIdentity(machine: b.machine, remoteMachines: ["worker-node": "remote:core"])
        peer.adopt("worker-node/wnb4wh", into: "demo")
        two.publishWorkspaces(WorkspaceSyncProjection(peer, identity: peerIdentity), previous: before, writer: b.machine,
            automaticallyAdopting: ["remote:core/wnb4wh"])
        let sourceContainer = try #require(one.exportContainer()), peerContainer = try #require(two.exportContainer())
        _ = one.merge(remoteContainer: peerContainer)
        _ = two.merge(remoteContainer: sourceContainer)
        for v in [one, two] {
            let result = try #require(v.syncedWorkspaces()).applying(to: initial, identity: a)
            #expect(result.owner(of: "core/wnb4wh") == "proton")
            #expect(result["proton"]?.layout.isTemporary("core/wnb4wh") == true)
            #expect(result["proton"]?.layout.order["core/wnb4wh"] == 0)
        }
        #expect(one.syncedWorkspaces() == two.syncedWorkspaces())
    }

    @Test("把自动认领的 tab 放进分组后，迟到的自动认领不搬走它；重复收集和重载不抬高自动时间")
    func groupingAnAutomaticallyAdoptedTab() throws {
        let key = FixedVaultKey(), two = vault(key, time: 500)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("auto-layout-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("vault.json")
        var one = WebCredentialVault(url: url, keySource: key, clock: { 100 })
        var source = Workspaces(list: [.init(id: "proton", name: "proton"), .init(id: "demo", name: "demo")])
        let before = WorkspaceSyncProjection(source, identity: a)
        one.publishWorkspaces(before, previous: nil, writer: a.machine)
        _ = two.merge(remoteContainer: try #require(one.exportContainer()))
        var peer = source
        source.adopt("core/session", into: "proton")
        let automatic = WorkspaceSyncProjection(source, identity: a)
        one.publishWorkspaces(automatic, previous: before, writer: a.machine,
            automaticallyAdopting: ["remote:core/session"])
        let seeded = try #require(one.exportContainer())
        one = WebCredentialVault(url: url, keySource: key, clock: { 1000 })
        one.publishWorkspaces(automatic, previous: automatic, writer: a.machine)
        #expect(one.exportContainer() == seeded)
        source.updateLayout(of: "proton") {
            $0.addFolder(name: "项目", id: "project")
            $0.placement["core/session"] = "project"
        }
        one.publishWorkspaces(WorkspaceSyncProjection(source, identity: a), previous: automatic, writer: a.machine)
        peer.adopt("core/session", into: "demo")
        two.publishWorkspaces(WorkspaceSyncProjection(peer, identity: b), previous: before, writer: b.machine,
            automaticallyAdopting: ["remote:core/session"])
        _ = one.merge(remoteContainer: try #require(two.exportContainer()))
        let result = try #require(one.syncedWorkspaces()).applying(to: source, identity: a)
        #expect(result.owner(of: "core/session") == "proton")
        #expect(result["proton"]?.layout.placement["core/session"] == "project")
    }

    @Test("自动认领只填空，不覆盖已有归属或墓碑，同时保留无关编辑与后续手动移动")
    func automaticAdoptionOnlySeedsMissingFields() throws {
        let key = FixedVaultKey(), one = vault(key)
        var initial = Workspaces(list: [.init(id: "proton", name: "proton"), .init(id: "demo", name: "demo")])
        initial.adopt("core/session", into: "proton")
        initial.updateLayout(of: "proton") {
            $0.addFolder(name: "项目", id: "project")
            $0.placement["core/session"] = "project"
            $0.setTags(["创建标签"], for: "core/session")
        }
        let original = WorkspaceSyncProjection(initial, identity: a)
        one.publishWorkspaces(original, previous: nil, writer: a.machine)
        var stale = Workspaces(list: [.init(id: "proton", name: "proton"), .init(id: "demo", name: "demo")])
        let before = WorkspaceSyncProjection(stale, identity: a)
        stale.adopt("core/session", into: "demo")
        stale.rename("demo", to: "改名")
        let automatic = WorkspaceSyncProjection(stale, identity: a)
        one.publishWorkspaces(automatic, previous: before, writer: a.machine,
            automaticallyAdopting: ["remote:core/session"])
        let received = try #require(one.syncedWorkspaces()).applying(to: stale, identity: a)
        #expect(received.owner(of: "core/session") == "proton")
        #expect(received["proton"]?.layout.placement["core/session"] == "project")
        #expect(received["proton"]?.layout.tags(of: "core/session") == ["创建标签"])
        #expect(received["demo"]?.name == "改名")

        var moved = received
        moved.move(session: "core/session", to: "demo")
        let movedProjection = WorkspaceSyncProjection(moved, identity: a)
        one.publishWorkspaces(movedProjection, previous: WorkspaceSyncProjection(received, identity: a), writer: a.machine)
        #expect(one.syncedWorkspaces()?.applying(to: moved, identity: a).owner(of: "core/session") == "demo")
        one.publishWorkspaces(before, previous: movedProjection, writer: a.machine,
            excludingSessions: ["remote:core/session"])
        one.publishWorkspaces(automatic, previous: before, writer: a.machine,
            automaticallyAdopting: ["remote:core/session"])
        #expect(one.syncedWorkspaces()?.applying(to: stale, identity: a).owner(of: "core/session") == nil)
    }

    @Test("大布局加密前压缩，字段、墓碑和逻辑时间完整往返")
    func compression() throws {
        var record = WorkspaceSyncRecord()
        for n in 0..<1800 {
            record.fields[WorkspaceSyncProjection.key(["session", "mac-one/session-\(n)", "workspace"])] =
                .init(value: n % 13 == 0 ? nil : Data("\"shared-workspace\"".utf8), time: 100, writer: "mac-one")
        }
        let plain = try #require(record.vaultData(compress: false))
        let packed = try #require(record.vaultData(compress: true))
        #expect(packed.count < plain.count / 3)
        #expect(WebCredentialVault.kind(of: packed) == VaultEnvelope.compressedWorkspaceLayout)
        #expect(WorkspaceSyncRecord.fromVault(packed, kind: VaultEnvelope.compressedWorkspaceLayout) == record)
        #expect(WorkspaceSyncRecord.fromVault(plain, kind: VaultEnvelope.workspaceLayout) == record)
    }

    @Test("拒绝损坏压缩载荷、伪造尺寸和超出解压上限的数据")
    func invalidCompression() throws {
        for size in [0, -1, 16 * 1024 * 1024 + 1, 100] {
            let invalid = try WorkspaceSyncProjection.encoder.encode(CompressedWorkspaceSyncRecord(size: size, payload: Data("broken".utf8)))
            #expect(WorkspaceSyncRecord.fromVault(invalid, kind: VaultEnvelope.compressedWorkspaceLayout) == nil)
        }
        var record = WorkspaceSyncRecord()
        for n in 0..<300 { record.fields["field-\(n)"] = .init(value: Data(repeating: 97, count: 30), time: 10, writer: "a") }
        let packed = try #require(record.vaultData(compress: true))
        var wire = try JSONDecoder().decode(CompressedWorkspaceSyncRecord.self, from: packed)
        wire.size -= 1
        #expect(WorkspaceSyncRecord.fromVault(try WorkspaceSyncProjection.encoder.encode(wire), kind: wire.kind) == nil)
    }

    @Test("旧 Mac 未声明支持时保留原格式，两边支持后压缩且布局收敛")
    func compressionNegotiation() throws {
        let key = FixedVaultKey(), one = vault(key), two = vault(key)
        one.putRemote(.init(name: "one", host: "one.local", texoHome: nil, auto: false,
            relayName: "mac-one", desktop: true, workspaceCompression: true))
        one.putRemote(.init(name: "two", host: "two.local", texoHome: nil, auto: false,
            relayName: "mac-two", desktop: true))
        var layout = original()
        for n in 0..<1200 { _ = layout.adopt("session-\(n)", into: "w") }
        let before = WorkspaceSyncProjection(layout, identity: a)
        one.publishWorkspaces(before, previous: nil, writer: "mac-one")
        let keys = DerivedKeys(master: try #require(key.vaultKey()))
        func kind(_ v: WebCredentialVault) throws -> String {
            struct Container: Decodable {
                struct Entry: Decodable { var id: String; var box: String }
                var entries: [Entry]
            }
            let file = try JSONDecoder().decode(Container.self, from: #require(v.exportContainer()))
            let entry = try #require(file.entries.first { $0.id == keys.id(canonical: WorkspaceSyncRecord.canonical) })
            let box = try #require(Data(base64Encoded: entry.box))
            let plain = try #require(keys.openRaw(box: box, id: entry.id))
            return WebCredentialVault.kind(of: plain)
        }
        #expect(try kind(one) == VaultEnvelope.workspaceLayout)
        one.putRemote(.init(name: "two", host: "two.local", texoHome: nil, auto: false,
            relayName: "mac-two", desktop: true, workspaceCompression: true))
        layout.rename("w", to: "升级后改名")
        one.publishWorkspaces(WorkspaceSyncProjection(layout, identity: a), previous: before, writer: "mac-one")
        #expect(try kind(one) == VaultEnvelope.compressedWorkspaceLayout)
        _ = two.merge(remoteContainer: try #require(one.exportContainer()))
        #expect(two.syncedWorkspaces() == one.syncedWorkspaces())
        _ = one.merge(remoteContainer: try #require(two.exportContainer()))
        #expect(one.syncedWorkspaces() == two.syncedWorkspaces())
        #expect(try kind(two) == VaultEnvelope.compressedWorkspaceLayout)
    }

    @Test("归档撤回共享字段，收到旧布局仍保留本机位置和标记，恢复后重新同步")
    func archives() throws {
        let key = FixedVaultKey(), one = vault(key), two = vault(key)
        let original = original()
        let initial = WorkspaceSyncProjection(original, identity: a)
        one.publishWorkspaces(initial, previous: nil, writer: a.machine)
        let stale = try #require(one.exportContainer())
        let archived: Set<String> = ["abc123"]
        let trimmed = WorkspaceSyncProjection(original, identity: a, excludingSessions: archived)
        #expect(trimmed.fields.keys.allSatisfy { !WorkspaceSyncProjection.path($0).contains("mac-one/abc123") })
        one.publishWorkspaces(trimmed, previous: initial, writer: a.machine,
            excludingSessions: ["mac-one/abc123"])
        _ = two.merge(remoteContainer: try #require(one.exportContainer()))
        _ = two.merge(remoteContainer: stale)
        let received = try #require(two.syncedWorkspaces())
        #expect(received == trimmed)
        let kept = received.applying(to: original, identity: a, preservingSessions: archived)
        #expect(kept.owner(of: "abc123") == "w")
        #expect(kept["w"]?.layout.placement["abc123"] == "child")
        #expect(kept["w"]?.layout.notes?["abc123"] == original["w"]?.layout.notes?["abc123"])
        #expect(kept["w"]?.layout.priority["abc123"] == .high)
        let target = received.applying(to: Workspaces(), identity: b)
        #expect(target.owner(of: "one/abc123") == nil)
        one.publishWorkspaces(WorkspaceSyncProjection(kept, identity: a), previous: trimmed, writer: a.machine)
        _ = two.merge(remoteContainer: try #require(one.exportContainer()))
        #expect(two.syncedWorkspaces()?.applying(to: target, identity: b).owner(of: "one/abc123") == "w")
    }

    @Test("无旧基线和旧接收端重新认领时，来源机器仍撤回归档且空跑不重写墓碑")
    func archiveAuthority() throws {
        let key = FixedVaultKey(), one = vault(key), two = vault(key)
        let initial = WorkspaceSyncProjection(original(), identity: a)
        one.publishWorkspaces(initial, previous: nil, writer: a.machine)
        let trimmed = WorkspaceSyncProjection(original(), identity: a, excludingSessions: ["abc123"])
        one.publishWorkspaces(trimmed, previous: nil, writer: a.machine, excludingSessions: ["mac-one/abc123"])
        #expect(one.syncedWorkspaces() == trimmed)
        let unchanged = one.exportContainer()
        one.publishWorkspaces(trimmed, previous: nil, writer: a.machine, excludingSessions: ["mac-one/abc123"])
        #expect(one.exportContainer() == unchanged)
        _ = two.merge(remoteContainer: try #require(one.exportContainer()))
        two.publishWorkspaces(initial, previous: trimmed, writer: b.machine)
        _ = one.merge(remoteContainer: try #require(two.exportContainer()))
        #expect(one.syncedWorkspaces() != trimmed)
        one.publishWorkspaces(trimmed, previous: trimmed, writer: a.machine, excludingSessions: ["mac-one/abc123"])
        #expect(one.syncedWorkspaces() == trimmed)
    }

    @Test("第一轮同步前从 broker 账本读取归档 ID，兼容旧字段和空文件")
    func archiveFlags() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("archives-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        try Data(#"{"sessions":[{"id":"old"},{"id":"active","archived":false},{"id":"archived","archived":true}]}"#.utf8).write(to: state)
        #expect(ArchiveSessions.ids(root: root.path) == ["archived"])
        try Data("broken".utf8).write(to: state)
        #expect(ArchiveSessions.ids(root: root.path).isEmpty)
    }

    func vault(_ key: FixedVaultKey, time: Double = 100) -> WebCredentialVault {
        WebCredentialVault(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("workspace-sync-\(UUID())/vault.json"),
            keySource: key, clock: { time }
        )
    }

    @Test("标签颜色逐标签同步，并发改色保留双方，恢复灰色不会被旧数据复活")
    func tagColors() throws {
        let key = FixedVaultKey(), one = vault(key), two = vault(key)
        var source = original()
        source.updateLayout(of: "w") { $0.setTagColor(.blue, for: "tag") }
        let before = WorkspaceSyncProjection(source, identity: a)
        one.publishWorkspaces(before, previous: nil, writer: a.machine)
        _ = two.merge(remoteContainer: try #require(one.exportContainer()))
        let remote = try #require(two.syncedWorkspaces()).applying(to: Workspaces(), identity: b)
        #expect(remote["w"]?.layout.tagColor("tag") == .blue)
        #expect(remote["w"]?.layout.tags(of: "one/abc123") == ["tag"])
        var other = remote
        source.updateLayout(of: "w") { $0.setTagColor(.red, for: "tag") }
        other.updateLayout(of: "w") { $0.setTagColor(.green, for: "另一个/标签") }
        one.publishWorkspaces(WorkspaceSyncProjection(source, identity: a), previous: before, writer: a.machine)
        two.publishWorkspaces(WorkspaceSyncProjection(other, identity: b),
            previous: WorkspaceSyncProjection(remote, identity: b), writer: b.machine)
        _ = one.merge(remoteContainer: try #require(two.exportContainer()))
        let merged = try #require(one.syncedWorkspaces()).applying(to: source, identity: a)
        #expect(merged["w"]?.layout.tagColor("tag") == .red)
        #expect(merged["w"]?.layout.tagColor("另一个/标签") == .green)
        let stale = try #require(one.exportContainer())
        var reset = merged
        reset.updateLayout(of: "w") { $0.setTagColor(nil, for: "tag") }
        one.publishWorkspaces(WorkspaceSyncProjection(reset, identity: a),
            previous: WorkspaceSyncProjection(merged, identity: a), writer: a.machine)
        _ = one.merge(remoteContainer: stale)
        let restored = try #require(one.syncedWorkspaces()).applying(to: merged, identity: a)
        #expect(restored["w"]?.layout.tagColor("tag") == nil)
        #expect(restored["w"]?.layout.tagColor("另一个/标签") == .green)
    }

    func original() -> Workspaces {
        var layout = SidebarLayout()
        layout.folders = [
            .init(id: "project", name: "项目", order: 1, cwd: "/Users/one/project"),
            .init(id: "child", name: "实现", parent: "project", order: 2),
        ]
        layout.placement = ["abc123": "child", "core/def456": "project"]
        layout.order = ["abc123": 4]
        layout.setTags(["tag"], for: "abc123")
        layout.setStatus(.doing, for: "abc123")
        layout.setPriority(.high, for: "abc123")
        layout.setNote("继续修复", for: "abc123", at: 10)
        layout.mergedContainers = [SidebarLayout.rootContainerKey, "project"]
        return Workspaces(list: [Workspace(id: "w", name: "工作", layout: layout,
            members: ["abc123", "core/def456"], cwd: "/Users/one/work")])
    }

    @Test("另一台得到空分组、嵌套、排序、会话归属和标记；本机会话转换为远端")
    func receive() {
        let result = WorkspaceSyncProjection(original(), identity: a).applying(to: Workspaces(), identity: b)
        #expect(result.list.map(\.id) == ["w"])
        #expect(result.current.name == "工作")
        #expect(result.current.members == ["one/abc123", "core/def456"])
        #expect(result.current.layout.folder("child")?.parent == "project")
        #expect(result.current.layout.placement["one/abc123"] == "child")
        #expect(result.current.layout.order["one/abc123"] == 4)
        #expect(result.current.layout.priorityOf("one/abc123") == .high)
        #expect(result.current.layout.tags(of: "one/abc123") == ["tag"])
        #expect(result.current.layout.noteText(of: "one/abc123") == "继续修复")
        #expect(result.current.layout.statusOf("one/abc123") == .doing)
        #expect(result.current.layout.mergedContainers == ["", "project"])
    }

    @Test("目录按机器转换，远端路径不会成为另一台的本机 cwd")
    func paths() {
        let received = WorkspaceSyncProjection(original(), identity: a).applying(to: Workspaces(), identity: b)
        #expect(received.current.cwd == nil)
        #expect(received.current.remoteCwds?["one"] == "/Users/one/work")
        #expect(received.current.layout.folder("project")?.cwd == nil)
        #expect(received.current.layout.folder("project")?.remoteCwds?["one"] == "/Users/one/project")
        let roundtrip = WorkspaceSyncProjection(received, identity: b).applying(to: original(), identity: a)
        #expect(roundtrip.current.cwd == "/Users/one/work")
        #expect(roundtrip.current.members == original().current.members)
        #expect(WorkspaceSyncProjection(received, identity: b) == WorkspaceSyncProjection(original(), identity: a))
    }

    @Test("未知远端目录往返不会增加占位前缀或重复绑定")
    func unresolvedDirectoryRoundTrips() {
        for identity in [a, WorkspaceSyncIdentity(machine: "mac-two")] {
            var layout = SidebarLayout()
            layout.folders = [.init(id: "group", name: "group", remoteCwds: ["@unknown-machine": "/srv/group"])]
            var value = Workspaces(list: [.init(id: "w", name: "w", layout: layout,
                remoteCwds: ["@unknown-machine": "/srv/work", "core": "/srv/core"])])
            let initial = WorkspaceSyncProjection(value, identity: identity)
            for _ in 0..<40 {
                value = WorkspaceSyncProjection(value, identity: identity).applying(to: value, identity: identity)
                #expect(WorkspaceSyncProjection(value, identity: identity) == initial)
                #expect(value.current.remoteCwds?.count == 2)
                #expect(value.current.layout.folder("group")?.remoteCwds == ["@unknown-machine": "/srv/group"])
            }
        }
    }

    @Test("旧目录的重复占位前缀归一，正常机器与本机目录保持隔离")
    func repairsRepeatedDirectoryPlaceholders() {
        var layout = SidebarLayout()
        layout.folders = [.init(id: "group", name: "group", cwd: "/Users/one/group",
            remoteCwds: ["@unknown-machine": "/srv/group", "@@unknown-machine": "/srv/group"])]
        let value = Workspaces(list: [.init(id: "w", name: "w", layout: layout, cwd: "/Users/one/work",
            remoteCwds: ["@unknown-machine": "/srv/work", "@@unknown-machine": "/srv/work",
                "@@@@@@@@unknown-machine": "/srv/work", "core": "/srv/core"])])
        let projection = WorkspaceSyncProjection(value, identity: a)
        let result = projection.applying(to: value, identity: a)
        #expect(result.current.cwd == value.current.cwd)
        #expect(result.current.remoteCwds == ["@unknown-machine": "/srv/work", "core": "/srv/core"])
        #expect(result.current.layout.folder("group")?.remoteCwds == ["@unknown-machine": "/srv/group"])
        #expect(result.current.layout.folder("group")?.cwd == "/Users/one/group")
        #expect(WorkspaceSyncProjection(result, identity: a) == projection)
        var pollutedWire = projection
        pollutedWire.fields[WorkspaceSyncProjection.key(["workspace", "w", "cwd", "@@unknown-machine"])] = Data("\"/stale\"".utf8)
        pollutedWire.fields[WorkspaceSyncProjection.key(["folder", "group", "cwd", "@unknown-machine"])] = Data("\"/stale\"".utf8)
        #expect(pollutedWire.applying(to: value, identity: a) == result)
    }

    @Test("两边编辑不同字段合并且空跑收敛")
    func concurrent() {
        let key = FixedVaultKey(), one = vault(key), two = vault(key)
        let initial = WorkspaceSyncProjection(original(), identity: a)
        one.publishWorkspaces(initial, previous: nil, writer: a.machine)
        _ = two.merge(remoteContainer: one.exportContainer()!)
        var left = original()
        left.rename("w", to: "新的名称")
        var right = initial.applying(to: Workspaces(), identity: b)
        right.updateLayout(of: "w") { $0.rename("child", to: "另一台的分组") }
        one.publishWorkspaces(WorkspaceSyncProjection(left, identity: a), previous: initial, writer: a.machine)
        two.publishWorkspaces(WorkspaceSyncProjection(right, identity: b), previous: initial, writer: b.machine)
        _ = one.merge(remoteContainer: two.exportContainer()!)
        _ = two.merge(remoteContainer: one.exportContainer()!)
        let merged = two.syncedWorkspaces()!.applying(to: right, identity: b)
        #expect(merged.current.name == "新的名称")
        #expect(merged.current.layout.folder("child")?.name == "另一台的分组")
        #expect(one.syncedWorkspaces() == two.syncedWorkspaces())
        _ = one.merge(remoteContainer: two.exportContainer()!)
        #expect(one.exportContainer() == two.exportContainer())
        let bytes = one.exportContainer()
        one.publishWorkspaces(one.syncedWorkspaces()!, previous: one.syncedWorkspaces(), writer: a.machine)
        #expect(one.exportContainer() == bytes)
    }

    @Test("分组和工作区删除留墓碑；重启及旧快照不会复活")
    func deletion() {
        let key = FixedVaultKey(), one = vault(key), stale = vault(key)
        var workspaces = original()
        _ = workspaces.add(name: "保留")
        let initial = WorkspaceSyncProjection(workspaces, identity: a)
        one.publishWorkspaces(initial, previous: nil, writer: a.machine)
        _ = stale.merge(remoteContainer: one.exportContainer()!)
        let removed = workspaces.remove("w")
        #expect(removed)
        one.publishWorkspaces(WorkspaceSyncProjection(workspaces, identity: a), previous: initial, writer: a.machine)
        let before = one.syncedWorkspaces()
        _ = one.merge(remoteContainer: stale.exportContainer()!)
        one.publishWorkspaces(initial, previous: nil, writer: a.machine)
        #expect(one.syncedWorkspaces() == before)
        let merged = before!.applying(to: original(), identity: a)
        #expect(merged["w"] == nil)
        #expect(merged.list.count == 1)
        #expect(merged.current.members.contains("abc123"))
    }

    @Test("相同原始会话 ID 在两台 Mac 上仍是两个会话")
    func collisions() {
        let key = FixedVaultKey(), one = vault(key), two = vault(key)
        let first = WorkspaceSyncProjection(original(), identity: a)
        one.publishWorkspaces(first, previous: nil, writer: a.machine)
        _ = two.merge(remoteContainer: one.exportContainer()!)
        var right = first.applying(to: Workspaces(), identity: b)
        _ = right.adopt("abc123")
        two.publishWorkspaces(WorkspaceSyncProjection(right, identity: b), previous: first, writer: b.machine)
        _ = one.merge(remoteContainer: two.exportContainer()!)
        let result = one.syncedWorkspaces()!.applying(to: original(), identity: a)
        #expect(result.current.members.contains("abc123"))
        #expect(result.current.members.contains("two/abc123"))
    }

    @Test("当前工作区和折叠、右栏保持本机状态，外部 app 行保留")
    func presentation() {
        var local = original()
        _ = local.add(name: "本机选中的")
        let selected = local.currentID
        local.updateLayout(of: "w") { layout in
            layout.toggleCollapsed("project")
            layout.rightPane = "abc123"
            layout.rightPaneFraction = 0.3
            layout.placement["claude:external"] = "project"
            layout.setTags(["local"], for: "claude:external")
        }
        let incoming = WorkspaceSyncProjection(local, identity: a)
        let updated = incoming.applying(to: local, identity: a)
        #expect(updated.currentID == selected)
        #expect(updated["w"]?.layout.folder("project")?.collapsed == true)
        #expect(updated["w"]?.layout.rightPane == "abc123")
        #expect(updated["w"]?.layout.placement["claude:external"] == "project")
        #expect(updated["w"]?.layout.tags(of: "claude:external") == ["local"])
    }

    @Test("尚未收到远端登记也不丢会话归属，登记后可还原")
    func placeholder() {
        let initial = WorkspaceSyncProjection(original(), identity: a)
        let unknown = WorkspaceSyncIdentity(machine: "mac-two")
        let pending = initial.applying(to: Workspaces(), identity: unknown)
        #expect(pending.current.members.contains("@mac-one/abc123"))
        #expect(WorkspaceSyncProjection(pending, identity: unknown) == initial)
        let resolved = initial.applying(to: pending, identity: b)
        #expect(resolved.current.members.contains("one/abc123"))
        #expect(!resolved.current.members.contains("@mac-one/abc123"))
    }

    @Test("登录换密钥后布局与旧侧边栏快照都能解开")
    func rekey() {
        let accountKey = FixedVaultKey()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-rekey-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceKey = FileVaultKey(root: root.path)
        let one = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: sourceKey)
        one.publishWorkspaces(WorkspaceSyncProjection(original(), identity: a), previous: nil, writer: a.machine)
        one.publishSidebars([SyncedSidebar(machine: "source", machineName: "Source", workspace: "w",
            workspaceName: "工作", current: true, nodes: [])], from: "source")
        #expect(one.rekey(to: accountKey.vaultKey()!))
        let two = vault(accountKey)
        #expect(two.merge(remoteContainer: one.exportContainer()!))
        #expect(two.syncedWorkspaces() == one.syncedWorkspaces())
        #expect(two.syncedSidebars(excluding: "other").count == 1)
    }

    @Test("同时新增的工作区与空分组全部保留，跨工作区移动不重影")
    func additionsAndMove() {
        let key = FixedVaultKey(), one = vault(key), two = vault(key)
        let initial = WorkspaceSyncProjection(original(), identity: a)
        one.publishWorkspaces(initial, previous: nil, writer: a.machine)
        _ = two.merge(remoteContainer: one.exportContainer()!)
        var left = original(), right = initial.applying(to: Workspaces(), identity: b)
        let second = left.add(name: "第二")
        left.move(folder: "project", to: second)
        let third = right.add(name: "第三")
        right.updateLayout(of: third) { $0.folders.append(.init(id: "empty", name: "空分组")) }
        one.publishWorkspaces(WorkspaceSyncProjection(left, identity: a), previous: initial, writer: a.machine)
        two.publishWorkspaces(WorkspaceSyncProjection(right, identity: b), previous: initial, writer: b.machine)
        _ = one.merge(remoteContainer: two.exportContainer()!)
        let result = one.syncedWorkspaces()!.applying(to: left, identity: a)
        #expect(result.list.count == 3)
        #expect(result.owner(ofFolder: "project") == second)
        #expect(result.owner(of: "abc123") == second)
        #expect(result[third]?.layout.folder("empty") != nil)
    }
    @Test("旧版机器的快照可导入工作区层级，重导不复活删除字段")
    func legacySnapshots() {
        let legacy = WorkspaceSyncProjection.legacy([
            SyncedSidebar(machine: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", machineName: "旧 Mac",
                workspace: "old", workspaceName: "旧工作区", current: true, order: 2, nodes: [
                    .init(isFolder: true, id: "parent", name: "父分组", depth: 0),
                    .init(isFolder: true, id: "child", name: "子分组", depth: 1),
                    .init(isFolder: false, id: "abc123", name: "Agent", depth: 2),
                    .init(isFolder: true, id: "empty", name: "空分组", depth: 0),
                ])
        ], remotes: [:])
        let identity = WorkspaceSyncIdentity(machine: "mac-two", remoteMachines: ["oldMac": "mac-aaaaaaaabbbb"])
        let received = legacy.applying(to: Workspaces(), identity: identity)
        #expect(received.current.name == "旧工作区")
        #expect(received.current.layout.folder("child")?.parent == "parent")
        #expect(received.current.layout.folder("empty")?.parent == nil)
        #expect(received.current.layout.placement["oldMac/abc123"] == "child")
        let one = vault(FixedVaultKey())
        one.publishWorkspaces(legacy, previous: nil, writer: "legacy")
        var edited = received
        edited.updateLayout(of: "old") { _ = $0.removeFolder("child") }
        let projection = WorkspaceSyncProjection(edited, identity: identity)
        one.publishWorkspaces(projection, previous: WorkspaceSyncProjection(received, identity: identity), writer: "mac-two")
        one.publishWorkspaces(legacy, previous: nil, writer: "legacy")
        #expect(one.syncedWorkspaces()!.applying(to: edited, identity: identity).current.layout.folder("child") == nil)
    }

    @Test("同一字段的并发冲突确定性收敛，重启不会丢墓碑")
    func deterministicConflictAndReload() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-persist-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let key = FixedVaultKey()
        let one = WebCredentialVault(url: root.appendingPathComponent("one.json"), keySource: key, clock: { 100 })
        let two = WebCredentialVault(url: root.appendingPathComponent("two.json"), keySource: key, clock: { 100 })
        let initial = WorkspaceSyncProjection(original(), identity: a)
        one.publishWorkspaces(initial, previous: nil, writer: a.machine)
        _ = two.merge(remoteContainer: one.exportContainer()!)
        var left = original(), right = original()
        left.rename("w", to: "左边")
        right.rename("w", to: "右边")
        one.publishWorkspaces(WorkspaceSyncProjection(left, identity: a), previous: initial, writer: a.machine)
        two.publishWorkspaces(WorkspaceSyncProjection(right, identity: a), previous: initial, writer: b.machine)
        let l = one.exportContainer()!, r = two.exportContainer()!
        _ = one.merge(remoteContainer: r)
        _ = two.merge(remoteContainer: l)
        #expect(one.syncedWorkspaces() == two.syncedWorkspaces())
        #expect(one.syncedWorkspaces()!.applying(to: left, identity: a).current.name == "右边")
        let reopened = WebCredentialVault(url: root.appendingPathComponent("one.json"), keySource: key)
        #expect(reopened.syncedWorkspaces() == one.syncedWorkspaces())
    }

    @Test("并发形成的父子循环会拆开；删除中的新会话落到剩余工作区")
    func parentCycleAndOrphan() {
        var original = original()
        _ = original.add(name: "保留")
        let initial = WorkspaceSyncProjection(original, identity: a)
        var fields = initial.fields
        fields[WorkspaceSyncProjection.key(["folder", "project", "parent"])] = try! JSONEncoder().encode("child")
        let fixed = WorkspaceSyncProjection(fields: fields).applying(to: original, identity: a)
        let parent = fixed["w"]!.layout.folder("project")!
        let child = fixed["w"]!.layout.folder("child")!
        #expect(parent.parent == nil || child.parent == nil)
        fields.removeValue(forKey: WorkspaceSyncProjection.key(["workspace", "w", "name"]))
        let result = WorkspaceSyncProjection(fields: fields).applying(to: original, identity: a)
        #expect(result["w"] == nil)
        #expect(result.current.members.contains("abc123"))
    }

    @Test("新机器的空默认工作区不制造副本，只有分组的工作区正常共享")
    func emptyDefault() {
        let empty = Workspaces()
        #expect(WorkspaceSyncProjection(empty, identity: a).fields.isEmpty)
        var withFolder = empty
        withFolder.updateLayout(of: withFolder.currentID) { $0.folders.append(.init(id: "empty-group", name: "空组")) }
        let projection = WorkspaceSyncProjection(withFolder, identity: a)
        let received = projection.applying(to: Workspaces(), identity: b)
        #expect(received.current.id == empty.current.id)
        #expect(received.current.layout.folder("empty-group") != nil)
    }

    @Test("两边同时删掉不同的最后候选工作区也保留同一个默认工作区")
    func concurrentLastDeletion() {
        let key = FixedVaultKey(), one = vault(key), two = vault(key)
        var initial = Workspaces(list: [.init(id: "first", name: "一"), .init(id: "second", name: "二")])
        let before = WorkspaceSyncProjection(initial, identity: a)
        one.publishWorkspaces(before, previous: nil, writer: a.machine)
        _ = two.merge(remoteContainer: one.exportContainer()!)
        var other = initial
        _ = initial.remove("first")
        _ = other.remove("second")
        one.publishWorkspaces(WorkspaceSyncProjection(initial, identity: a), previous: before, writer: a.machine)
        two.publishWorkspaces(WorkspaceSyncProjection(other, identity: b), previous: before, writer: b.machine)
        _ = one.merge(remoteContainer: two.exportContainer()!)
        _ = two.merge(remoteContainer: one.exportContainer()!)
        let left = one.syncedWorkspaces()!.applying(to: initial, identity: a)
        let right = two.syncedWorkspaces()!.applying(to: other, identity: b)
        #expect(left.list.count == 1)
        #expect(left.current.id == right.current.id)
        #expect(left.current.name == Workspaces.firstName)
    }

}
