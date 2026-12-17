import AppKit
import TexoCore

/// Hold remote output while exercising the production composer, reducer and renderer.
enum AgentLocalEchoProbe {
    private enum Failure: Error { case rejected }
    private final class Connection: AgentPanelConnection, @unchecked Sendable {
        var fail = false
        var prompts = 0
        func send(_ object: [String: Any]) throws {
            if fail { throw Failure.rejected }
            if object["type"] as? String == "prompt" { prompts += 1 }
        }
        func detach() {}
    }
    private final class Transport: AgentPanelTransport {
        let connection = Connection()
        var close: (@Sendable () -> Void)?
        var output: SessionConnection.OnOutput?
        var attempts = 0
        func connect(target: AttachTarget, agentSync: AgentSyncRequest?, onOutput: @escaping SessionConnection.OnOutput,
                     onExit: @escaping SessionConnection.OnExit, onClose: @escaping @Sendable () -> Void,
                     onError: @escaping @Sendable (String) -> Void) throws -> any AgentPanelConnection {
            close = onClose
            output = onOutput
            attempts += 1
            return connection
        }
    }
    private struct Cache: AgentPanelCaching {
        func load<Value: Decodable & Sendable>(identity: String, as: Value.Type) async -> Value? { nil }
        func save<Value: Encodable & Sendable>(_ value: Value, identity: String) {}
    }

