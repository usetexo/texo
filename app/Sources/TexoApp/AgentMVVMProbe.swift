import AppKit
import Combine
import TexoCore
import SwiftUI

/// Tests presentation intent with fake services, then exercises the production view off-screen.
enum AgentMVVMProbe {
    private enum Failure: Error { case rejected }
    private struct CachedValue: Codable, Sendable, Equatable { let text: String }
    private final class Connection: AgentPanelConnection, @unchecked Sendable {
        var fail = false
        var commands: [[String: Any]] = []
        func send(_ object: [String: Any]) throws {
            if fail { throw Failure.rejected }
            commands.append(object)
        }
        func detach() {}
    }
    @MainActor
    private final class LogService: AgentLogExporting {
        var calls = 0
        var fail = false
        var directoryChecks = 0
        func directoryExists(sessionID: String) async -> Bool { directoryChecks += 1; return true }
        func export(sessionID: String) async throws -> URL {
            calls += 1
            if fail { throw Failure.rejected }
            return URL(fileURLWithPath: "/tmp/isolated-report")
        }
    }
    private actor Started {
        var value = false
        func mark() { value = true }
    }
    private struct ImageLoader: AgentMarkdownImageLoading {
        let started = Started()
        func load(
            _ source: AgentMarkdownImage, directory: String?, remote: String?,
            files: any RemoteFileReading, allowRemoteFetch: Bool
        ) async throws -> AgentMarkdownImageLoader.Loaded {
            if source.name == "old" {
                await started.mark()
                try? await Task.sleep(for: .milliseconds(40))
                throw Failure.rejected
            }
            let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            return .init(image: context.makeImage()!)
        }
    }
    private struct VisualizationLoader: AgentVisualizationLoading {
        let started = Started()
        func load(_ source: AgentVisualization) async throws -> String {
            if source.name == "old.html" {
                await started.mark()
                try? await Task.sleep(for: .milliseconds(40))
                throw Failure.rejected
            }
            return "<p>current</p>"
        }
    }
    private struct RemoteFiles: RemoteFileReading {
        var body: String? = "<p>remote</p>"
        func data(remote: String, path: String, limit: Int) async throws -> Data {
            guard let body else { throw RemoteFileError.failed("\(remote) 未连接") }
            return Data(body.utf8)
        }
        func attachment(remote: String, session: String, name: String, limit: Int) async throws -> Data {
            try await data(remote: remote, path: name, limit: limit)
        }
    }

    private struct Cache: AgentPanelCaching {
        func load<Value: Decodable & Sendable>(identity: String, as: Value.Type) async -> Value? { nil }
        func save<Value: Encodable & Sendable>(_ value: Value, identity: String) {}
    }
    private struct Transport: AgentPanelTransport {
        let connection: Connection
        func connect(target: AttachTarget, agentSync: AgentSyncRequest?, onOutput: @escaping SessionConnection.OnOutput,
                     onExit: @escaping SessionConnection.OnExit, onClose: @escaping @Sendable () -> Void,
                     onError: @escaping @Sendable (String) -> Void) throws -> any AgentPanelConnection {
            onOutput(Data("{\"type\":\"session_started\",\"seq\":0}\n".utf8), .output)
            return connection
        }
    }
    @MainActor private final class BrowserHost: AgentBrowserHosting {
        var isAvailable = true
        var hostID = ""
        var reply: (([String: Any]) -> Void)?
        var shown = false
        var received = false
        var disposed = false
        var tabIDs: [String] = []
        func closeTabs(_ ids: [String]) { tabIDs.removeAll { ids.contains($0) } }
        func show() { shown = true }
        func receive(_ event: [String: Any]) { received = true }
        func cancel() {}
        func connectionLost() {}
        func dispose() { disposed = true }
    }
    @MainActor private final class ComputerHost: AgentComputerHosting {
        var hostID = ""
        var reply: (([String:Any]) -> Void)?
        var received = false
        var cancelled = false
        var disposed = false
        func receive(_ event: [String:Any]) { received = true }
        func cancel() { cancelled = true }
        func dispose() { disposed = true }
    }
    @MainActor private final class Paints { var count = 0 }
    @MainActor private struct CountedPane: View {
        let model: AgentStreamModel
        let paints: Paints
        @ObservedObject var gate: AgentPaneGate
        var body: some View {
            paints.count += 1
            return AgentStreamView(model: model)
        }
    }

