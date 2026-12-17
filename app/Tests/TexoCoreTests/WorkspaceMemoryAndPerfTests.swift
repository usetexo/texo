import CryptoKit
import Darwin
import Foundation
import Testing
@testable import TexoCore

@Suite("Workspace memory, autoreleasepool and O(1) incremental performance", .serialized)
struct WorkspaceMemoryAndPerfTests {
    private static func physFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return info.phys_footprint
    }

    private static func makeLargeJournalOperations(
        count: Int,
        machine: String,
        workspaceID: String = "w-main"
    ) -> [WorkspaceOperation] {
        var ops: [WorkspaceOperation] = []
        ops.reserveCapacity(count + 2)
        ops.append(WorkspaceOperation(
            id: "op-ws-seed",
            actor: machine,
            counter: 1,
            intent: "edit",
            changes: [
                .init(["workspace", workspaceID, "name"], Data("\"Main\"".utf8)),
                .init(["folder", "f-main", "workspace"], Data("\"\(workspaceID)\"".utf8)),
                .init(["folder", "f-main", "name"], Data("\"Inbox\"".utf8)),
                .init(["folder", "f-main", "order"], Data("0".utf8)),
                .init(["folder", "f-main", "position"], Data("\"M0000000000000000V0000000000000001\"".utf8)),
            ]
        ))
        // Seed one active session that our test edits will mutate repeatedly.
        ops.append(WorkspaceOperation(
            id: "op-active-session",
            actor: machine,
            counter: 2,
            intent: "edit",
            changes: [
                .init(["session", "\(machine)/active-1", "workspace"], Data("\"\(workspaceID)\"".utf8)),
                .init(["session", "\(machine)/active-1", "folder"], Data("\"f-main\"".utf8)),
                .init(["session", "\(machine)/active-1", "order"], Data("0".utf8)),
                .init(["session", "\(machine)/active-1", "position"], Data("\"M0000000000200000V0000000000000002\"".utf8)),
                .init(["session", "\(machine)/active-1", "tags"], Data("[\"init\"]".utf8)),
            ]
        ))
        for i in 0..<count {
            let sid = "\(machine)/hist-\(i)"
            let counter = Int64(i + 10)
            switch i % 4 {
            case 0:
                ops.append(WorkspaceOperation(
                    id: String(format: "op-obs-%06d", i),
                    actor: machine,
                    counter: 0,
                    intent: "observe",
                    changes: [
                        .init(["session", sid, "workspace"], Data("\"\(workspaceID)\"".utf8)),
                        .init(["session", sid, "folder"], Data("\"f-main\"".utf8)),
                        .init(["session", sid, "order"], Data("\(i)".utf8)),
                        .init(["session", sid, "position"], Data(String(format: "\"M%016xV%016x\"", i + 1, i + 1).utf8)),
                    ]
                ))
            case 1:
                ops.append(WorkspaceOperation(
                    id: String(format: "op-life-arch-%06d", i),
                    actor: machine,
                    counter: counter,
                    intent: "lifecycle",
                    changes: [
                        .init(["session", "\(machine)/hist-\(i - 1)", "archived"], Data("true".utf8)),
                    ]
                ))
            case 2:
                ops.append(WorkspaceOperation(
                    id: String(format: "op-life-del-%06d", i),
                    actor: machine,
                    counter: counter,
                    intent: "lifecycle",
                    changes: [
                        .init(["session", sid, "deleted"], Data("true".utf8)),
                    ]
                ))
            default:
                ops.append(WorkspaceOperation(
                    id: String(format: "op-edit-%06d", i),
                    actor: machine,
                    counter: counter,
                    intent: "edit",
                    changes: [
                        .init(["session", sid, "workspace"], Data("\"\(workspaceID)\"".utf8)),
                        .init(["session", sid, "note"], Data("\"note-\(i)\"".utf8)),
                    ]
                ))
            }
        }
        return ops
    }

    private static func seedVault(
        url: URL,
        key: FixedVaultKey,
        operations: [WorkspaceOperation]
    ) throws -> WebCredentialVault {
        let derived = DerivedKeys(master: key.vaultKey()!)
        let entries: [VaultEntryContainer.Entry] = operations.compactMap { op in
            guard let plain = op.vaultData(compress: false) else { return nil }
            let id = derived.id(canonical: op.canonical)
            guard let box = derived.seal(plain, id: id) else { return nil }
            return VaultEntryContainer.Entry(id: id, box: box.base64EncodedString())
        }
        let container = VaultEntryContainer(version: 1, cipher: "AES-256-GCM", kdf: "HKDF-SHA256", entries: entries)
        let encoded = try container.encoded()
        let vault = WebCredentialVault(url: url, keySource: key)
        #expect(vault.merge(remoteContainer: encoded))
        return vault
    }

    /// Reproduces the multi-GB autoreleasepool leak when consecutive jobs drain
    /// on `texo.workspace.persistence` against a large operation journal.
    @Test func workspacePersistenceDrainKeepsMemoryAndLatencyBounded() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-mem-repro-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let machine = "mac-mem"
        let identity = WorkspaceSyncIdentity(machine: machine)
        let key = FixedVaultKey()
        let ops = Self.makeLargeJournalOperations(count: 4_000, machine: machine)
        let vault = try Self.seedVault(url: root.appendingPathComponent("vault.json"), key: key, operations: ops)
        try vault.configureReplica(scope: "mem-repro")
        try CoreLayoutBridge.mergeOperations(root: root.path, operations: ops)

        var layout = SidebarLayout()
        layout.addFolder(name: "Inbox", id: "f-main")
        layout.placement["active-1"] = "f-main"
        layout.setTags(["init"], for: "active-1")
        var current = Workspaces(list: [Workspace(id: "w-main", name: "Main", layout: layout, members: ["active-1"])])
        let workspacesURL = root.appendingPathComponent("workspaces.json")
        #expect(WorkspacesStore.save(current, to: workspacesURL))

        let writer = WorkspacePersistence(url: workspacesURL, vault: vault)
        let gate = DispatchSemaphore(value: 0)
        writer.enqueueOperation({ gate.wait() }, completed: { _ in })

        let editCount = 24
        for step in 0..<editCount {
            var next = current
            next["w-main"]?.layout.setTags(["step-\(step)"], for: "active-1")
            let edit = WorkspacePersistence.Edit(
                before: current,
                after: next,
                identity: identity,
                excluded: [],
                writer: machine,
                automatic: false,
                moving: [],
                removedFolders: []
            )
            writer.enqueue(edit, revision: UInt64(step + 1)) { _ in }
            current = next
        }

        let beforeBytes = Self.physFootprintBytes()
        let start = CFAbsoluteTimeGetCurrent()
        gate.signal()
        let flushed = await writer.flush()
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        let afterBytes = Self.physFootprintBytes()
        let deltaMB = Double(Int64(afterBytes) - Int64(beforeBytes)) / (1024.0 * 1024.0)

        print(String(format: "MEM_PERF_4K edits=%d elapsed_ms=%.1f before_mb=%.1f after_mb=%.1f delta_mb=%.1f",
                     editCount, elapsedMs,
                     Double(beforeBytes) / (1024.0 * 1024.0),
                     Double(afterBytes) / (1024.0 * 1024.0),
                     deltaMB))

        #expect(flushed)
        #expect(WorkspacesStore.load(from: workspacesURL)?["w-main"]?.layout.tags(of: "active-1") == ["step-\(editCount - 1)"])
        // Guard against unbounded autoreleasepool retention and O(N) per-edit serialization:
        // 24 consecutive edits on a 4,000-op journal must not bloat footprint by > 128 MB
        // nor take > 10s (post-fix target is < 15 MB delta and < 1.5s).
        #expect(deltaMB < 128.0, "WorkspacePersistence drain retained \(deltaMB) MB across \(editCount) edits")
        #expect(elapsedMs < 10_000.0, "WorkspacePersistence drain took \(elapsedMs) ms for \(editCount) edits")
    }

    /// Opt-in 25,000-op production-scale benchmark (mirrors the 25,774-op live vault).
    @Test func productionScale25kBenchmark() async throws {
        guard ProcessInfo.processInfo.environment["TEXO_MEMORY_BENCHMARK"] == "1" else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-mem-25k-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let machine = "mac-prod"
        let identity = WorkspaceSyncIdentity(machine: machine)
        let key = FixedVaultKey()
        let ops = Self.makeLargeJournalOperations(count: 25_000, machine: machine)
        let vaultURL = root.appendingPathComponent("vault.json")
        _ = try Self.seedVault(url: vaultURL, key: key, operations: ops)
        try CoreLayoutBridge.mergeOperations(root: root.path, operations: ops)

        // Measure cold startup (Vault load + configureReplica + publishReadSnapshot).
        let startupBefore = Self.physFootprintBytes()
        let startupT0 = CFAbsoluteTimeGetCurrent()
        let vault = WebCredentialVault(url: vaultURL, keySource: key)
        try vault.configureReplica(scope: "prod-25k")
        let startupMs = (CFAbsoluteTimeGetCurrent() - startupT0) * 1000.0
        let startupAfter = Self.physFootprintBytes()

        var layout = SidebarLayout()
        layout.addFolder(name: "Inbox", id: "f-main")
        layout.placement["active-1"] = "f-main"
        layout.setTags(["init"], for: "active-1")
        var current = Workspaces(list: [Workspace(id: "w-main", name: "Main", layout: layout, members: ["active-1"])])
        let workspacesURL = root.appendingPathComponent("workspaces.json")
        #expect(WorkspacesStore.save(current, to: workspacesURL))

        let writer = WorkspacePersistence(url: workspacesURL, vault: vault)
        let gate = DispatchSemaphore(value: 0)
        writer.enqueueOperation({ gate.wait() }, completed: { _ in })

        let editCount = 15
        for step in 0..<editCount {
            var next = current
            next["w-main"]?.layout.setTags(["prod-\(step)"], for: "active-1")
            writer.enqueue(WorkspacePersistence.Edit(
                before: current, after: next, identity: identity, excluded: [],
                writer: machine, automatic: false, moving: [], removedFolders: []
            ), revision: UInt64(step + 1)) { _ in }
            current = next
        }

        let editBefore = Self.physFootprintBytes()
        let editT0 = CFAbsoluteTimeGetCurrent()
        gate.signal()
        let flushed = await writer.flush()
        let editMs = (CFAbsoluteTimeGetCurrent() - editT0) * 1000.0
        let editAfter = Self.physFootprintBytes()

        // Also measure archive & inactivity query latency on 25k ops.
        let archiveT0 = CFAbsoluteTimeGetCurrent()
        try vault.recordWorkspaceArchive(session: "\(machine)/active-1", archived: true, writer: machine)
        let inactive = vault.isWorkspaceSessionInactive(identity: "\(machine)/active-1")
        try vault.recordWorkspaceArchive(session: "\(machine)/active-1", archived: false, writer: machine)
        let archiveMs = (CFAbsoluteTimeGetCurrent() - archiveT0) * 1000.0

        #expect(flushed)
        #expect(inactive)
        print(String(
            format: "PROD_BENCH_25K startup_ms=%.1f startup_delta_mb=%.1f edits=%d edits_ms=%.1f per_edit_ms=%.1f edits_delta_mb=%.1f archive_roundtrip_ms=%.1f final_mb=%.1f",
            startupMs,
            Double(Int64(startupAfter) - Int64(startupBefore)) / (1024.0 * 1024.0),
            editCount,
            editMs,
            editMs / Double(editCount),
            Double(Int64(editAfter) - Int64(editBefore)) / (1024.0 * 1024.0),
            archiveMs,
            Double(editAfter) / (1024.0 * 1024.0)
        ))
    }
}
