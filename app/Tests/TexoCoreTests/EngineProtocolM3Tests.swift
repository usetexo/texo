import Foundation
import Testing
@testable import TexoCore

@Suite("Texo M3 Engine IPC Protocol & Persistence")
struct EngineProtocolM3Tests {
    @Test("Engine layout, settings, and sync requests encode expected wire shape")
    func encodesEngineRequests() throws {
        let layoutCmd = try JSONSerialization.data(withJSONObject: ["op": "query"])
        let reqs: [(BrokerRequest, String)] = [
            (.engineLayoutQuery, "engine_layout_query"),
            (.engineLayoutCommand(requestJSON: layoutCmd), "engine_layout_command"),
            (.engineWorkspacesLoad, "engine_workspaces_load"),
            (.engineWorkspacesSave(workspacesJSON: Data("{\"currentID\":\"w1\",\"list\":[]}".utf8), intentionallyRemovedFolders: ["f1"]), "engine_workspaces_save"),
            (.engineSettingsGet, "engine_settings_get"),
            (.engineSettingsPatch(patchJSON: Data("{\"homePage\":\"https://texo.test\"}".utf8)), "engine_settings_patch"),
            (.engineSyncStatus, "engine_sync_status"),
            (.engineSyncNow(reason: "manual"), "engine_sync_now"),
            (.engineSyncReload, "engine_sync_reload"),
        ]
        for (req, expectedName) in reqs {
            let json = req.json(seq: 42)
            #expect(json["req"] as? String == expectedName)
            #expect(json["seq"] as? UInt64 == 42)
        }
    }

    @Test("Engine responses and events decode cleanly from NDJSON")
    func decodesEngineResponsesAndEvents() throws {
        let syncLine = #"{"seq":7,"res":"engine_sync","status":{"phase":"idle","account":"u@example.com","last_synced_ms":1700000000000,"has_recovery":true,"revision":3}}"#
        let decodedSync = try BrokerDecoder.decode(line: syncLine)
        #expect(decodedSync == .response(seq: 7, .engineSync(EngineSyncState(
            phase: "idle",
            account: "u@example.com",
            lastSyncedMs: 1_700_000_000_000,
            error: nil,
            hasRecovery: true,
            revision: 3
        ))))

        let layoutEv = try BrokerDecoder.decode(line: #"{"event":"layout_changed","revision":9}"#)
        #expect(layoutEv == .event(.layoutChanged(revision: 9)))

        let settingsEv = try BrokerDecoder.decode(line: #"{"event":"settings_changed","revision":4}"#)
        #expect(settingsEv == .event(.settingsChanged(revision: 4)))

        let vaultEv = try BrokerDecoder.decode(line: #"{"event":"vault_changed","revision":11}"#)
        #expect(vaultEv == .event(.vaultChanged(revision: 11)))

        let syncEv = try BrokerDecoder.decode(line: #"{"event":"sync_state_changed","status":{"phase":"syncing","account":"u@example.com","revision":5}}"#)
        #expect(syncEv == .event(.syncStateChanged(EngineSyncState(phase: "syncing", account: "u@example.com", revision: 5))))
    }

    @Test("WorkspacePersistence delegates writes to engineSaver when attached")
    func persistenceDelegatesToEngineSaver() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-m3-persist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetURL = tempDir.appendingPathComponent("workspaces.json")
        let persistence = WorkspacePersistence(url: targetURL)
        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            var lastRemoved: Set<String> = []
        }
        let counter = Counter()
        persistence.setEngineSaver { _, removed in
            counter.lock.lock(); defer { counter.lock.unlock() }
            counter.count += 1
            counter.lastRemoved = removed
            return WorkspacesStore.Stamp(modified: Date(), size: 128)
        }

        let ws = Workspaces()
        let edit = WorkspacePersistence.Edit(
            before: ws, after: ws, identity: nil, excluded: [],
            writer: "mac", automatic: false, moving: [], removedFolders: ["f-del"]
        )
        let receipt = await withCheckedContinuation { continuation in
            persistence.enqueue(edit, revision: 1) { continuation.resume(returning: $0) }
        }
        #expect(receipt.error == nil)
        #expect(receipt.revision == 1)
        #expect(counter.count == 1)
        #expect(counter.lastRemoved == ["f-del"])
        // Direct SQLite file must NOT have been created by Swift when engineSaver owns persistence.
        let sqlitePath = SQLiteCollections.databaseURL(for: targetURL).path
        #expect(!FileManager.default.fileExists(atPath: sqlitePath))
    }
}