    @MainActor static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("agent-local-echo")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = ok && value }
        func feed(_ model: AgentStreamModel, _ event: [String: Any]) {
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        }
        func users(_ model: AgentStreamModel) -> [TranscriptRowSnapshot.Message] {
            model.snapshots.compactMap { if case .user(let value) = $0.kind { return value }; return nil }
        }
        let wire = Connection()
        let model = AgentStreamModel(probeSessionID: "echo", agentRemote: "slow-host", connection: wire)
        defer { model.detach() }
        feed(model, ["type": "session_started", "seq": 1, "agent": "texo-agent", "capabilities": ["prompt", "files", "images", "steer"]])
        feed(model, ["type": "configuration_applied", "seq": 10, "model": "test"])
        model.composer.draft = "慢网也先显示这句话"
        wire.fail = true
        check("rejected write retains the draft and creates no echo", !model.composer.submit(using: model.send)
              && model.composer.draft == "慢网也先显示这句话" && users(model).isEmpty)
        wire.fail = false
        model.park(at: 100)
        check("accepted input clears the composer before remote output", model.composer.submit(using: model.send) && model.composer.draft.isEmpty)
        check("local echo is visible without a single remote reply", users(model).count == 1
              && users(model).first?.text == "慢网也先显示这句话" && users(model).first?.deliveryStatus == .sending && model.messages.isEmpty)
        check("local input preserves reading scroll position instead of jumping to bottom", model.scrollOffset == 100 && model.awayFromBottom)
        let cached = try! model.cachedPanelForProbe()
        let restored = AgentStreamModel(probeSessionID: "restored")
        try! restored.restorePanelForProbe(cached)
        check("unconfirmed input never becomes authoritative cached history", restored.messages.isEmpty)
        restored.detach()
        feed(model, ["type": "user_message", "seq": 3, "text": "慢网也先显示这句话"])
        check("old identical replay cannot acknowledge a new send", users(model).count == 2 && users(model).last?.deliveryStatus == .sending)
        feed(model, ["type": "user_message", "seq": 11, "text": "来自另一端的消息"])
        check("unrelated user output preserves the local echo", users(model).last?.deliveryStatus == .sending)

        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: 840, height: 600),
            styleMask: [.borderless], backing: .buffered, defer: false)
        let host = AgentStreamPaneNSView(model: model)
        defer { host.stop() }
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil) }
        ProbeSupport.settle(0.3)
        if let path = ProcessInfo.processInfo.environment["TEXO_SHOT"], let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let png = bitmap.representation(using: .png, properties: [:]) { try? png.write(to: URL(fileURLWithPath: path)) }
        }
        check("production transcript mounts while remote acknowledgement is withheld", !host.subviews.isEmpty && users(model).last?.deliveryStatus == .sending)
        feed(model, ["type": "user_message", "seq": 12, "text": "慢网也先显示这句话"])
        check("live echo merges into exactly one confirmed message", users(model).count == 3 && users(model).allSatisfy { $0.deliveryStatus == nil })
        feed(model, ["type": "user_message", "seq": 12, "text": "慢网也先显示这句话"])
        check("duplicate acknowledgement does not duplicate the message", users(model).count == 3)

        let image = NSImage(size: NSSize(width: 8, height: 8))
        image.lockFocus(); NSColor.systemBlue.setFill(); NSRect(x: 0, y: 0, width: 8, height: 8).fill(); image.unlockFocus()
        model.attach(data: image.tiffRepresentation!, name: "图.tiff", mime: "image/tiff")
        model.attach(data: Data("file".utf8), name: "需求.txt", mime: "text/plain")
        check("attachment-only prompt is accepted", model.send(""))
        check("attachments and thumbnail appear before upload acknowledgement", users(model).last?.images.first?.ready == true
              && users(model).last?.files.first?.name == "需求.txt" && users(model).last?.deliveryStatus == .sending)
        feed(model, ["type": "user_message", "seq": 13, "text": "", "images": [["id": "remote-image", "name": "图.tiff", "mime": "image/tiff"]],
                     "files": [["id": "remote-file", "name": "需求.txt", "mime": "text/plain"]]])
        check("attachment receipt replaces local IDs and retains the thumbnail", users(model).count == 4
              && users(model).last?.images.first?.id == "remote-image" && users(model).last?.images.first?.ready == true && users(model).last?.deliveryStatus == nil)

        // Exercise the same native pane that lays out the composer and transcript.
        let longDraft = Array(repeating: "输入换行后仍能看到最新消息", count: 20).joined(separator: "\n")
        feed(model, ["type": "assistant_message", "seq": 14, "item": "history",
                     "text": String(repeating: "历史正文\n\n", count: 60)])
        model.jumpToBottom()
        guard let scroll = host.subviews.compactMap({ $0 as? NSScrollView }).first else {
            check("native transcript is mounted", false)
            return false
        }
        func atTail() -> Bool {
            guard let end = host.transcriptLayout.history.controller?.endY() else { return false }
            return end <= scroll.contentView.bounds.maxY + 2 && !model.awayFromBottom
        }
        check("long transcript lands before typing", ProbeSupport.waitFor(timeout: 2) {
            scroll.contentView.bounds.minY > 100 && atTail()
        })
        func resizeWindow(by delta: CGFloat) {
            window.setContentSize(NSSize(width: host.bounds.width, height: host.bounds.height + delta))
            host.layoutSubtreeIfNeeded()
        }
        // A window resize has no matching local echo to mask a transient bounce.
        func checkViewportGrowth(pinned: Bool) {
            let before = scroll.contentView.bounds
            let publish = model.scrollSession.ownershipChanged
            var tookScrollOwnership = false
            model.scrollSession.ownershipChanged = { active in
                if active { tookScrollOwnership = true }
                publish?(active)
            }
            resizeWindow(by: 80)
            let after = scroll.contentView.bounds
            check("viewport growth without echo commits synchronously while " + (pinned ? "pinned" : "reading"),
                  after.height >= before.height + 79 && !tookScrollOwnership &&
                  (pinned ? atTail() : (model.awayFromBottom && abs(after.minY - before.minY) < 1)))
            resizeWindow(by: -80)
            check("viewport shrink commits synchronously while " + (pinned ? "pinned" : "reading"),
                  !tookScrollOwnership && (pinned ? atTail() : abs(scroll.contentView.bounds.minY - before.minY) < 1))
            model.scrollSession.ownershipChanged = publish
            ProbeSupport.settle(0.12)
        }
        checkViewportGrowth(pinned: true)
        if AgentStreamPaneNSView.usesTextKit {
            TranscriptScrollProbe.userScroll(scroll, to: 120)
            ProbeSupport.settle(0.15)
            let physicalBottom = scroll.contentView.documentRect.maxY - scroll.contentView.bounds.height
            TranscriptScrollProbe.userScroll(scroll, to: physicalBottom)
            ProbeSupport.settle(0.15)
            host.transcriptLayout.history.controller?.contentChanged()
            ProbeSupport.settle(0.1)
            check("TextKit manual arrival retains the native bottom inset",
                  atTail() && abs(scroll.contentView.bounds.minY - physicalBottom) < 1)
        }
        let initialHeight = scroll.contentView.bounds.height
        host.composerContainer.chatInputView.textView.insertText(longDraft, replacementRange: NSRange(location: 0, length: 0))
        check("multiline typing shrinks the viewport and keeps the latest reply visible", ProbeSupport.waitFor(timeout: 2) {
            model.composer.draft == longDraft && scroll.contentView.bounds.height < initialHeight - 2 && atTail()
        })
        check("sending the multiline draft commits a local echo", model.composer.submit(using: model.send))
        check("the pending local echo stays visible", ProbeSupport.waitFor(timeout: 2) {
            users(model).last?.deliveryStatus == .sending && users(model).last?.text == longDraft && atTail()
        })

        ProbeSupport.settle(0.1)
        print("echo viewport=\(scroll.contentView.bounds), document=\(scroll.contentView.documentRect), tail=\(String(describing: host.transcriptLayout.history.controller?.endY())), away=\(model.awayFromBottom)")
        check("local echo layout finishes at the measured tail", atTail())

        TranscriptScrollProbe.userScroll(scroll, to: 120)
        ProbeSupport.settle(0.15)
        checkViewportGrowth(pinned: false)
        let readingY = scroll.contentView.bounds.minY
        func stillReading() -> Bool {
            model.awayFromBottom && abs(scroll.contentView.bounds.minY - readingY) < 1
        }
        host.composerContainer.chatInputView.textView.insertText(longDraft, replacementRange: NSRange(location: 0, length: 0))
        ProbeSupport.settle(0.1)
        check("multiline typing preserves the history viewport", model.composer.draft == longDraft && stillReading())
        check("send while reading commits a local echo", model.composer.submit(using: model.send))
        ProbeSupport.settle(0.1)
        check("local echo layout preserves the history viewport", stillReading())

        let snapshotModel = AgentStreamModel(probeSessionID: "snapshot", connection: Connection())
        defer { snapshotModel.detach() }
        func snapshot(_ seq: Int, _ events: [[String: Any]], epoch: String = "e") {
            feed(snapshotModel, ["type": "panel_snapshot", "version": 1, "epoch": epoch, "sequence": seq, "events": events,
                "state": [["type": "session_started", "seq": 1, "agent": "texo-agent", "capabilities": ["prompt", "steer"]],
                          ["type": "configuration_applied", "seq": 2, "model": "test"]]])
        }
        snapshot(10, [])
        check("steering allows two identical sends before acknowledgement", snapshotModel.send("继续") && snapshotModel.send("继续"))
        snapshot(11, [["type": "user_message", "seq": 11, "text": "继续"]])
        check("snapshot acknowledges only one identical pending send", users(snapshotModel).count == 2 && users(snapshotModel).last?.deliveryStatus == .sending)
        snapshot(11, [["type": "user_message", "seq": 11, "text": "继续"]])
        check("repeated snapshot cannot reuse the same receipt", users(snapshotModel).count == 2 && users(snapshotModel).last?.deliveryStatus == .sending)
        snapshot(12, [["type": "user_message", "seq": 11, "text": "继续"], ["type": "user_message", "seq": 12, "text": "继续"]])
        check("second receipt confirms the second send", users(snapshotModel).count == 2 && users(snapshotModel).allSatisfy { $0.deliveryStatus == nil })
        check("new pending prompt is accepted before an epoch change", snapshotModel.send("继续"))
        snapshot(15, [["type": "user_message", "seq": 15, "text": "继续"]], epoch: "other")
        check("changed runtime epoch cannot falsely acknowledge old input", users(snapshotModel).count == 2 && users(snapshotModel).last?.deliveryStatus == .unconfirmed)

        let transport = Transport()
        let live = AgentStreamModel(sessionID: "disconnect", hostIdentity: "test", target: .direct(socket: "unused"), agentRemote: "slow-host",
            transport: transport, panelCache: Cache())
        defer { live.detach() }
        check("injected remote socket waits for a response", ProbeSupport.waitFor(timeout: 1) { transport.output != nil } && !live.connected)
        feed(live, ["type": "configuration_applied", "seq": 1, "model": "test"])
        check("injected remote response makes the session ready", live.connected)
        check("ordinary agent blocks another send until receipt", live.send("断线前发出") && !live.canSubmit("不要重复发"))
        transport.close?()
        check("disconnect preserves input with an honest delivery status", ProbeSupport.waitFor(timeout: 1) {
            !live.connected && users(live).last?.deliveryStatus == .unconfirmed
        })
        check("reconnect waits for a fresh response without resending input", ProbeSupport.waitFor(timeout: 2) { transport.attempts == 2 } && !live.connected && transport.connection.prompts == 1)
        feed(live, ["type": "user_message", "seq": 2, "text": "断线前发出"])
        check("late receipt after reconnect merges the retained echo", users(live).count == 1 && users(live).first?.deliveryStatus == nil)
        if ProcessInfo.processInfo.environment["TEXO_PROBE_IDLE_SAMPLE"] == "1" {
            print("READY idle transcript")
            RunLoop.main.run(until: Date().addingTimeInterval(20))
        }
        return ok
    }
}
