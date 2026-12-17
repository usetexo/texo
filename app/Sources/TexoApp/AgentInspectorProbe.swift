import AppKit
import SwiftUI
import TexoCore

///
enum AgentInspectorProbe {
    private final class OriginWire: AgentPanelConnection, @unchecked Sendable {
        let output: SessionConnection.OnOutput
        init(output: @escaping SessionConnection.OnOutput) { self.output = output }
        func send(_ object: [String: Any]) throws {}
        func detach() {}
        func deliver(_ page: [String: Any]) {
            var data = try! JSONSerialization.data(withJSONObject: page)
            data.append(0x0A)
            output(data, .output)
        }
    }
    private final class OriginTransport: AgentPanelTransport {
        private let lock = NSLock()
        private var wires: [OriginWire] = []
        var origins: [OriginWire] { lock.withLock { wires } }
        func connect(target: AttachTarget, agentSync: AgentSyncRequest?, onOutput: @escaping SessionConnection.OnOutput,
                     onExit: @escaping SessionConnection.OnExit, onClose: @escaping @Sendable () -> Void,
                     onError: @escaping @Sendable (String) -> Void) throws -> any AgentPanelConnection {
            let wire = OriginWire(output: onOutput)
            if agentSync?.first == true { lock.withLock { wires.append(wire) } }
            return wire
        }
    }
    private struct OriginCache: AgentPanelCaching {
        func load<Value: Decodable & Sendable>(identity: String, as: Value.Type) async -> Value? { nil }
        func save<Value: Encodable & Sendable>(_ value: Value, identity: String) {}
    }

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ value: Bool, _ label: String, _ detail: @autoclosure () -> String = "") {
            let extra = value ? "" : detail()
            print("\(value ? "PASS" : "FAIL") \(label)\(extra.isEmpty ? "" : " —— \(extra)")")
            ok = value && ok
        }
        let preference = AgentInspectorPreference.shared
        let saved = preference.visible
        let savedWidth = preference.width
        defer { preference.visible = saved; preference.width = savedWidth }
        preference.visible = true
        preference.width = AgentSessionInspectorView.defaultWidth

        let model = AgentStreamModel(probeSessionID: "inspector", agentTool: "codex", connection: UIGallery.Wire())
        defer { model.detach() }
        for line in UIGallery.started + [
            #"{"type":"model_catalog","seq":3,"models":[{"id":"gpt-6.2-astra","name":"GPT-6.2 Astra","efforts":["low","medium","high","xhigh"],"default_effort":"high","images":true,"is_default":true}]}"#,
            #"{"type":"model_selected","seq":4,"model":"gpt-6.2-astra","effort":"high"}"#,
            #"{"type":"user_message","seq":5,"text":"第一句：把 WebGL 的异常上报接进 Alpha。"}"#,
            #"{"type":"turn_started","seq":6}"#,
            #"{"type":"assistant_delta","seq":7,"text":"好。"}"#,
            #"{"type":"turn_completed","seq":8}"#,
            #"{"type":"user_message","seq":9,"text":"第二句：顺便补测试。"}"#,
        ] { model.ingestForProbe(line) }

        check(model.firstUserPrompt?.text == "第一句：把 WebGL 的异常上报接进 Alpha。" && model.firstUserPrompt?.partial == false,
              "first prompt is the first user message, not the latest", String(describing: model.firstUserPrompt))
        check(model.inspectorModelLine == "GPT-6.2 Astra · High", "model line is the pane's own model and effort",
              model.inspectorModelLine ?? "nil")

        let card = SessionCardInfo(title: "WebGL SDK Alpha Exception Support", state: "Running · ~/work/alpha", status: .running,
                                        facts: [("Machine", "demo"), ("Model", "demo"), ("Directory", "~/work/alpha"),
                                                ("Changes", "13 个文件，2 个待看"), ("Subsession / Files", "6 个")])
        let pane = AgentStreamPaneNSView(model: model)
        defer { pane.stop() }
        pane.frame = NSRect(x: 0, y: 0, width: 960, height: 600)
        pane.inspectorCardOverride = card
        pane.layoutSubtreeIfNeeded()
        check(pane.isInspectorShown, "a wide pane shows the inspector when it is switched on")
        let content = pane.inspectorContent
        check(content?.card?.title == card.title, "the inspector carries the session card")
        let facts = content?.facts ?? []
        check(facts.map(\.0) == ["Machine", "Model", "Directory", "Changes", "Subsession / Files"]
                && facts.first { $0.0 == "Model" }?.1 == "GPT-6.2 Astra · High",
              "the card's model row is replaced by the pane's model, right after the machine",
              facts.map { "\($0.0)=\($0.1)" }.joined(separator: ", "))
        check(content?.state == "Running", "the state line drops the directory the 目录 row already shows", content?.state ?? "nil")
        check(content?.firstPrompt == "第一句：把 WebGL 的异常上报接进 Alpha。", "the inspector shows the first prompt")
        if let composer = pane.subviews.first(where: { $0 is AgentComposerContainerNSView }) {
            check(composer.frame.maxX <= pane.bounds.width
                    - AgentInspectorPreference.shared.width(forPaneWidth: pane.bounds.width) + 0.5,
                  "the composer makes room for the inspector", "\(composer.frame)")
        }

        pane.frame.size.width = AgentSessionInspectorView.minimumPaneWidth - 40
        pane.layoutSubtreeIfNeeded()
        check(!pane.isInspectorShown, "a narrow pane hides the inspector and keeps the full width for the conversation")
        pane.frame.size.width = 960
        preference.visible = false
        pane.layoutSubtreeIfNeeded()
        check(!pane.isInspectorShown, "switching it off hides the inspector")
        preference.visible = true
        pane.layoutSubtreeIfNeeded()
        check(pane.isInspectorShown, "switching it back on shows it again")

        let inspector = pane.subviews.compactMap { $0 as? AgentSessionInspectorView }.first
        check(inspector != nil, "the pane mounts the inspector view")
        if let inspector {
            let innerCollapse = inspector.subviews.first { $0.identifier?.rawValue == "agent-inspector-collapse" }
            check(innerCollapse == nil,
                  "the macOS 26 inspector leaves the toggle to the toolbar capsule (no second button in the panel)")
            preference.visible = false
            pane.layoutSubtreeIfNeeded()
            check(!pane.isInspectorShown, "turning preference off hides the inspector")
            preference.visible = true
            pane.layoutSubtreeIfNeeded()
            check(pane.isInspectorShown, "turning preference on shows the inspector")
        }

        preference.visible = true
        pane.frame.size.width = 960
        pane.layoutSubtreeIfNeeded()
        if let inspector = pane.subviews.compactMap({ $0 as? AgentSessionInspectorView }).first {
            inspector.beginResize(atWindowX: 500)
            inspector.updateResize(toWindowX: 440)
            inspector.endResize()
            pane.layoutSubtreeIfNeeded()
            check(preference.width == AgentSessionInspectorView.defaultWidth + 60
                    && abs(inspector.frame.width - preference.width) < 0.5,
                  "dragging the left edge leftwards widens the inspector",
                  "\(preference.width) vs \(inspector.frame.width)")
            inspector.beginResize(atWindowX: 500)
            inspector.updateResize(toWindowX: 0)
            inspector.endResize()
            pane.layoutSubtreeIfNeeded()
            check(preference.width == AgentSessionInspectorView.maximumWidth,
                  "the width stops at the maximum", "\(preference.width)")
            inspector.beginResize(atWindowX: 500)
            inspector.updateResize(toWindowX: 5000)
            inspector.endResize()
            pane.layoutSubtreeIfNeeded()
            check(preference.width == AgentSessionInspectorView.minimumWidth
                    && abs(inspector.frame.width - AgentSessionInspectorView.minimumWidth) < 0.5,
                  "the width stops at the minimum", "\(preference.width) vs \(inspector.frame.width)")
            preference.width = AgentSessionInspectorView.maximumWidth
            pane.frame.size.width = AgentSessionInspectorView.minimumPaneWidth
            pane.layoutSubtreeIfNeeded()
            let room = AgentSessionInspectorView.minimumPaneWidth - AgentSessionInspectorView.minimumConversationWidth
            check(abs(inspector.frame.width - room) < 0.5,
                  "a narrow pane keeps the conversation at its minimum and narrows the inspector",
                  "\(inspector.frame.width)")
            preference.width = AgentSessionInspectorView.defaultWidth
            pane.frame.size.width = 960
            pane.layoutSubtreeIfNeeded()
        }

        let imageFirst = AgentStreamModel(probeSessionID: "inspector-image", agentTool: "codex", connection: UIGallery.Wire())
        defer { imageFirst.detach() }
        for line in UIGallery.started + [
            #"{"type":"user_message","seq":5,"text":"","images":[{"id":"att-1","name":"截屏.png","mime":"image/png"}]}"#,
            #"{"type":"assistant_message","seq":6,"item":"a","text":"答"}"#,
            #"{"type":"user_message","seq":7,"text":"后面这句有字"}"#,
        ] { imageFirst.ingestForProbe(line) }
        check(imageFirst.firstUserPrompt?.text == "" && imageFirst.firstUserPrompt?.images.map(\.id) == ["att-1"]
                && imageFirst.firstUserPrompt?.partial == false,
              "an image-only first message is the first input", String(describing: imageFirst.firstUserPrompt))
        check(imageFirst.inspectorFirstPrompt.images.map(\.id) == ["att-1"],
              "the inspector gets that image", "\(imageFirst.inspectorFirstPrompt.images.map(\.id))")

        let imageContent = AgentInspectorContent(card: card, firstPrompt: "", firstPromptImages: [
            .init(id: "att-1", name: "截屏.png", ready: true),
            .init(id: "att-2", name: "还没读出来的那张.png", ready: false),
        ])
        var opened: String?
        var requested: Set<String> = []
        let imageSections = AgentSessionInspectorView.sections(
            for: imageContent,
            image: { id in id == "att-1" ? NSImage(size: NSSize(width: 400, height: 300)) : nil },
            openImage: { id, _, _ in opened = id },
            requestImage: { id, _ in requested.insert(id) })
        let imageIDs = imageSections.flatMap(Self.identifiers)
        check(imageIDs.contains("agent-inspector-first-prompt-image")
                && imageIDs.contains("agent-inspector-first-prompt-image-chip"),
              "a decoded image shows a thumbnail, one that is not decoded yet shows a name chip", "\(imageIDs)")
        check(requested == ["att-2"], "the image that is not decoded yet is asked for", "\(requested)")
        if let thumb = imageSections.compactMap({ Self.firstView($0, identifier: "agent-inspector-first-prompt-image") })
            .first as? NativeImageThumbnailButton {
            thumb.onOpen?()
            check(opened == "att-1", "clicking the thumbnail asks the pane for the original", opened ?? "nil")
        } else {
            check(false, "the thumbnail is mounted")
        }
        let textAndImage = AgentSessionInspectorView.sections(
            for: AgentInspectorContent(card: card, firstPrompt: "第一句", firstPromptImages: [
                .init(id: "att-1", name: "截屏.png", ready: true)]),
            image: { _ in NSImage(size: NSSize(width: 100, height: 100)) })
        check(textAndImage.flatMap(Self.identifiers).contains("agent-inspector-first-prompt")
                && textAndImage.flatMap(Self.identifiers).contains("agent-inspector-first-prompt-image"),
              "a first message with words and a picture shows both")

        let idle = AgentInspectorContent(card: SessionCardInfo(title: "t", state: "~/work/alpha", facts: [("Directory", "~/work/alpha")]))
        check(idle.state == "Idle", "an idle session's state (which is just its directory) reads 空闲", idle.state)
        check(AgentInspectorContent(card: SessionCardInfo(title: "t", state: "在跑 · ~/w", facts: []), context: "42.6k / 1M · 4%")
                .facts.map(\.0) == ["Context"], "the context row follows the directory (or stands alone without one)")
        let long = String(repeating: "长", count: AgentInspectorContent.promptLimit + 50)
        check(AgentInspectorContent.excerpt(long).count == AgentInspectorContent.promptLimit + 1,
              "a very long first prompt is cut to an excerpt")
        let partial = AgentInspectorContent(card: card, firstPrompt: "载入到的最早一条", firstPromptPartial: true)
        let labels = AgentSessionInspectorView.sections(for: partial).flatMap(Self.texts)
        check(labels.contains(L10n.tr("Earlier records aren't loaded; this is the earliest loaded one.")), "an unloaded history is called out under the prompt")
        let empty = AgentSessionInspectorView.sections(for: AgentInspectorContent(card: card)).flatMap(Self.texts)
        check(empty.contains(L10n.tr("No prompt yet.")), "a session with no input says so")

        let transport = OriginTransport()
        func unloaded(_ id: String) -> AgentStreamModel {
            let value = AgentStreamModel(sessionID: id, hostIdentity: "probe-" + id,
                target: .viaBroker(socket: "/unused-" + id + ".sock", session: id),
                transport: transport, panelCache: OriginCache())
            value.ingestForProbe(#"{"type":"panel_snapshot","version":1,"epoch":"origin-epoch","sequence":30,"before":20,"events":[{"type":"user_message","seq":21,"text":"载入到的最早一条"},{"type":"assistant_message","seq":22,"item":"a","text":"答"}],"state":[{"type":"session_started","seq":1,"agent":"codex","capabilities":["prompt"]}]}"#)
            return value
        }
        let asking = unloaded("inspector-origin")
        defer { asking.detach() }
        check(asking.firstUserPrompt?.text == "载入到的最早一条" && asking.firstUserPrompt?.partial == true,
              "an unloaded history only knows the earliest loaded message", String(describing: asking.firstUserPrompt))
        asking.loadOriginPromptIfNeeded()
        check(transport.origins.count == 1, "an unloaded history asks the host for the origin page once",
              "\(transport.origins.count)")
        transport.origins.first?.deliver(["type": "panel_origin", "version": 1, "epoch": "origin-epoch", "sequence": 30,
            "before": NSNull(), "upper": 4, "origin_complete": true,
            "events": [["type": "user_message", "seq": 2, "text": "真正的第一句"],
                       ["type": "assistant_message", "seq": 3, "item": "a", "text": "答"]],
            "state": [["type": "session_started", "seq": 1, "agent": "codex", "capabilities": ["prompt"]]]])
        check(ProbeSupport.waitFor(timeout: 2) {
            asking.firstUserPrompt?.text == "真正的第一句" && asking.firstUserPrompt?.partial == false
        }, "the origin page replaces the earliest loaded message", String(describing: asking.firstUserPrompt))
        asking.loadOriginPromptIfNeeded()
        check(transport.origins.count == 1, "the same epoch is not asked again")

        let legacy = unloaded("inspector-legacy")
        defer { legacy.detach() }
        legacy.loadOriginPromptIfNeeded()
        check(transport.origins.count == 2, "a second session asks on its own")
        transport.origins.last?.deliver(["type": "panel_snapshot", "version": 1, "epoch": "origin-epoch", "sequence": 30,
            "before": 20, "events": [["type": "user_message", "seq": 21, "text": "载入到的最早一条"]],
            "state": [["type": "session_started", "seq": 1, "agent": "codex", "capabilities": ["prompt"]]]])
        ProbeSupport.settle(0.3)
        check(legacy.firstUserPrompt?.text == "载入到的最早一条" && legacy.firstUserPrompt?.partial == true,
              "an old host keeps the loaded earliest message and says so", String(describing: legacy.firstUserPrompt))
        legacy.loadOriginPromptIfNeeded()
        check(transport.origins.count == 2, "a host that did not answer is not asked again for the same epoch")

        let imageOrigin = unloaded("inspector-origin-image")
        defer { imageOrigin.detach() }
        imageOrigin.loadOriginPromptIfNeeded()
        transport.origins.last?.deliver(["type": "panel_origin", "version": 1, "epoch": "origin-epoch", "sequence": 30,
            "before": NSNull(), "upper": 4, "origin_complete": true,
            "events": [["type": "user_message", "seq": 2, "text": "",
                        "images": [["id": "att-9", "name": "开头那张.png", "mime": "image/png"]]],
                       ["type": "assistant_message", "seq": 3, "item": "a", "text": "答"]],
            "state": [["type": "session_started", "seq": 1, "agent": "codex", "capabilities": ["prompt"]]]])
        check(ProbeSupport.waitFor(timeout: 2) {
            imageOrigin.firstUserPrompt?.images.map(\.id) == ["att-9"] && imageOrigin.firstUserPrompt?.partial == false
        }, "the origin page carries the first message's image", String(describing: imageOrigin.firstUserPrompt))

        let workspace = WorkspaceModel()
        defer { workspace.stop() }
        workspace.ignoreSyncedWorkspaceLayoutForProbe = true
        if let session = ProbeSupport.fakeSession(id: "insp-1", socket: "/tmp/inspector-1", pid: 0, kind: .agentStream(),
                                                  title: "信息栏会话", state: "idle", createdAt: 1_700_000_000) {
            workspace.ingestForProbe([session])
            let info = workspace.sessionCardInfo("insp-1", in: workspace.activeWindow)
            check(info?.title == "信息栏会话" && info?.facts.first?.0 == "Machine", "WorkspaceModel answers the session card the inspector shows",
                  String(describing: info?.title))
        } else {
            check(false, "fake session builds")
        }

        ok = terminalInspectorChecks() && ok

        ok = floatingInspectorChecks() && ok
        return ok
    }

    @MainActor
    private static func terminalInspectorChecks() -> Bool {
        var ok = true
        func check(_ value: Bool, _ label: String, _ detail: @autoclosure () -> String = "") {
            let extra = value ? "" : detail()
            print("\(value ? "PASS" : "FAIL") \(label)\(extra.isEmpty ? "" : " —— \(extra)")")
            ok = value && ok
        }
        func decodeSession(id: String, fields: String, title: String? = nil, state: String = "idle") -> Session? {
            let escapedTitle = (title ?? id).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            let line = """
            {"seq":1,"res":"session","session":{"id":"\(id)",\(fields),\
            "title":"\(escapedTitle)","state":"\(state)","liveness":"hosted",\
            "socket":"/tmp/\(id).sock","pid":10,"created_at":1700000000}}
            """
            guard case let .response(_, .session(session))? = try? BrokerDecoder.decode(line: line) else { return nil }
            return session
        }
        func tui(_ id: String, _ argv: [String], title: String? = nil) -> Session {
            let argvJSON = String(data: try! JSONSerialization.data(withJSONObject: argv), encoding: .utf8)!
            return decodeSession(id: id, fields: "\"kind\":\"terminal\",\"command\":\(argvJSON),\"cwd\":\"/tmp\"", title: title)!
        }

        let preference = AgentInspectorPreference.shared
        if let streamSession = ProbeSupport.fakeSession(id: "sup-stream", socket: "/tmp/s1.sock", pid: 1, kind: .agentStream()),
           let codexTUI = ProbeSupport.fakeSession(id: "sup-codex", socket: "/tmp/s2.sock", pid: 2, kind: .codex, title: "Codex TUI"),
           let claudeTUI = ProbeSupport.fakeSession(id: "sup-claude", socket: "/tmp/s3.sock", pid: 3, kind: .claude, title: "Claude TUI"),
           let plainShell = ProbeSupport.fakeSession(id: "sup-zsh", socket: "/tmp/s6.sock", pid: 6, kind: .terminal, title: "zsh"),
           let webTab = ProbeSupport.fakeSession(id: "sup-web", socket: "/tmp/s7.sock", pid: 7, kind: .web, title: "Web"),
           let fileTab = ProbeSupport.fakeSession(id: "sup-file", socket: "/tmp/s8.sock", pid: 8, kind: .file, title: "File"),
           let pageTab = decodeSession(id: "sup-page", fields: "\"kind\":\"page\",\"page\":\"playlist\"", title: "Page") {
            let minimaxTUI = tui("sup-mcode", ["/usr/local/bin/texo", "minimax-tui"], title: "MiniMax Code TUI")
            let agyTUI = tui("sup-agy", ["agy"], title: "Antigravity TUI")
            check(streamSession.supportsInspector && codexTUI.supportsInspector && claudeTUI.supportsInspector
                    && minimaxTUI.supportsInspector && agyTUI.supportsInspector,
                  "Session.supportsInspector enables inspector for agent stream and TUI agent sessions")
            check(!plainShell.supportsInspector && !webTab.supportsInspector && !fileTab.supportsInspector && !pageTab.supportsInspector,
                  "Session.supportsInspector excludes plain shells, web, file, and page sessions")
        } else {
            check(false, "fake sessions for supportsInspector build")
        }

        check(AgentInspectorContent.terminalLaunchModel(for: tui("m1", ["codex", "--model", "gpt-5.3-codex"])) == "gpt-5.3-codex",
              "terminalLaunchModel parses --model <val>")
        check(AgentInspectorContent.terminalLaunchModel(for: tui("m2", ["claude", "--model=claude-opus-4-6", "修一下构建"])) == "claude-opus-4-6",
              "terminalLaunchModel parses --model=<val>")
        check(AgentInspectorContent.terminalLaunchModel(for: tui("m3", ["codex"])) == nil,
              "terminalLaunchModel returns nil without --model")
        check(AgentInspectorContent.terminalLaunchModel(for: tui("m4", ["zsh", "-lc", "claude --model opus"])) == nil,
              "terminalLaunchModel ignores shell commands")

        check(AgentInspectorContent.terminalLaunchPrompt(for: tui("p1", ["claude", "--model=claude-opus-4-6", "修一下构建"])) == "修一下构建",
              "terminalLaunchPrompt parses claude positional prompt after flags")
        check(AgentInspectorContent.terminalLaunchPrompt(for: tui("p2", ["codex", "--permission-mode", "full-access", "run tests"])) == "run tests",
              "terminalLaunchPrompt skips value flags and parses codex prompt")
        check(AgentInspectorContent.terminalLaunchPrompt(for: tui("p3", ["agy", "--prompt-interactive", "check status"])) == "check status",
              "terminalLaunchPrompt parses --prompt-interactive")
        check(AgentInspectorContent.terminalLaunchPrompt(for: tui("p4", ["/usr/local/bin/texo", "minimax-tui", "--", "-hello"])) == "-hello",
              "terminalLaunchPrompt parses texo TUI prompt after --")
        check(AgentInspectorContent.terminalLaunchPrompt(for: tui("p5", ["claude", "--", "--help"])) == "--help",
              "terminalLaunchPrompt preserves args after --")
        check(AgentInspectorContent.terminalLaunchPrompt(for: tui("n1", ["codex"])) == nil,
              "terminalLaunchPrompt returns nil for bare codex")
        check(AgentInspectorContent.terminalLaunchPrompt(for: tui("n2", ["claude", "--resume", "abc"])) == nil,
              "terminalLaunchPrompt returns nil for claude --resume")
        check(AgentInspectorContent.terminalLaunchPrompt(for: tui("n3", ["codex", "resume", "abc"])) == nil,
              "terminalLaunchPrompt returns nil for codex resume subcommand")
        check(AgentInspectorContent.terminalLaunchPrompt(for: tui("n4", ["/usr/local/bin/texo", "minimax-tui", "--pick-session"])) == nil,
              "terminalLaunchPrompt returns nil for minimax-tui --pick-session")
        check(AgentInspectorContent.terminalLaunchPrompt(for: tui("n5", ["zsh", "-lc", "claude hi"])) == nil,
              "terminalLaunchPrompt returns nil for plain shell wrapper")

        let card = SessionCardInfo(title: "TUI Session", state: "Idle", status: .paused, facts: [("Machine", "This Mac")])
        let tuiUnavailable = AgentInspectorContent(card: card, firstPromptUnavailable: "Terminal sessions don't record prompts.")
        let tuiLabels = AgentSessionInspectorView.sections(for: tuiUnavailable).flatMap(Self.texts)
        check(tuiLabels.contains(L10n.tr("Terminal sessions don't record prompts."))
                && !tuiLabels.contains(L10n.tr("No prompt yet.")),
              "firstPromptUnavailable renders terminal fallback message instead of No prompt yet",
              "\(tuiLabels)")

        let workspace = WorkspaceModel()
        defer { workspace.stop() }
        workspace.ignoreSyncedWorkspaceLayoutForProbe = true
        let tuiPromptSession = tui("tui-prompt", ["codex", "--model", "gpt-5.3-codex", "Review PR"])
        let tuiBareSession = tui("tui-bare", ["/usr/local/bin/texo", "minimax-tui"])
        workspace.ingestForProbe([tuiPromptSession, tuiBareSession])
        let container = TerminalSessionInspectorContainerNSView(frame: NSRect(x: 0, y: 0, width: 280, height: 600))
        check(container.subviews.contains { $0 === container.inspector },
              "TerminalSessionInspectorContainerNSView mounts AgentSessionInspectorView")
        container.configure(workspace: workspace, window: workspace.activeWindow, sessionID: tuiPromptSession.id,
                            mode: .hidden, inspectorWidth: AgentSessionInspectorView.defaultWidth, plain: false)
        check(container.inspector.isHidden && container.inspectorContent == nil,
              "inactive TerminalSessionInspectorContainerNSView keeps inspector hidden and skips refresh")
        container.configure(workspace: workspace, window: workspace.activeWindow, sessionID: tuiPromptSession.id,
                            mode: .docked, inspectorWidth: AgentSessionInspectorView.defaultWidth, plain: false)
        check(!container.inspector.isHidden
                && !container.inspector.floating
                && container.inspectorContent?.card?.title == tuiPromptSession.displayName
                && container.inspectorContent?.model == "gpt-5.3-codex"
                && container.inspectorContent?.firstPrompt == "Review PR"
                && container.inspectorContent?.firstPromptUnavailable == nil,
              "active TerminalSessionInspectorContainerNSView populates card, launch model, and launch prompt",
              String(describing: container.inspectorContent))
        container.configure(workspace: workspace, window: workspace.activeWindow, sessionID: tuiBareSession.id,
                            mode: .docked, inspectorWidth: AgentSessionInspectorView.defaultWidth, plain: true)
        check(container.inspector.plain
                && container.inspectorContent?.firstPrompt == nil
                && container.inspectorContent?.firstPromptUnavailable == "Terminal sessions don't record prompts.",
              "bare TUI session sets plain mode and terminal unavailable prompt fallback",
              String(describing: container.inspectorContent))
        container.inspector.beginResize(atWindowX: 500)
        container.inspector.updateResize(toWindowX: 450)
        container.inspector.endResize()
        check(preference.width == AgentSessionInspectorView.defaultWidth + 50,
              "dragging TerminalSessionInspectorContainerNSView updates shared inspector width preference",
              "\(preference.width)")
        preference.width = AgentSessionInspectorView.defaultWidth
        container.tearDown()

        let tuiBar = SessionTopBarNSView(session: tuiPromptSession, model: workspace, column: .left, openedChange: nil, remoteLabels: [:])
        tuiBar.frame = NSRect(x: 0, y: 0, width: 960, height: AppTheme.topBarHeight)
        tuiBar.layoutSubtreeIfNeeded()
        check(Self.identifiers(tuiBar).contains("agent-inspector-toggle"),
              "TUI Agent SessionTopBar shows agent-inspector-toggle")
        if let shellSession = ProbeSupport.fakeSession(id: "bar-zsh", socket: "/tmp/bar-zsh.sock", pid: 11, kind: .terminal, title: "zsh") {
            let shellBar = SessionTopBarNSView(session: shellSession, model: workspace, column: .left, openedChange: nil, remoteLabels: [:])
            shellBar.frame = NSRect(x: 0, y: 0, width: 960, height: AppTheme.topBarHeight)
            shellBar.layoutSubtreeIfNeeded()
            check(!Self.identifiers(shellBar).contains("agent-inspector-toggle"),
                  "Plain shell SessionTopBar hides agent-inspector-toggle")
        } else {
            check(false, "plain shell session builds")
        }

        let savedVisible = preference.visible
        let savedWidth = preference.width
        defer {
            preference.visible = savedVisible
            preference.width = savedWidth
        }
        preference.visible = true
        preference.width = AgentSessionInspectorView.defaultWidth

        workspace.prepareTerminalPane(for: tuiPromptSession)
        if let pane = workspace.pane(for: tuiPromptSession) {
            defer { pane.detach() }
            let deckEntry = TerminalDeckSnapshot.Entry(
                sessionID: tuiPromptSession.id,
                session: tuiPromptSession,
                pane: pane,
                column: .left,
                isFocused: true,
                isRestarting: false,
                restoresAgent: .codex,
                inspectorSessionID: tuiPromptSession.id,
                supportsInspector: true
            )
            let deckSnap = TerminalDeckSnapshot(entries: [deckEntry], focusRequests: 0)
            let deckSize = CGSize(width: 920, height: 600)
            let split = SplitGeometry(size: deckSize, rightFraction: nil)
            let hosting = NSHostingView(
                rootView: TerminalPaneDeck(
                    model: workspace,
                    window: workspace.activeWindow,
                    snap: deckSnap,
                    split: split
                )
                .frame(width: deckSize.width, height: deckSize.height, alignment: .topLeading)
                .preferredColorScheme(.dark)
            )
            hosting.frame = NSRect(origin: .zero, size: deckSize)
            let deckWindow = ProbeSupport.OffscreenWindow(
                contentRect: NSRect(x: -20_000, y: -20_000, width: deckSize.width, height: deckSize.height),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            deckWindow.contentView = hosting
            deckWindow.makeKeyAndOrderFront(nil)
            hosting.layoutSubtreeIfNeeded()
            ProbeSupport.settle(0.25)
            hosting.layoutSubtreeIfNeeded()
            defer { deckWindow.orderOut(nil) }

            let subs = Self.allSubviews(of: hosting)
            let terminalHost = subs.compactMap { $0 as? ShellCommandTerminalHost }.first
            let inspectorContainer = subs.compactMap { $0 as? TerminalSessionInspectorContainerNSView }.first
            let initialTerminalID = terminalHost.map(ObjectIdentifier.init)
            let initialSurfaceID = terminalHost.map { ObjectIdentifier($0.terminalView) }

            if let inspectorContainer, let terminalHost {
                let inspRect = inspectorContainer.inspector.convert(inspectorContainer.inspector.bounds, to: hosting)
                let termRect = terminalHost.convert(terminalHost.bounds, to: hosting)
                let alignedInspector = abs(inspRect.minX - 640) <= 1
                    && abs(inspRect.width - 280) <= 1
                    && abs(inspRect.maxX - 920) <= 1
                let alignedTerminal = abs(termRect.minX) <= 1 && abs(termRect.width - 640) <= 1
                check(alignedInspector,
                      "TerminalPaneDeck aligns inspector flush-right without horizontal shift or clipping",
                      "inspector=\(inspRect)")
                check(terminalHost.terminalView.frame == terminalHost.bounds &&
                      terminalHost.subviews.count == 1,
                      "Shell uses the whole terminal surface without a history bar")
                check(alignedTerminal,
                      "TerminalPaneDeck aligns Ghostty host flush-left alongside inspector",
                      "terminal=\(termRect)")
                check(inspectorContainer.hitTest(NSPoint(x: 40, y: 40)) == nil,
                      "TerminalPaneDeck passes through clicks outside docked inspector")

                preference.width = 340
                ProbeSupport.settle(0.25)
                hosting.layoutSubtreeIfNeeded()
                let resizedRect = inspectorContainer.inspector.convert(inspectorContainer.inspector.bounds, to: hosting)
                let resizedTermRect = terminalHost.convert(terminalHost.bounds, to: hosting)
                let currentSubs = Self.allSubviews(of: hosting)
                let currentHost = currentSubs.compactMap { $0 as? ShellCommandTerminalHost }.first
                let resizedInspectorOK = abs(resizedRect.minX - 580) <= 1
                    && abs(resizedRect.width - 340) <= 1
                    && abs(resizedRect.maxX - 920) <= 1
                let currentHostID = currentHost.map(ObjectIdentifier.init)
                let currentSurfaceID = currentHost.map { ObjectIdentifier($0.terminalView) }
                check(resizedInspectorOK,
                      "TerminalPaneDeck updates inspector frame cleanly on width change",
                      "resized=\(resizedRect) terminal=\(resizedTermRect)")
                check(currentHostID == initialTerminalID && currentSurfaceID == initialSurfaceID,
                      "TerminalPaneDeck preserves Ghostty surface host across inspector resize")

                preference.visible = false
                ProbeSupport.settle(0.2)
                hosting.layoutSubtreeIfNeeded()
                let hiddenHost = Self.allSubviews(of: hosting).compactMap { $0 as? ShellCommandTerminalHost }.first
                let hiddenHostID = hiddenHost.map(ObjectIdentifier.init)
                preference.visible = true
                ProbeSupport.settle(0.2)
                hosting.layoutSubtreeIfNeeded()
                let restoredHost = Self.allSubviews(of: hosting).compactMap { $0 as? ShellCommandTerminalHost }.first
                let restoredHostID = restoredHost.map(ObjectIdentifier.init)
                let restoredSurfaceID = restoredHost.map { ObjectIdentifier($0.terminalView) }
                let restoredRect = inspectorContainer.inspector.convert(inspectorContainer.inspector.bounds, to: hosting)
                let restoredInspectorOK = abs(restoredRect.minX - 580) <= 1
                    && abs(restoredRect.width - 340) <= 1
                    && abs(restoredRect.maxX - 920) <= 1
                check(hiddenHostID == initialTerminalID
                        && restoredHostID == initialTerminalID
                        && restoredSurfaceID == initialSurfaceID,
                      "TerminalPaneDeck preserves Ghostty surface host across inspector hide and show")
                check(restoredInspectorOK,
                      "TerminalPaneDeck restores inspector right-aligned frame when reopened",
                      "restored=\(restoredRect)")
            } else {
                check(false, "TerminalPaneDeck mounts both ShellCommandTerminalHost and TerminalSessionInspectorContainerNSView",
                      "terminalHost=\(terminalHost != nil) inspectorContainer=\(inspectorContainer != nil)")
            }
        } else {
            check(false, "WorkspaceModel prepares TerminalPane for TUI probe session")
        }

        return ok
    }

    @MainActor
    private static func floatingInspectorChecks() -> Bool {
        var ok = true
        func check(_ value: Bool, _ label: String, _ detail: @autoclosure () -> String = "") {
            let extra = value ? "" : detail()
            print("\(value ? "PASS" : "FAIL") \(label)\(extra.isEmpty ? "" : " —— \(extra)")")
            ok = value && ok
        }

        let preference = AgentInspectorPreference.shared
        let savedVisible = preference.visible
        let savedWidth = preference.width
        defer {
            preference.dismissFloating()
            preference.visible = savedVisible
            preference.width = savedWidth
        }

        preference.dismissFloating()
        preference.visible = true
        preference.width = AgentSessionInspectorView.defaultWidth

        let workspace = WorkspaceModel()
        defer { workspace.stop() }
        workspace.ignoreSyncedWorkspaceLayoutForProbe = true

        guard let streamSession = ProbeSupport.fakeSession(id: "flt-agent", socket: "/tmp/flt-agent.sock", pid: 21, kind: .agentStream(), title: "Narrow Agent"),
              let tuiSession = ProbeSupport.fakeSession(id: "flt-tui", socket: "/tmp/flt-tui.sock", pid: 22, kind: .codex, title: "Narrow TUI") else {
            check(false, "floating probe sessions build")
            return false
        }
        workspace.ingestForProbe([streamSession, tuiSession])

        let narrowTarget = AgentInspectorFloatingTarget(windowID: workspace.activeWindow.id, column: .left, sessionID: streamSession.id)
        let otherTarget = AgentInspectorFloatingTarget(windowID: workspace.activeWindow.id, column: .right, sessionID: streamSession.id)

        check(!preference.canDock(inPaneWidth: 540) && !preference.shows(inPaneWidth: 540),
              "narrow pane width disables docked inspector without changing visible preference")
        check(preference.displayMode(inPaneWidth: 540, target: narrowTarget) == .hidden
                && !preference.isActive(inPaneWidth: 540, target: narrowTarget),
              "narrow pane defaults to hidden inspector mode")
        preference.toggle(inPaneWidth: 540, target: narrowTarget)
        check(preference.displayMode(inPaneWidth: 540, target: narrowTarget) == .floating
                && preference.displayMode(inPaneWidth: 540, target: otherTarget) == .hidden
                && preference.isActive(inPaneWidth: 540, target: narrowTarget)
                && preference.visible,
              "toggle in narrow pane opens ephemeral floating mode for matching target only")
        preference.toggle(inPaneWidth: 540, target: otherTarget)
        check(preference.floatingTarget == otherTarget,
              "toggling another column switches floating target cleanly")
        preference.toggle(inPaneWidth: 540, target: otherTarget)
        check(preference.floatingTarget == nil && preference.visible,
              "toggling same narrow target again dismisses floating without mutating visible")

        preference.visible = false
        preference.toggle(inPaneWidth: 540, target: narrowTarget)
        check(preference.displayMode(inPaneWidth: 540, target: narrowTarget) == .floating && !preference.visible,
              "floating toggle still opens when wide visible preference is off without enabling wide visible")
        preference.dismissFloating()
        preference.visible = true

        let stream = AgentStreamModel(probeSessionID: streamSession.id, agentTool: "codex", connection: UIGallery.Wire())
        defer { stream.detach() }
        for line in UIGallery.started + [
            #"{"type":"user_message","seq":3,"text":"Check floating inspector overlay in narrow window."}"#,
            #"{"type":"assistant_delta","seq":4,"text":"Working on it."}"#,
        ] { stream.ingestForProbe(line) }
        stream.paneGate.setVisible(true)

        let paneWidth: CGFloat = 540
        let paneHeight: CGFloat = 600
        let barHeight = AppTheme.topBarHeight
        let container = NSView(frame: NSRect(origin: .zero, size: NSSize(width: paneWidth, height: barHeight + paneHeight)))
        let bar = SessionTopBarNSView(session: streamSession, model: workspace, column: .left, openedChange: nil, remoteLabels: [:])
        bar.windowState = workspace.activeWindow
        bar.frame = NSRect(x: 0, y: 0, width: paneWidth, height: barHeight)
        let pane = AgentStreamPaneNSView(model: stream)
        defer { pane.stop() }
        pane.frame = NSRect(x: 0, y: barHeight, width: paneWidth, height: paneHeight)
        pane.attachInspector(workspace: workspace, sessionID: streamSession.id, window: workspace.activeWindow, column: .left)
        container.addSubview(bar)
        container.addSubview(pane)

        let win = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: paneWidth, height: barHeight + paneHeight),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        win.contentView = container
        win.makeKeyAndOrderFront(nil)
        bar.layoutSubtreeIfNeeded()
        pane.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.15)
        defer { win.orderOut(nil) }

        let composer = pane.subviews.first { $0 is AgentComposerContainerNSView }
        let toggleButton = Self.firstView(bar, identifier: "agent-inspector-toggle") as? NativeCustomButton
        let inspectorView = pane.subviews.compactMap { $0 as? AgentSessionInspectorView }.first

        check(!pane.isInspectorShown && !pane.isInspectorFloating,
              "narrow AgentStreamPaneNSView hides inspector by default")
        check((composer?.frame.width ?? 0) >= paneWidth - 1,
              "narrow AgentStreamPaneNSView gives full width to composer when hidden", "\(composer?.frame ?? .zero)")
        check(toggleButton != nil && toggleButton?.normalFill == .clear,
              "narrow top bar toggle shows off state before floating is opened")

        toggleButton?.onTap?()
        ProbeSupport.settle(0.15)
        bar.layoutSubtreeIfNeeded()
        pane.layoutSubtreeIfNeeded()

        let floatingFrame = inspectorView?.frame ?? .zero
        let expectedFrame = AgentSessionInspectorView.floatingFrame(inPaneBounds: pane.bounds, width: AgentSessionInspectorView.defaultWidth)
        let floatingLayoutOK = abs(floatingFrame.minY - 8) <= 1
            && abs(floatingFrame.maxX - (paneWidth - 8)) <= 1
            && abs(floatingFrame.maxY - (paneHeight - 8)) <= 1
            && abs(floatingFrame.width - expectedFrame.width) <= 1
        check(pane.isInspectorShown && pane.isInspectorFloating && pane.subviews.last === inspectorView,
              "top bar toggle opens floating inspector on top of AgentStreamPaneNSView")
        check(floatingLayoutOK,
              "floating AgentStreamPaneNSView inspector uses 8pt right/top/bottom margins",
              "frame=\(floatingFrame) expected=\(expectedFrame)")
        check((composer?.frame.width ?? 0) >= paneWidth - 1,
              "composer retains full narrow width behind floating inspector", "\(composer?.frame ?? .zero)")
        check(toggleButton?.normalFill != .clear,
              "top bar toggle turns active while narrow floating inspector is open")

        if let inspectorView {
            inspectorView.beginResize(atWindowX: 400)
            inspectorView.updateResize(toWindowX: 360)
            inspectorView.endResize()
            ProbeSupport.settle(0.1)
            pane.layoutSubtreeIfNeeded()
            let resizedFloatingWidthOK = preference.width == AgentSessionInspectorView.defaultWidth + 40
                && abs(inspectorView.frame.width - (AgentSessionInspectorView.defaultWidth + 40)) <= 1
            check(resizedFloatingWidthOK,
                  "resizing floating inspector updates card width within narrow pane",
                  "pref=\(preference.width) frame=\(inspectorView.frame)")
            preference.width = AgentSessionInspectorView.defaultWidth
            ProbeSupport.settle(0.1)
            pane.layoutSubtreeIfNeeded()

            let cardWindowCenter = inspectorView.convert(NSPoint(x: inspectorView.bounds.midX, y: inspectorView.bounds.midY), to: nil)
            let insideKeepsOpen = !inspectorView.shouldDismissFloatingClick(inWindowPoint: cardWindowCenter, hitView: inspectorView)
            let togglePoint = toggleButton.map { $0.convert(NSPoint(x: $0.bounds.midX, y: $0.bounds.midY), to: nil) } ?? .zero
            let toggleKeepsToButton = !inspectorView.shouldDismissFloatingClick(inWindowPoint: togglePoint, hitView: toggleButton)
            let outsidePoint = pane.convert(NSPoint(x: 20, y: 120), to: nil)
            let outsideDismisses = inspectorView.shouldDismissFloatingClick(inWindowPoint: outsidePoint, hitView: pane)
            check(insideKeepsOpen && toggleKeepsToButton && outsideDismisses,
                  "floating click check preserves inside/toggle clicks and marks outside clicks for dismissal",
                  "in=\(insideKeepsOpen) toggle=\(toggleKeepsToButton) out=\(outsideDismisses)")

            if let outsideEvent = NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: outsidePoint,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: win.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            ) {
                let returned = inspectorView.handleLocalMouseDown(outsideEvent)
                check(returned === outsideEvent && preference.floatingTarget == nil,
                      "outside click dismisses floating inspector while letting click pass through")
            }

            toggleButton?.onTap?()
            ProbeSupport.settle(0.1)
            pane.layoutSubtreeIfNeeded()
            if let escEvent = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: win.windowNumber,
                context: nil,
                characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}",
                isARepeat: false,
                keyCode: 53
            ) {
                let handled = inspectorView.handleLocalKeyDown(escEvent)
                check(handled == nil && preference.floatingTarget == nil && preference.visible,
                      "Esc dismisses floating inspector, consumes key event, and preserves wide visible preference")
            }

            toggleButton?.onTap?()
            ProbeSupport.settle(0.1)
            check(Self.firstView(inspectorView, identifier: "agent-inspector-collapse") == nil,
                  "floating inspector omits redundant inner collapse button in macOS 26 shell")
            toggleButton?.onTap?()
            ProbeSupport.settle(0.1)
            check(preference.floatingTarget == nil && preference.visible,
                  "toolbar toggle button dismisses floating inspector without turning off wide visible")

            toggleButton?.onTap?()
            ProbeSupport.settle(0.1)
            pane.frame.size.width = 960
            pane.layoutSubtreeIfNeeded()
            ProbeSupport.settle(0.15)
            check(pane.isInspectorShown && !pane.isInspectorFloating && preference.floatingTarget == nil,
                  "widening pane clears floating target and restores docked inspector cleanly")
        } else {
            check(false, "AgentSessionInspectorView mounted for narrow floating checks")
        }

        preference.dismissFloating()
        preference.visible = true
        preference.width = AgentSessionInspectorView.defaultWidth
        workspace.prepareTerminalPane(for: tuiSession)
        if let termPane = workspace.pane(for: tuiSession) {
            defer { termPane.detach() }
            let entry = TerminalDeckSnapshot.Entry(
                sessionID: tuiSession.id,
                session: tuiSession,
                pane: termPane,
                column: .left,
                isFocused: true,
                isRestarting: false,
                restoresAgent: .codex,
                inspectorSessionID: tuiSession.id,
                supportsInspector: true
            )
            let snap = TerminalDeckSnapshot(entries: [entry], focusRequests: 0)
            let deckSize = CGSize(width: 560, height: 600)
            let split = SplitGeometry(size: deckSize, rightFraction: nil)
            let hosting = NSHostingView(
                rootView: TerminalPaneDeck(
                    model: workspace,
                    window: workspace.activeWindow,
                    snap: snap,
                    split: split
                )
                .frame(width: deckSize.width, height: deckSize.height, alignment: .topLeading)
                .preferredColorScheme(.dark)
            )
            hosting.frame = NSRect(origin: .zero, size: deckSize)
            let deckWin = ProbeSupport.OffscreenWindow(
                contentRect: NSRect(x: -20_000, y: -20_000, width: deckSize.width, height: deckSize.height),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            deckWin.contentView = hosting
            deckWin.makeKeyAndOrderFront(nil)
            hosting.layoutSubtreeIfNeeded()
            ProbeSupport.settle(0.25)
            hosting.layoutSubtreeIfNeeded()
            defer { deckWin.orderOut(nil) }

            let subs = Self.allSubviews(of: hosting)
            let hostView = subs.compactMap { $0 as? ShellCommandTerminalHost }.first
            let inspContainer = subs.compactMap { $0 as? TerminalSessionInspectorContainerNSView }.first
            let hostID = hostView.map(ObjectIdentifier.init)
            let surfaceID = hostView.map { ObjectIdentifier($0.terminalView) }

            if let hostView, let inspContainer {
                let initialTermRect = hostView.convert(hostView.bounds, to: hosting)
                let initialHiddenOK = inspContainer.inspector.isHidden
                    && abs(initialTermRect.width - 560) <= 1
                    && inspContainer.hitTest(NSPoint(x: 40, y: 40)) == nil
                check(initialHiddenOK,
                      "narrow TerminalPaneDeck hides inspector by default and keeps full 560pt Ghostty width",
                      "term=\(initialTermRect)")

                let tuiTarget = AgentInspectorFloatingTarget(windowID: workspace.activeWindow.id, column: .left, sessionID: tuiSession.id)
                preference.toggle(inPaneWidth: 560, target: tuiTarget)
                ProbeSupport.settle(0.25)
                hosting.layoutSubtreeIfNeeded()

                let floatingInsp = inspContainer.inspector.convert(inspContainer.inspector.bounds, to: hosting)
                let floatingTerm = hostView.convert(hostView.bounds, to: hosting)
                let currentHost = Self.allSubviews(of: hosting).compactMap { $0 as? ShellCommandTerminalHost }.first
                let passThroughPoint = inspContainer.convert(NSPoint(x: 40, y: 200), to: inspContainer.superview)
                let cardHitPoint = inspContainer.convert(
                    NSPoint(x: inspContainer.inspector.frame.midX, y: inspContainer.inspector.frame.midY),
                    to: inspContainer.superview
                )
                let expectedTop = AppTheme.topBarHeight + 1 + AgentSessionInspectorView.floatingInset
                let floatingFrameOK = inspContainer.inspector.floating
                    && !inspContainer.inspector.isHidden
                    && abs(inspContainer.inspector.frame.minY - AgentSessionInspectorView.floatingInset) <= 1
                    && abs(floatingInsp.minY - expectedTop) <= 1
                    && abs(floatingInsp.maxX - 552) <= 1
                    && abs(floatingInsp.maxY - 592) <= 1
                    && abs(floatingInsp.width - 280) <= 1
                let floatingTermOK = abs(floatingTerm.width - 560) <= 1
                    && currentHost.map(ObjectIdentifier.init) == hostID
                    && currentHost.map { ObjectIdentifier($0.terminalView) } == surfaceID
                check(floatingFrameOK,
                      "narrow TerminalPaneDeck opens floating inspector card with 8pt margins",
                      "insp=\(floatingInsp)")
                check(floatingTermOK,
                      "narrow TerminalPaneDeck preserves Ghostty width and identity behind floating inspector",
                      "term=\(floatingTerm)")
                check(inspContainer.hitTest(passThroughPoint) == nil && inspContainer.hitTest(cardHitPoint) != nil,
                      "TerminalSessionInspectorContainerNSView passes left clicks through and hits floating card")

                preference.width = 330
                ProbeSupport.settle(0.2)
                hosting.layoutSubtreeIfNeeded()
                let resizedInsp = inspContainer.inspector.convert(inspContainer.inspector.bounds, to: hosting)
                let afterResizeHost = Self.allSubviews(of: hosting).compactMap { $0 as? ShellCommandTerminalHost }.first
                let resizedOK = abs(resizedInsp.width - 330) <= 1
                    && abs(resizedInsp.maxX - 552) <= 1
                    && afterResizeHost.map(ObjectIdentifier.init) == hostID
                    && afterResizeHost.map { ObjectIdentifier($0.terminalView) } == surfaceID
                check(resizedOK,
                      "narrow TerminalPaneDeck resizes floating inspector cleanly without recreating Ghostty",
                      "resized=\(resizedInsp)")

                preference.dismissFloating()
                ProbeSupport.settle(0.2)
                hosting.layoutSubtreeIfNeeded()
                let afterDismissHost = Self.allSubviews(of: hosting).compactMap { $0 as? ShellCommandTerminalHost }.first
                let dismissedOK = inspContainer.inspector.isHidden
                    && afterDismissHost.map(ObjectIdentifier.init) == hostID
                    && afterDismissHost.map { ObjectIdentifier($0.terminalView) } == surfaceID
                check(dismissedOK,
                      "dismissing floating inspector in TerminalPaneDeck keeps Ghostty intact")
            } else {
                check(false, "narrow TerminalPaneDeck mounts ShellCommandTerminalHost and inspector container")
            }
        } else {
            check(false, "WorkspaceModel prepares TerminalPane for narrow floating probe")
        }

        return ok
    }

    @MainActor
    private static func allSubviews(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(allSubviews)
    }

    @MainActor
    private static func identifiers(_ view: NSView) -> [String] {
        var out: [String] = []
        let id = view.accessibilityIdentifier()
        if !id.isEmpty { out.append(id) }
        for sub in view.subviews { out += identifiers(sub) }
        return out
    }

    @MainActor
    private static func firstView(_ view: NSView, identifier: String) -> NSView? {
        if view.accessibilityIdentifier() == identifier { return view }
        for sub in view.subviews {
            if let hit = firstView(sub, identifier: identifier) { return hit }
        }
        return nil
    }

    @MainActor
    private static func texts(_ view: NSView) -> [String] {
        var out: [String] = []
        if let field = view as? NSTextField { out.append(field.stringValue) }
        for sub in view.subviews { out += texts(sub) }
        return out
    }
}
