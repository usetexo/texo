import AppKit
import TexoCore
import CryptoKit
import SwiftUI

enum AgentHistoryReplicaProbe {
    private final class Connection: AgentPanelConnection, @unchecked Sendable {
        var commands = 0
        var detached = false
        func send(_ object: [String: Any]) throws { commands += 1 }
        func detach() { detached = true }
    }
    private final class Transport: AgentPanelTransport {
        struct Request { let sync: AgentSyncRequest?; let output: SessionConnection.OnOutput }
        var requests: [Request] = []
        var connections: [Connection] = []
        func connect(target: AttachTarget, agentSync: AgentSyncRequest?, onOutput: @escaping SessionConnection.OnOutput,
                     onExit: @escaping SessionConnection.OnExit, onClose: @escaping @Sendable () -> Void,
                     onError: @escaping @Sendable (String) -> Void) throws -> any AgentPanelConnection {
            requests.append(Request(sync: agentSync, output: onOutput))
            let connection = Connection(); connections.append(connection); return connection
        }
    }
    @MainActor static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("agent-history")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = ok && value }
        let key = SymmetricKey(size: .bits256)
        let replica = AgentHistoryReplica(key: key, directory: root, account: "isolated")
        var prepared = false
        Task {
            do {
                for (sequence, before, text) in [(100, 0, "较早缓存"), (10000, 9900, "最新进展")] {
                    let value: [String: Any] = ["version": 1, "type": "panel_snapshot", "epoch": "e", "sequence": sequence,
                        "before": before == 0 ? NSNull() : NSNumber(value: before), "state": [],
                        "events": [["type": "user_message", "seq": sequence, "text": text]]]
                    try await replica.record(identity: "host/history", envelope: JSONSerialization.data(withJSONObject: value))
                }
            } catch { check("replica fixture saves", false) }
            prepared = true
        }
        check("replica fixture is ready", ProbeSupport.waitFor(timeout: 3) { prepared })
        let session = try! JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: [
            "id": "history", "title": "离线 Agent 历史", "kind": "agent_stream", "created_at": 1,
            "state": "idle", "liveness": "restorable", "command": ["isolated"], "cwd": "/tmp",
        ]))
        let model = AgentStreamModel.historyPreview(session: session, access: AgentHistoryAccess(identity: "host/history", replica: replica))
        defer { model.detach() }
        check("offline preview loads the latest page first", ProbeSupport.waitFor(timeout: 3) {
            model.messages.count == 1 && model.messages.first?.text == "最新进展"
        })
        check("cached latest does not claim the older gap", model.historyBefore == 9900)
        check("offline preview has no execution connection or pending approval", model.readOnlyHistory && !model.connected && model.pendingApproval == nil && !model.busy)
        check("offline preview cannot submit a prompt", !model.canSubmit("must not execute"))
        check("offline preview permits editing a text draft", model.canEditDraft)
        model.composer.draft = "离线草稿，连接后手动发送"
        check("offline submit retains the draft", !model.composer.submit(using: model.send) && model.composer.draft == "离线草稿，连接后手动发送")
        let replacement = AgentStreamModel(sessionID: session.id, hostIdentity: "fixture", target: .direct(socket: "/isolated-unused.sock"),
            transport: Transport(), historyReplica: replica, historyIdentity: "host/history")
        check("switching from preview to live retains the session draft", replacement.composer.draft == model.composer.draft)
        replacement.detach()
        let otherAccount = AgentHistoryReplica(key: key, directory: root.appendingPathComponent("other-account"), account: "another-account")
        replacement.setHistoryAccess(AgentHistoryAccess(identity: "host/history", replica: otherAccount))
        check("drafts do not cross account scopes", replacement.composer.draft.isEmpty)
        let layout = AgentTranscriptLayout()
        let host = NSHostingView(rootView: AgentStreamView(model: model, layout: layout))
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -20000, y: -20000, width: 720, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        check("native window stays outside all screens", NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) })
        window.orderFront(nil)
        check("offline transcript binds its native history controller", ProbeSupport.waitFor(timeout: 3) { layout.history.controller != nil })
        func input(_ view: NSView) -> PastingTextView? {
            (view as? PastingTextView) ?? view.subviews.lazy.compactMap(input).first
        }
        check("offline input is visible and editable", ProbeSupport.waitFor(timeout: 3) {
            input(host).map { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor && $0.string == model.composer.draft } == true
        })
        model.loadEarlier()
        check("loading a short offline transcript does not invent a reading offset", model.scrollOffset == nil)
        check("on-demand loading reads older cached history across the gap", ProbeSupport.waitFor(timeout: 3) {
            model.messages.contains { $0.text == "较早缓存" } && !model.historyLoading
        })
        check("missing middle is explicitly marked", model.messages.contains { $0.role == .notice && $0.text == L10n.tr("Some history has not synced. Connect to the origin machine to retrieve it.") })
        check("cached segments retain chronological order", model.messages.map(\.id) == [100, 101, 10000])
        check("reading older history retains the newest message", model.messages.last?.text == "最新进展")
        check("historical cache reaches its actual beginning", model.historyBefore == nil)
        let liveReplica = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: root.appendingPathComponent("live"), account: "isolated")
        let transport = Transport()
        let live = AgentStreamModel(sessionID: "live", hostIdentity: "fixture", target: .viaBroker(socket: "/isolated-unused.sock", session: "live"),
            agentRemote: "source", transport: transport, historyReplica: liveReplica, historyIdentity: "source/live")
        defer { live.detach() }
        check("live attach starts independently of history replica loading", ProbeSupport.waitFor(timeout: 2) { transport.requests.count == 1 })
        func deliver(_ index: Int, _ object: [String: Any]) {
            var bytes = try! JSONSerialization.data(withJSONObject: object); bytes.append(0x0A)
            transport.requests[index].output(bytes, .output)
        }
        deliver(0, ["type": "panel_snapshot", "version": 1, "epoch": "e", "sequence": 100, "before": 10,
                    "events": [["type": "user_message", "seq": 100, "text": "保留正在看的内容"]], "state": []])
        check("live source snapshot reaches the normal model", ProbeSupport.waitFor(timeout: 2) { live.messages.count == 1 })
        deliver(0, ["type": "panel_delta", "version": 1, "epoch": "e", "sequence": 200,
                    "events": [["type": "turn_completed", "seq": 200]]])
        check("turn completion requests a fresh bounded window", ProbeSupport.waitFor(timeout: 3) { transport.requests.count == 2 })
        if transport.requests.count == 2 {
            check("bounded refresh has no history or resume cursor", transport.requests[1].sync?.before == nil && transport.requests[1].sync?.after == nil)
            deliver(1, ["type": "panel_snapshot", "version": 1, "epoch": "e", "sequence": 200, "before": 150,
                        "events": [["type": "user_message", "seq": 160, "text": "近期窗口"]], "state": []])
            var compacted = false
            Task {
                for _ in 0..<40 {
                    if let page = try? await liveReplica.cachedLatest(identity: "source/live"), page.lower == 150 && page.sequence == 200 && page.frames.count == 1 {
                        compacted = true; return
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            check("source refresh publishes the small recent window", ProbeSupport.waitFor(timeout: 3) { compacted })
            check("background refresh retains current UI and sends no execution input", live.messages.first?.text == "保留正在看的内容" && transport.connections.allSatisfy { $0.commands == 0 })
            check("window refresh closes only its own connection", !transport.connections[0].detached && transport.connections[1].detached)
        }
        let localTransport = Transport()
        let localFast = AgentStreamModel(sessionID: "local-fast", hostIdentity: "fixture",
            target: .viaBroker(socket: "/isolated-unused.sock", session: "local-fast"),
            transport: localTransport, historyReplica: liveReplica, historyIdentity: "source/live")
        defer { localFast.detach() }
        check("local online session connects immediately without waiting on encrypted replica read",
            localTransport.requests.count == 1 && localTransport.requests[0].sync?.after == nil)
        if localTransport.requests.count == 1 {
            let chunked = try! JSONSerialization.data(withJSONObject: [
                "type": "panel_snapshot", "version": 1, "epoch": "local-e", "sequence": 12,
                "events": [["type": "user_message", "seq": 12, "text": "本地直连快速加载"]], "state": [],
            ])
            let payload = String(decoding: chunked, as: UTF8.self)
            let mid = payload.index(payload.startIndex, offsetBy: payload.count / 2)
            for frameObj: [String: Any] in [
                ["type": "panel_sync_begin"],
                ["type": "panel_sync_part", "data": String(payload[..<mid])],
                ["type": "panel_sync_part", "data": String(payload[mid...])],
                ["type": "panel_sync_end"],
            ] {
                var bytes = try! JSONSerialization.data(withJSONObject: frameObj); bytes.append(0x0A)
                localTransport.requests[0].output(bytes, .output)
            }
            check("local online session decodes chunked snapshot off-main-actor and displays data", ProbeSupport.waitFor(timeout: 2) {
                localFast.connected && localFast.messages.count == 1 && localFast.messages.first?.text == "本地直连快速加载"
            })
        }
        let resumeTransport = Transport()
        let resumed = AgentStreamModel(sessionID: "resumed", hostIdentity: "fixture", target: .viaBroker(socket: "/isolated-unused.sock", session: "resumed"),
            agentRemote: "source", transport: resumeTransport, historyReplica: liveReplica, historyIdentity: "source/live")
        defer { resumed.detach() }
        check("reopening a cached remote session resumes with after cursor instead of forcing full snapshot", ProbeSupport.waitFor(timeout: 2) {
            resumeTransport.requests.count == 1
                && resumeTransport.requests[0].sync?.epoch == "e"
                && resumeTransport.requests[0].sync?.after == 200
        })
        if resumeTransport.requests.count == 1 {
            var bytes = try! JSONSerialization.data(withJSONObject: ["type": "panel_delta", "version": 1, "epoch": "e", "sequence": 200, "events": []])
            bytes.append(0x0A)
            resumeTransport.requests[0].output(bytes, .output)
            check("empty catch-up delta preserves cached messages and marks connected", ProbeSupport.waitFor(timeout: 2) {
                resumed.connected && resumed.messages.count == 1 && resumed.messages.first?.text == "近期窗口"
            })
        }
        if let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? ProcessInfo.processInfo.environment["TEXO_PROBE_SNAPSHOT"],
           let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let png = bitmap.representation(using: .png, properties: [:]) { try? png.write(to: URL(fileURLWithPath: path)) }
        }
        return ok
    }
}
