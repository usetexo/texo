import AppKit
import TexoCore
import SwiftUI

/// Hit the production composer with real mouse events before and after approval.
enum AgentApprovalProbe {
    private final class Connection: AgentPanelConnection, @unchecked Sendable {
        var commands: [[String: Any]] = []
        func send(_ object: [String: Any]) throws { commands.append(object) }
        func detach() {}
    }

    @MainActor private final class MenuSelection {
        let popup: NSPopUpButton
        let title: String
        let choose: Bool
        var found = false
        var finished = false
        init(popup: NSPopUpButton, title: String, choose: Bool) {
            self.popup = popup; self.title = title; self.choose = choose
        }
        func inspect() {
            if let menu = popup.menu {
                if let index = menu.items.firstIndex(where: { $0.title == title }) {
                    found = true
                    if choose { menu.performActionForItem(at: index) }
                }
                menu.cancelTrackingWithoutAnimation()
            }
            finished = true
        }
    }

    @MainActor static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("approval-card")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok }
        func editor(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.isEditable { return text }
            return view.subviews.lazy.compactMap(editor).first
        }
        func popups(_ view: NSView) -> [NSPopUpButton] {
            let own = (view as? NSPopUpButton).map { [$0] } ?? []
            return own + view.subviews.flatMap(popups)
        }
        func buttons(_ view: NSView) -> [NativeCustomButton] {
            let own = (view as? NativeCustomButton).map { [$0] } ?? []
            return own + view.subviews.flatMap(buttons)
        }
        func sessionMenu(_ view: NSView, title: String, choose: Bool = false) -> Bool {
            guard let button = buttons(view).first(where: { $0.titleText == title && $0.superview != nil }) else { return false }
            if choose { button.onTap?() }
            return true
        }
        for width in [CGFloat(360), 860] {
            let wire = Connection()
            let model = AgentStreamModel(probeSessionID: "approval-\(Int(width))", connection: wire)
            defer { model.detach() }
            model.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"texo-agent","cwd":"/workspace/texo","capabilities":["prompt","cancel","steer"]}"#)
            model.ingestForProbe(#"{"type":"configuration_applied","seq":2}"#)
            model.ingestForProbe(#"{"type":"turn_started","seq":3}"#)
            model.ingestForProbe(#"{"type":"approval_required","seq":4,"approval_id":"a1","call_id":"call","name":"shell","summary":"printf 'approval test'","allowed_decisions":["allow_once","deny"]}"#)
            model.composer.draft = "保留草稿"
            let host = NSHostingView(rootView: AgentComposerView(model: model, style: .current)
                .frame(width: width, height: 280, alignment: .bottom)
                .background(AppTheme.canvas).preferredColorScheme(Probe.shotScheme))
            let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 280),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil) }
            host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.3)
            guard let text = editor(host) else { check("approval composer has an editor", false); continue }
            check("\(Int(width)): one-off approval exposes no session dropdown", popups(host).isEmpty)
            let before = text.convert(text.bounds, to: nil)
            // The compact approval button stays at the card's trailing edge in
            // both horizontal and stacked layouts, above the complete composer.
            let columnInset = max(16, (width - AgentPaneStyle.current.columnWidth) / 2)
            let approve = NSPoint(x: width - columnInset - 50, y: before.maxY + 12 + 12 + 16 + 16)
            let stop = NSPoint(x: width - columnInset - 12 - 16, y: before.minY - 4 - 6 - 16)
            check("\(Int(width)): approval is spatially separate from Stop", approve.y - stop.y > 80)
            func snapshot(_ phase: String = "") {
                if let path = ProcessInfo.processInfo.environment["TEXO_SHOT"],
                   let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let url = URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("\(phase)\(Int(width)).png")
                    try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
                }
            }
            snapshot()
            func click(_ point: NSPoint, count: Int = 1) {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: count, pressure: type == .leftMouseDown ? 1 : 0)!
                    window.sendEvent(event)
                }
            }
            click(approve)
            check("\(Int(width)): click submits the card's approval", ProbeSupport.waitFor(timeout: 2) { model.pendingApproval == nil }
                && wire.commands.last?["decision"] as? String == "allow_once")
            host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.1)
            let after = text.convert(text.bounds, to: nil)
            check("\(Int(width)): composer stays fixed after approval", abs(before.minY - after.minY) < 1 && abs(before.maxY - after.maxY) < 1)
            click(approve, count: 2); click(approve, count: 3)
            ProbeSupport.settle(0.1)
            check("\(Int(width)): repeated approval clicks never stop the turn", model.busy
                && !wire.commands.contains { $0["type"] as? String == "cancel" }
                && wire.commands.filter { $0["type"] as? String == "approval" }.count == 1)
            check("\(Int(width)): approval preserves the draft", model.composer.draft == "保留草稿")
            click(stop)
            check("\(Int(width)): first Stop only arms, nothing is cancelled yet",
                  wire.commands.last?["type"] as? String != "cancel")
            click(stop)
            check("\(Int(width)): Stop still works in its original position", wire.commands.last?["type"] as? String == "cancel")
            model.ingestForProbe(#"{"type":"approval_required","seq":5,"approval_id":"a2","call_id":"next","name":"shell","summary":"next request"}"#)
            let count = wire.commands.count
            check("\(Int(width)): old card cannot decide a new request", !model.decide("allow_once", approvalID: "a1")
                && model.pendingApproval?.id == "a2" && wire.commands.count == count)
            host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.2)
            check("\(Int(width)): session scope is available in the dropdown", sessionMenu(host, title: L10n.tr("Approve All for This Session")))
            snapshot("session.")
            let choseSession = sessionMenu(host, title: L10n.tr("Approve All for This Session"), choose: true)
            check("\(Int(width)): dropdown submits only its own session approval", choseSession && ProbeSupport.waitFor(timeout: 2) { model.pendingApproval == nil }
                && wire.commands.last?["approval_id"] as? String == "a2"
                && wire.commands.last?["decision"] as? String == "allow_session")
            model.ingestForProbe(#"{"type":"approval_required","seq":6,"approval_id":"a3","call_id":"app","name":"Computer Use","summary":"Allow the test app?"}"#)
            host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.2)
            let beforeAppMenu = wire.commands.count
            check("\(Int(width)): app approval preserves its scoped menu label", sessionMenu(host, title: L10n.tr("Approve This App for This Session"))
                && model.pendingApproval?.id == "a3" && wire.commands.count == beforeAppMenu)
            model.composer.draft = "还在写的话"
            host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.2)
            let beforeReturn = wire.commands.filter { $0["type"] as? String == "approval" }.count
            text.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            ProbeSupport.settle(0.1)
            check("\(Int(width)): Return with a draft does not approve", model.pendingApproval?.id == "a3"
                && wire.commands.filter { $0["type"] as? String == "approval" }.count == beforeReturn)
            model.composer.draft = ""
            text.string = ""
            host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.2)
            text.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            check("\(Int(width)): Return with an empty composer approves the card once",
                  ProbeSupport.waitFor(timeout: 2) { model.pendingApproval == nil }
                  && wire.commands.last?["approval_id"] as? String == "a3"
                  && wire.commands.last?["decision"] as? String == "allow_once")
        }
        checkTextLayout(check)
        checkWorkspaceTrust(check)
        checkWorkspaceTrustFrames(check)
        return ok
    }

    @MainActor private static func checkWorkspaceTrustFrames(_ check: (String, Bool) -> Void) {
        let wire = Connection()
        let model = AgentStreamModel(probeSessionID: "trust-live-frames", connection: wire)
        defer { model.detach() }
        func event(_ type: String, _ seq: Int, id: String = "home") -> [String: Any] {
            ["type":type, "seq":seq, "approval_id":id, "name":"workspace_trust",
             "requires_terminal":false, "trust_scope":"process", "workspace_path":"/Users/remote"]
        }
        func frame(_ type: String, _ seq: Int, events: [[String: Any]], state: [[String: Any]] = [], epoch: String = "home-epoch") {
            let value: [String: Any] = ["type":type, "version":1, "epoch":epoch,
                "sequence":seq, "events":events, "state":state]
            model.ingestForProbe(String(decoding:try! JSONSerialization.data(withJSONObject:value), as:UTF8.self))
        }
        frame("panel_snapshot", 2, events:[], state:[event("approval_required", 2)])
        check("home frames: snapshot presents process-scoped consent", model.pendingApproval?.trustScope == "process")
        check("home frames: click retains approval until actual completion", model.decide("allow_once", approvalID:"home") && model.pendingApproval?.id == "home" && model.workspaceTrustPendingID == "home")
        let sent=wire.commands.count
        check("home frames: duplicate click cannot resubmit", !model.decide("allow_once", approvalID:"home") && wire.commands.count == sent)
        frame("panel_delta", 5, events:[])
        check("home frames: empty delta does not grant trust", model.workspaceTrustPendingID == "home" && model.pendingApproval?.id == "home")
        frame("panel_snapshot", 6, events:[], state:[event("approval_required", 2)])
        check("home frames: same-epoch replay keeps the in-flight choice", model.workspaceTrustPendingID == "home" && wire.commands.count == sent)
        frame("panel_delta", 7, events:[event("approval_required",7,id:"replacement")])
        check("home frames: replacing approval retires pending consent", model.workspaceTrustPendingID == nil && model.pendingApproval?.id == "replacement")
        check("home frames: replacement needs its own explicit click", model.decide("allow_once",approvalID:"replacement"))
        frame("panel_snapshot", 8, events:[], state:[event("approval_required",8,id:"replacement")],epoch:"new-epoch")
        check("home frames: epoch replacement retires local pending state", model.workspaceTrustPendingID == nil)
        check("home frames: fresh click after epoch replacement works", model.decide("allow_once",approvalID:"replacement"))
        frame("panel_delta", 9, events:[event("approval_resolved",9,id:"replacement")],epoch:"new-epoch")
        check("home frames: live completion closes the original card", model.pendingApproval == nil && model.workspaceTrustPendingID == nil)
        frame("panel_delta", 9, events:[event("approval_required",8,id:"replacement")],epoch:"new-epoch")
        check("home frames: duplicate delta cannot restore resolved consent", model.pendingApproval == nil)
        frame("panel_delta", 10, events:[event("approval_required",10)],epoch:"new-epoch")
        let restoredWire=Connection()
        let restored=AgentStreamModel(probeSessionID:"trust-restored",connection:restoredWire)
        defer { restored.detach() }
        try! restored.restorePanelForProbe(model.cachedPanelForProbe())
        check("home frames: cached consent restores its scope without sending", restored.pendingApproval?.trustScope == "process" && restored.workspaceTrustPendingID == nil && restoredWire.commands.allSatisfy { $0["type"] as? String != "approval" })
        check("home frames: restored consent still requires a fresh click", restored.decide("allow_once",approvalID:"home"))
        model.ingestForProbe(#"{"type":"approval_required","seq":11,"approval_id":"legacy","name":"workspace_trust","requires_terminal":true}"#)
        check("home frames: legacy execution cannot redirect to a terminal", !model.decide("allow_once",approvalID:"legacy") && model.pendingApproval?.id == "legacy")
        model.ingestForProbe(#"{"type":"workspace_trust_terminal","seq":12,"approval_id":"legacy"}"#)
        check("home frames: old terminal receipts cannot complete consent", model.pendingApproval?.id == "legacy" && model.workspaceTrustPendingID == nil)
        model.ingestForProbe(#"{"type":"approval_required","seq":13,"approval_id":"home-v2","name":"workspace_trust","trust_scope":"process","requires_terminal":false}"#)
        check("home frames: replacement native consent retires only the legacy approval error", model.pendingApproval?.id == "home-v2" && model.error == nil)
    }

    @MainActor private static func checkWorkspaceTrust(_ check: (String, Bool) -> Void) {
        func popups(_ view: NSView) -> [NSPopUpButton] {
            ((view as? NSPopUpButton).map { [$0] } ?? []) + view.subviews.flatMap(popups)
        }
        for width in [CGFloat(360), 860] {
            let wire = Connection()
            let model = AgentStreamModel(probeSessionID: "workspace-trust-\(Int(width))", connection: wire)
            defer { model.detach() }
            model.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"claude","capabilities":["prompt","approval","json_interactions"]}"#)
            model.ingestForProbe(#"{"type":"configuration_applied","seq":2}"#)
            model.composer.draft = "保留的任务草稿"
            let path = "/workspace/" + String(repeating: "项目目录/", count: 32) + "最后一个目录"
            func request(_ id: String, seq: Int) {
                let value: [String: Any] = ["type":"approval_required", "seq":seq, "approval_id":id,
                    "name":"workspace_trust", "workspace_path":path, "summary":path,
                    "allowed_decisions":["allow_once","deny"]]
                model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject:value), as:UTF8.self))
            }
            request("trust-one", seq:3)
            check("\(Int(width)): trust retains the full target path", model.pendingApproval?.workspacePath == path)
            check("\(Int(width)): startup trust creates no phantom tool", !model.messages.contains { $0.role == .tool })
            let restored = AgentStreamModel(probeSessionID: "trust-cache-\(Int(width))")
            defer { restored.detach() }
            try! restored.restorePanelForProbe(model.cachedPanelForProbe())
            check("\(Int(width)): trust identity and path survive cache restore", restored.pendingApproval?.id == "trust-one" && restored.pendingApproval?.workspacePath == path)
            func surface(connected: Bool = true) -> some View {
                let approval = model.pendingApproval!
                return AgentApprovalCard(approval: approval, agentLabel:"Claude", style:.current,
                    supportsSessionApproval:true, connected:connected, remote:nil, cwd:"/workspace") {
                    model.decide($0, approvalID:approval.id)
                }
                .frame(width: width - 32).padding(16)
                .frame(width:width, height:360, alignment:.bottom)
                .background(AppTheme.canvas).preferredColorScheme(Probe.shotScheme)
            }
            let host = NSHostingView(rootView: surface())
            let window = ProbeSupport.OffscreenWindow(contentRect:NSRect(x:-10000,y:-10000,width:width,height:360),
                styleMask:[.titled], backing:.buffered, defer:false)
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil) }
            host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.3)
            check("\(Int(width)): reading trust never submits and offers no broad permission menu", wire.commands.allSatisfy { $0["type"] as? String != "approval" } && popups(host).isEmpty)
            if let path = ProcessInfo.processInfo.environment["TEXO_SHOT"],
               let bitmap = host.bitmapImageRepForCachingDisplay(in:host.bounds) {
                host.cacheDisplay(in:host.bounds,to:bitmap)
                let url = URL(fileURLWithPath:path).deletingPathExtension().appendingPathExtension("trust.\(Int(width)).png")
                try? bitmap.representation(using:.png,properties:[:])?.write(to:url)
            }
            func click(_ x: CGFloat) {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = NSEvent.mouseEvent(with:type, location:NSPoint(x:x,y:43), modifierFlags:[],
                        timestamp:ProcessInfo.processInfo.systemUptime, windowNumber:window.windowNumber,
                        context:nil,eventNumber:0,clickCount:1,pressure:type == .leftMouseDown ? 1 : 0)!
                    window.sendEvent(event)
                }
                ProbeSupport.settle(0.1)
            }
            click(width - 85)
            check("\(Int(width)): trust button sends only its scoped approval", model.pendingApproval?.id == "trust-one" && model.workspaceTrustPendingID == "trust-one"
                && wire.commands.last?["approval_id"] as? String == "trust-one"
                && wire.commands.last?["decision"] as? String == "allow_once")
            let count = wire.commands.count
            click(width - 85)
            check("\(Int(width)): repeated trust click is ignored", wire.commands.count == count)
            check("\(Int(width)): trust preserves the task draft", model.composer.draft == "保留的任务草稿")
            request("trust-two", seq:4); host.rootView = surface(); host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.2)
            // The English approval button is wider than its Chinese counterpart.
            click(width - (L10n.effective == .english ? 275 : 205))
            check("\(Int(width)): cancel button denies only the current startup", model.pendingApproval == nil
                && wire.commands.last?["approval_id"] as? String == "trust-two"
                && wire.commands.last?["decision"] as? String == "deny")
            request("trust-three",seq:5); host.rootView = surface(connected:false); host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.2)
            let before = wire.commands.count
            click(width - 85)
            check("\(Int(width)): disconnected trust cannot submit", wire.commands.count == before && model.pendingApproval?.id == "trust-three")
            model.ingestForProbe(#"{"type":"protocol_error","seq":6,"operation":"workspace_trust","approval_id":"trust-three","message":"fixture config lock busy"}"#)
            check("\(Int(width)): trust failure stays in fixed feedback without a tool row", model.error == "fixture config lock busy" && !model.messages.contains { $0.role == .tool || $0.role == .error })
            model.error = "unrelated failure"
            model.ingestForProbe(#"{"type":"approval_resolved","seq":7,"name":"workspace_trust","approval_id":"trust-three","decision":"deny"}"#)
            check("\(Int(width)): trust resolution preserves unrelated feedback", model.error == "unrelated failure")
            request("trust-four",seq:8)
            model.ingestForProbe(#"{"type":"protocol_error","seq":9,"operation":"workspace_trust","approval_id":"trust-four","message":"fixture config lock busy"}"#)
            try! restored.restorePanelForProbe(model.cachedPanelForProbe())
            restored.ingestForProbe(#"{"type":"approval_resolved","seq":10,"name":"workspace_trust","approval_id":"trust-four","decision":"allow_once"}"#)
            check("\(Int(width)): cached trust feedback clears only after its own recovery", restored.error == nil)
            model.ingestForProbe(#"{"type":"approval_required","seq":11,"approval_id":"home","name":"workspace_trust","workspace_path":"/Users/remote","trust_scope":"process","requires_terminal":false}"#)
            try! restored.restorePanelForProbe(model.cachedPanelForProbe())
            check("\(Int(width)): remote home scope survives cache without comparing local HOME", restored.pendingApproval?.trustScope == "process")
            check("\(Int(width)): native home confirmation retains the card", model.decide("allow_once", approvalID:"home") && model.pendingApproval?.id == "home" && model.workspaceTrustPendingID == "home")
            check("\(Int(width)): in-flight home confirmation cannot submit twice", !model.decide("allow_once", approvalID:"home"))
            model.ingestForProbe(#"{"type":"approval_required","seq":12,"approval_id":"home","name":"workspace_trust","workspace_path":"/Users/remote","trust_scope":"process","requires_terminal":false}"#)
            check("\(Int(width)): replay does not resubmit or complete home consent", model.workspaceTrustPendingID == "home" && model.pendingApproval?.id == "home")
            model.ingestForProbe(#"{"type":"protocol_error","seq":13,"operation":"workspace_trust","approval_id":"home","message":"fixture launch failed"}"#)
            check("\(Int(width)): failure retains consent and permits a scoped retry", model.workspaceTrustPendingID == nil && model.pendingApproval?.id == "home")
            check("\(Int(width)): retry is another explicit native decision", model.decide("allow_once", approvalID:"home"))
            model.ingestForProbe(#"{"type":"approval_resolved","seq":15,"name":"workspace_trust","approval_id":"home","decision":"allow_once"}"#)
            check("\(Int(width)): actual trust completion closes card and preserves draft", model.pendingApproval == nil && model.error == nil && model.composer.draft == "保留的任务草稿")
            model.ingestForProbe(#"{"type":"approval_required","seq":16,"approval_id":"old-home","name":"workspace_trust","requires_terminal":true}"#)
            let legacyCount=wire.commands.count
            check("\(Int(width)): legacy execution is never silently sent to a terminal", !model.decide("allow_once",approvalID:"old-home") && wire.commands.count == legacyCount && model.pendingApproval?.id == "old-home")
        }
    }

    @MainActor private static func checkTextLayout(_ check: (String, Bool) -> Void) {
        func scrollers(_ view: NSView) -> [NSScrollView] {
            let own = (view as? NSScrollView).map { [$0] } ?? []
            return own + view.subviews.flatMap(scrollers)
        }
        let explanation = "Allow Computer Use to use \"Safari\"?\n"
            + "Allowing ChatGPT to use this app introduces new risks, including those related to prompt "
            + "injection attacks, such as data theft. Carefully monitor ChatGPT while it uses this app.\n"
            + "Only approve actions you trust. 完整说明结束。"
        let eightRows = NSHostingView(rootView: AgentPlainText(
            text: (1...8).map { "Line \($0) 汉字" }.joined(separator: "\n"),
            typeface: AgentPaneStyle.current.typeface, size: 12.5, mono: true)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 2).frame(width: 300))
        let eightRowHeight = eightRows.fittingSize.height
        for width in [CGFloat(360), 860] {
            let wire = Connection()
            let model = AgentStreamModel(probeSessionID: "approval-text-\(Int(width))", connection: wire)
            defer { model.detach() }
            model.ingestForProbe(#"{"type":"session_started","seq":1,"agent":"texo-agent","capabilities":["prompt","cancel"]}"#)
            model.ingestForProbe(#"{"type":"configuration_applied","seq":2}"#)
            model.ingestForProbe(#"{"type":"turn_started","seq":3}"#)
            func request(_ id: String, _ summary: String, seq: Int, name: String = "Computer Use") {
                let object: [String: Any] = ["type": "approval_required", "seq": seq,
                    "approval_id": id, "call_id": id, "name": name, "summary": summary,
                    "allowed_decisions": ["allow_once", "deny"]]
                let data = try! JSONSerialization.data(withJSONObject: object)
                model.ingestForProbe(String(decoding: data, as: UTF8.self))
            }
            request("wrapped", explanation, seq: 4)
            let host = NSHostingView(rootView: AgentComposerView(model: model, style: .current)
                .frame(width: width, height: 620, alignment: .bottom)
                .background(AppTheme.canvas).preferredColorScheme(Probe.shotScheme))
            let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 620),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil) }
            func settle() { host.layoutSubtreeIfNeeded(); ProbeSupport.settle(0.3); host.layoutSubtreeIfNeeded() }
            func approvalScroll() -> NSScrollView? {
                scrollers(host).first { ($0.documentView as? NSTextView)?.isEditable != true
                    && $0.hasVerticalScroller }
            }
            func snapshot(_ phase: String) {
                guard let path = ProcessInfo.processInfo.environment["TEXO_SHOT"],
                      let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let url = URL(fileURLWithPath: path).deletingPathExtension()
                    .appendingPathExtension("\(phase).\(Int(width)).png")
                try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
            }
            host.layoutSubtreeIfNeeded()
            let firstHeight = approvalScroll()?.contentView.bounds.height
            settle()
            guard let scroll = approvalScroll(), let document = scroll.documentView else {
                check("\(Int(width)): wrapped approval has a text viewport", false); continue
            }
            let height = scroll.contentView.bounds.height
            check("\(Int(width)): approval fits content without unused rows", abs(height - min(document.bounds.height, eightRowHeight)) < 1)
            check("\(Int(width)): first layout already has its final height",
                  firstHeight.map { $0 > 0 && abs($0 - height) < 1 } == true)
            check("\(Int(width)): explanation only scrolls after reaching the row cap",
                  document.bounds.height <= height + 1 || abs(height - eightRowHeight) < 1)
            snapshot("wrapped")
            let long = (1...36).map { "Line \($0): " + explanation }.joined(separator: "\n") + "\nEND OF APPROVAL 完整末尾"
            request("long", long, seq: 5); settle()
            guard let longScroll = approvalScroll(), let longDocument = longScroll.documentView else {
                check("\(Int(width)): long approval has a text viewport", false); continue
            }
            check("\(Int(width)): long approval is capped at eight rows", abs(longScroll.contentView.bounds.height - eightRowHeight) < 1)
            check("\(Int(width)): long approval retains all wrapped content", longDocument.bounds.height > 1000)
            longDocument.scroll(NSPoint(x: 0, y: longDocument.bounds.maxY - longScroll.contentView.bounds.height))
            longScroll.reflectScrolledClipView(longScroll.contentView); settle()
            check("\(Int(width)): long approval can reach its final line",
                  abs(longDocument.visibleRect.maxY - longDocument.bounds.maxY) < 1)
            let commandTypes = wire.commands.compactMap { $0["type"] as? String }
            print("  \(Int(width)): protocol messages while reading: \(commandTypes)")
            check("\(Int(width)): reading approval never submits a decision", model.pendingApproval?.id == "long"
                  && !commandTypes.contains("approval") && !commandTypes.contains("cancel"))
            snapshot("long-tail")
            request("single", long.replacingOccurrences(of: "\n", with: " "), seq: 6); settle()
            check("\(Int(width)): long single source line also keeps eight rows",
                  approvalScroll().map { abs($0.contentView.bounds.height - eightRowHeight) < 1 } == true)
            request("short-again", "Short request\n结束", seq: 7); settle()
            check("\(Int(width)): short requests shrink after a long request",
                  approvalScroll().map { scroll in
                      scroll.contentView.bounds.height < eightRowHeight / 2
                          && abs(scroll.contentView.bounds.height - (scroll.documentView?.bounds.height ?? 0)) < 1
                  } == true)
            let command = "timeout_command() { ssh -o BatchMode=yes -o ConnectTimeout=8 example.invalid \"$@\"; }; timeout_command 'hostname; find ./src -type f | head -5; printf \"count=sample\\n\"' | head -20"
            request("wrapped-shell", command, seq: 8, name: "shell"); settle()
            check("\(Int(width)): wrapped shell does not reserve unused rows",
                  approvalScroll().map { scroll in
                      let content = scroll.documentView?.bounds.height ?? 0
                      return abs(scroll.contentView.bounds.height - min(content, eightRowHeight)) < 1
                  } == true)
            snapshot("command")
            request("resize", explanation, seq: 9); settle()
            let resized: CGFloat = width == 360 ? 860 : 360
            window.setContentSize(NSSize(width: resized, height: 620))
            host.rootView = AgentComposerView(model: model, style: .current)
                .frame(width: resized, height: 620, alignment: .bottom)
                .background(AppTheme.canvas).preferredColorScheme(Probe.shotScheme)
            settle()
            check("\(Int(width)): resizing refits content up to eight rows",
                  approvalScroll().map { scroll in
                      let newHeight = scroll.contentView.bounds.height
                      return newHeight <= eightRowHeight + 1
                          && abs(newHeight - min(scroll.documentView?.bounds.height ?? .infinity, eightRowHeight)) < 1
                  } == true)
        }
    }
}