    @MainActor static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("chat-mvvm")
        defer { ProbeSupport.releaseProbeRoot(root) }
        var ok = true
        func check(_ name: String, _ value: Bool) { print("\(value ? "PASS" : "FAIL") \(name)"); ok = value && ok }
        func feed(_ model: AgentStreamModel, _ event: [String: Any]) {
            model.ingestForProbe(String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        }
        let wire = Connection()
        let model = AgentStreamModel(probeSessionID: "mvvm",taskSessionCreated:123, connection: wire)
        defer { model.detach() }
        feed(model, ["type": "session_started", "seq": 1, "agent": "texo-agent", "runtime_epoch":"runtime-native-mvvm","capabilities": ["prompt", "files", "background_tasks", "user_input","task_control_v1","task_control_consumption_v1"]])
        feed(model, ["type": "configuration_applied", "seq": 2, "model": "test"])
        model.composer.draft = "保留输入"
        model.attach(data: Data("attachment".utf8), name: "a.txt", mime: "text/plain")
        wire.fail = true
        check("failed write keeps draft and attachments", !model.composer.submit(using: model.send)
              && model.composer.draft == "保留输入" && model.pendingFiles.count == 1 && model.error != nil)
        check("composer presents a failed send without clearing the draft", model.composer.feedbackError == model.error
              && model.composer.draft == "保留输入")
        wire.fail = false
        check("accepted prompt clears its draft and attachments", model.composer.submit(using: model.send)
              && model.composer.draft.isEmpty && model.pendingFiles.isEmpty && model.composer.feedbackError == nil
              && wire.commands.last?["type"] as? String == "prompt")
        let disconnected = AgentStreamModel(probeSessionID: "offline")
        feed(disconnected, ["type": "configuration_applied", "seq": 1, "model": "test"])
        disconnected.composer.draft = "断线草稿"
        check("disconnected composer cannot submit", !disconnected.canSubmit(disconnected.composer.draft)
              && !disconnected.composer.submit(using: disconnected.send) && disconnected.composer.draft == "断线草稿")
        var layoutRequests = 0
        let request = model.layoutRequests.sink { if case .preserveReadingPosition = $0 { layoutRequests += 1 } }
        model.toggleGroup(10)
        check("expansion publishes intent without a mounted native view", layoutRequests == 1 && model.expandedGroups[10] == true)
        withExtendedLifetime(request) {}

        model.bindBackgroundTaskWindow(UUID())
        let tasks: [[String: Any]] = [
            ["id": "worker", "state": "waiting","control_instance":"worker-native-a","control_version":3,"generation":1,"pending": ["type": "user_input_required", "request_id": "question","seq":10]],
            ["id": "approval", "state": "waiting","control_instance":"worker-native-b","control_version":3,"generation":1,"pending": ["type": "approval_required", "approval_id": "permission","seq":11]],
            ["id": "readonly", "state": "running", "read_only": true]
        ]
        feed(model, ["type": "tasks_updated", "seq": 3,"provider":"texo-agent", "tasks": tasks])
        let controls = model.backgroundTaskControls
        let target=controls.targets["worker"]!
        controls.setDraft("回答",target:target)
        wire.fail = true
        check("rejected task command preserves its reply", !model.controlBackgroundTask(.send(target,"回答")) && controls.drafts["worker"] == "回答")
        let first=wire.commands.count
        wire.fail = false
        check("unknown task is not replayed", !model.controlBackgroundTask(.send(target,"回答")) && wire.commands.count==first)
        // Explicit original query may resolve a previously unknown request.
        let original=controls.unresolved.first!.request
        feed(model,["type":"task_control_receipt","seq":30,"receipt_version":2,"request":try! JSONSerialization.jsonObject(with:JSONEncoder().encode(original)),"phase":"confirmed"])
        check("task reply resolves the current request in the ViewModel", controls.drafts["worker"] == "" && original.pending?.id=="question" && original.answers?["answer"]=="回答")
        check("typed task approval maps to the protocol", model.controlBackgroundTask(.approve(controls.targets["approval"]!)) && (wire.commands.last?["request"] as? [String:Any])?["decision"] as? String=="allow_once")
        let count=wire.commands.count
        check("read-only and missing workers reject commands", controls.targets["readonly"]==nil && controls.targets["missing"]==nil && wire.commands.count==count)
        controls.selectedTaskID = "worker"
        feed(model, ["type": "tasks_updated", "seq": 4, "tasks": []])
        check("task selection follows the latest snapshot", controls.selectedTaskID == nil)

        feed(model, ["type": "approval_required", "seq": 5, "approval_id": "confirm", "call_id": "call", "name": "shell", "summary": "echo test"])
        wire.fail = true
        check("failed approval remains actionable", !model.decide("allow_once") && model.pendingApproval?.id == "confirm")
        wire.fail = false
        check("accepted approval clears its card", model.decide("allow_once") && model.pendingApproval == nil)
        feed(model, ["type": "user_input_required", "seq": 6, "request_id": "terminal", "questions": [["id": "q", "question": "continue", "options": []]]])
        wire.fail = true
        model.respond(.terminal(.key(.enter)), requestID: "terminal", menuIdentity: nil)
        check("failed questionnaire response remains actionable", model.pendingUserInput?.id == "terminal")
        wire.fail = false
        model.respond(.terminal(.key(.enter)), requestID: "terminal", menuIdentity: nil)
        check("terminal intent is encoded outside the card", model.pendingUserInput == nil
              && (wire.commands.last?["answers"] as? [String: String])?["Claude 需要终端交互"] == "继续（Enter）")

        let questionnaire = AgentQuestionnaireViewModel()
        let question = AgentStreamUserInput.Question(id: "q", header: "题目", question: "选一项", options: [.init(label: "A", description: ""), .init(label: "B", description: "")], multiSelect: false)
        let form = AgentStreamUserInput(id: "input", callID: "", questions: [question])
        check("questionnaire starts incomplete", !questionnaire.complete(form))
        questionnaire.toggle("B", in: question)
        check("questionnaire builds answers outside the view", questionnaire.complete(form) && questionnaire.answers(form) == ["q": "B"])
        questionnaire.custom["q"] = " 自定义 "
        check("custom answer takes precedence", questionnaire.answers(form) == ["q": "自定义"])

        let config = CtxAgentConfigurationViewModel(configuration: nil)
        config.modelID = "test"; config.apiKey = "temporary"; config.baseURL = "https://example.com/v1"
        check("configuration validates an ordinary provider", config.valid)
        config.baseURL = "https://user:pass@example.com/v1"
        check("configuration rejects URL credentials", !config.valid)
        config.provider = "opencode-go"
        check("provider change resets dependent draft fields", config.apiKey.isEmpty && config.modelID == "kimi-k2.6")

        let logService = LogService()
        let logs = CtxAgentLogsViewModel(sessionID: "mvvm", remote: nil, service: logService)
        var asyncDone = false
        Task {
            await logs.refreshDirectory()
            let report = await logs.export()
            check("logs use an injected export service", logs.directoryExists && report?.path == "/tmp/isolated-report" && !logs.exporting && logService.calls == 1)
            logService.fail = true
            check("export failures return to a retryable state", await logs.export() == nil && !logs.exporting && logs.status == L10n.tr("Could not export logs: %@", Failure.rejected.localizedDescription))
            let remote = CtxAgentLogsViewModel(sessionID: "remote", remote: "host", service: logService)
            let calls = logService.calls
            let directoryChecks = logService.directoryChecks
            await remote.refreshDirectory()
            check("remote logs never access the local exporter or directory", await remote.export() == nil && logService.calls == calls && logService.directoryChecks == directoryChecks)
            let cache = AgentPanelCacheStore(directory: root.appendingPathComponent("cache"))
            let value = CachedValue(text: "缓存内容")
            cache.save(value, identity: "session")
            let cacheDeadline = Date().addingTimeInterval(1)
            var restored: CachedValue?
            repeat {
                restored = await cache.load(identity: "session", as: CachedValue.self)
                if restored == value { break }
                await Task.yield()
            } while Date() < cacheDeadline
            check("cache service round-trips the unchanged wire schema", restored == value)
            let original = root.appendingPathComponent("original.bin")
            let saved = root.appendingPathComponent("saved.bin")
            let bytes = Data([0, 255, 10, 128, 64])
            try! bytes.write(to: original)
            do {
                try await AgentImageFileService().saveOriginal(from: original, to: saved)
                check("saving an original preserves its exact bytes", (try? Data(contentsOf: saved)) == bytes)
            } catch { check("saving an original preserves its exact bytes", false) }
            let preview = AgentImagePreviewViewModel()
            await preview.save(from: original, to: root.appendingPathComponent("missing-parent/image.bin"))
            check("image save failure retains an actionable local error", preview.saveError != nil && !preview.saving)
            await preview.save(from: original, to: saved)
            check("successful image save clears only its failure", preview.saveError == nil && (try? Data(contentsOf: saved)) == bytes)
            let imageLoader = ImageLoader()
            let images = AgentMarkdownImageViewModel(loader: imageLoader)
            let oldImage = AgentMarkdownImage(destination: URL(fileURLWithPath: "/tmp/old.png"), name: "old")
            let newImage = AgentMarkdownImage(destination: URL(fileURLWithPath: "/tmp/new.png"), name: "new")
            let oldImageJob = Task { await images.load(oldImage, directory: nil, remote: nil, remoteFiles: RemoteFiles()) }
            while !(await imageLoader.started.value) { await Task.yield() }
            await images.load(newImage, directory: nil, remote: nil, remoteFiles: RemoteFiles())
            await oldImageJob.value
            check("late image failure cannot overwrite a newer result", images.image != nil && images.failure == nil)
            let visualizationLoader = VisualizationLoader()
            let visualizations = AgentVisualizationViewModel(loader: visualizationLoader)
            let oldVisualization = AgentVisualization.parse("\u{e200}visualize\u{e202}{\"path\":\"/tmp/old.html\"}\u{e201}")!
            let newVisualization = AgentVisualization.parse("\u{e200}visualize\u{e202}{\"path\":\"/tmp/new.html\"}\u{e201}")!
            let oldVisualizationJob = Task { await visualizations.load(oldVisualization, remote: nil, files: RemoteFiles()) }
            while !(await visualizationLoader.started.value) { await Task.yield() }
            await visualizations.load(newVisualization, remote: nil, files: RemoteFiles())
            await oldVisualizationJob.value
            check("late visualization failure cannot overwrite a newer result", visualizations.html == "<p>current</p>" && visualizations.failure == nil)
            await visualizations.load(newVisualization, remote: "host", files: RemoteFiles())
            check("remote preview reads the file on the machine that wrote it",
                  visualizations.html == "<p>remote</p>" && visualizations.failure == nil)
            await visualizations.load(newVisualization, remote: "host", files: RemoteFiles(body: nil))
            check("an unreachable machine says why instead of showing nothing",
                  visualizations.html == nil && visualizations.failure != nil)
            visualizations.refresh()
            let browser = BrowserHost()
            let computer = ComputerHost()
            let browserConnection = Connection()
            let browserModel = AgentStreamModel(sessionID: "browser", hostIdentity: "test", target: .direct(socket: "unused"),
                transport: Transport(connection: browserConnection), panelCache: Cache(), browserHost: browser, computerHost: computer)
            // The production constructor restores its cache asynchronously before connecting.
            let connectDeadline = Date().addingTimeInterval(1)
            while !browserModel.connected, Date() < connectDeadline { await Task.yield() }
            feed(browserModel, ["type": "session_started", "seq": 1, "agent": "texo-agent", "capabilities": ["browser_host", "computer_host"]])
            browserModel.showBrowser()
            feed(browserModel, ["type": "browser_requested", "seq": 2])
            check("browser hosting uses an injected coordinator", browserModel.supportsBrowser && !browser.hostID.isEmpty && browser.shown && browser.received)
            feed(browserModel, ["type":"computer_requested","seq":3])
            check("computer host negotiates and routes independently of Chromium", !computer.hostID.isEmpty && computer.received
                && browserConnection.commands.contains { $0["type"] as? String == "computer_host" })
            browserModel.cancel()
            check("stop immediately cancels native desktop input", computer.cancelled)
            browserModel.detach()
            check("session teardown disposes desktop host", computer.disposed)
            check("session teardown disposes the browser host", browser.disposed)
            asyncDone = true
        }
        check("async service checks completed", ProbeSupport.waitFor(timeout: 3) { asyncDone })

        // Real production view: draft changes reach the input but do not invalidate the transcript root.
        let paints = Paints()
        let window = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 640), styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: CountedPane(model: model, paints: paints, gate: model.paneGate))
        window.contentView = host; window.orderFront(nil)
        ProbeSupport.settle(0.3)
        let before = paints.count
        model.composer.draft = "单独刷新输入区"
        ProbeSupport.settle(0.15)
        func input(_ view: NSView) -> PastingTextView? {
            (view as? PastingTextView) ?? view.subviews.lazy.compactMap(input).first
        }
        check("typing updates only the composer subtree", paints.count == before && input(host)?.string == "单独刷新输入区")
        window.contentView = NSHostingView(rootView: AgentStreamView(model: model))
        ProbeSupport.settle(0.2)
        check("remount restores the session-owned draft", model.composer.draft == "单独刷新输入区" && window.contentView.flatMap(input)?.string == "单独刷新输入区")

        // A task's Markdown state must survive destruction of its expanded result subtree.
        let nested = AgentStreamModel(probeSessionID: "nested")
        feed(nested, ["type": "subagent_started", "seq": 1, "parent_call": "d", "index": 0, "task": "测试内部折叠"])
        feed(nested, ["type": "subagent_completed", "seq": 2, "parent_call": "d", "index": 0, "result": ["ok": true, "answer": "<details><summary>内部证据</summary>内部正文</details>"]])
        guard let snapshot = nested.snapshots.first, case .subtasks = snapshot.kind else { check("nested fixture exists", false); return false }
        nested.toggleSubtasks(snapshot.id)
        let key = "\(snapshot.id)/subtask-0.0"
        nested.markdownDetailsState.set(true, for: key)
        window.contentView = NSHostingView(rootView: AgentStreamView(model: nested))
        ProbeSupport.settle(0.2)
        func prose(_ view: NSView) -> String {
            if let value = view as? AgentProseTextView { return value.string }
            return view.subviews.map(prose).joined(separator: "\n")
        }
        check("nested Markdown reads the shared state", window.contentView.map(prose)?.contains("内部正文") == true)
        nested.toggleSubtasks(snapshot.id); ProbeSupport.settle(0.1)
        nested.toggleSubtasks(snapshot.id); ProbeSupport.settle(0.2)
        check("outer collapse does not erase inner expansion", window.contentView.map(prose)?.contains("内部正文") == true)
        nested.markdownDetailsState.set(false, for: key); ProbeSupport.settle(0.15)
        check("shared-state changes update an existing nested view", window.contentView.map(prose)?.contains("内部正文") == false)
        nested.detach()

        // Regression: mounted user-input card must not churn in an idle background-task sync loop,
        // and option clicks + custom text input must remain interactive across settles and draft edits.
        let qWire = Connection()
        let qModel = AgentStreamModel(probeSessionID: "question-loop", taskSessionCreated: 456, connection: qWire)
        defer { qModel.detach() }
        feed(qModel, ["type": "session_started", "seq": 1, "agent": "codex", "capabilities": ["prompt", "user_input", "steer"]])
        feed(qModel, ["type": "configuration_applied", "seq": 2, "model": "gpt-5"])
        feed(qModel, [
            "type": "user_input_required",
            "seq": 3,
            "request_id": "req-ssh",
            "call_id": "call-ssh",
            "delivery": "async",
            "questions": [[
                "id": "q0",
                "header": "问题",
                "question": "请提供可用的 SSH 别名。",
                "options": [
                    ["label": "已恢复 demo.dev SSH 访问", "description": ""],
                    ["label": "暂时没有运维权限", "description": ""]
                ],
                "multi_select": false
            ]]
        ])
        let qWindow = ProbeSupport.OffscreenWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 640), styleMask: [.borderless], backing: .buffered, defer: false)
        defer { qWindow.orderOut(nil) }
        let qPane = AgentStreamPaneNSView(model: qModel)
        qPane.windowID = UUID()
        qPane.frame = NSRect(x: 0, y: 0, width: 900, height: 640)
        let qHost = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 640))
        qHost.addSubview(qPane)
        qWindow.contentView = qHost
        qWindow.orderFront(nil)
        qHost.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.2)

        final class NotifyCounter: NSObject { var count = 0 }
        let counter = NotifyCounter()
        qModel.backgroundTaskControls.observeDirectly(counter) { counter.count += 1 }
        func findCard(_ view: NSView) -> NativeUserInputCardView? {
            (view as? NativeUserInputCardView) ?? view.subviews.lazy.compactMap(findCard).first
        }
        func allButtons(_ view: NSView) -> [NativeCustomButton] {
            var out: [NativeCustomButton] = []
            if let btn = view as? NativeCustomButton { out.append(btn) }
            for sub in view.subviews { out += allButtons(sub) }
            return out
        }
        func findCustomField(_ view: NSView) -> NSTextField? {
            if let tf = view as? NSTextField, tf.placeholderString == L10n.tr("Other…") { return tf }
            return view.subviews.lazy.compactMap(findCustomField).first
        }

        let cardBefore = findCard(qPane)
        let buttonsBefore = cardBefore.map(allButtons) ?? []
        let fieldBefore = cardBefore.flatMap(findCustomField)
        ProbeSupport.settle(0.25)
        let idleNotifications = counter.count
        let buttonsAfterIdle = cardBefore.map(allButtons) ?? []
        let fieldAfterIdle = cardBefore.flatMap(findCustomField)
        let sameButtonsAfterIdle = !buttonsBefore.isEmpty
            && buttonsBefore.count == buttonsAfterIdle.count
            && zip(buttonsBefore, buttonsAfterIdle).allSatisfy { $0 === $1 }
        check("user-input card stays idle without background-task notify loop",
              idleNotifications == 0 && sameButtonsAfterIdle && fieldBefore != nil && fieldBefore === fieldAfterIdle)

        qModel.composer.draft = "无关草稿输入"
        ProbeSupport.settle(0.1)
        let buttonsAfterDraft = cardBefore.map(allButtons) ?? []
        let sameButtonsAfterDraft = !buttonsBefore.isEmpty
            && buttonsBefore.count == buttonsAfterDraft.count
            && zip(buttonsBefore, buttonsAfterDraft).allSatisfy { $0 === $1 }
        check("unrelated composer draft edits preserve user-input card controls", sameButtonsAfterDraft)

        // Select first option button (the hit overlay has empty titleText and is placed before bottom pills).
        let optionButtons = buttonsAfterDraft.filter { $0.titleText.isEmpty }
        optionButtons.first?.performClick(nil)
        ProbeSupport.settle(0.05)
        let submitBtn = (cardBefore.map(allButtons) ?? []).first { $0.titleText == L10n.tr("Answer") }
        check("clicking an option enables submit", submitBtn?.isEnabled == true)
        if let tf = cardBefore.flatMap(findCustomField) {
            _ = qWindow.makeFirstResponder(tf)
            ProbeSupport.settle(0.1)
            check("custom text field retains focus across idle settle", tf.currentEditor() != nil && qWindow.firstResponder === tf.currentEditor())
            tf.stringValue = "ssh-bastion"
            cardBefore?.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: tf))
        }
        let submitAfterType = (cardBefore.map(allButtons) ?? []).first { $0.titleText == L10n.tr("Answer") }
        submitAfterType?.performClick(nil)
        ProbeSupport.settle(0.05)
        let sentUserInput = qWire.commands.last
        check("custom text input submits user_input",
              sentUserInput?["type"] as? String == "user_input"
              && (sentUserInput?["answers"] as? [String: String])?["q0"] == "ssh-bastion")
        qModel.backgroundTaskControls.removeDirectObserver(counter)
        return ok
    }
}
